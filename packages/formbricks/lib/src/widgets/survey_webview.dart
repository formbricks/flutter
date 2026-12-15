/// The survey WebView host.
///
/// The lifecycle is driven by a single state machine inside the `State`.
/// `build()` always returns a zero-size box; the survey is shown in a
/// transparent modal route held by this State so teardown paths never need a
/// deactivated `BuildContext`.
library;

import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../common/appearance.dart';
import '../common/logger.dart';
import '../sdk_core/sdk_core_shell.dart';
import 'default_webview_host.dart';
import 'survey_html.dart';
import 'survey_touch_region.dart';
import 'webview_event.dart';
import 'webview_navigation.dart';

/// Reports what the survey page did, as the bridge's `survey.*` message type.
typedef SurveyEventReporter =
    void Function(String type, {String? responseId, String? reason});

enum _SurveyPhase { idle, presenting, closing }

/// Shows the survey SDK Core asked for in a transparent modal WebView route,
/// or a barrier-less overlay entry for placements without a backdrop. SDK Core
/// decided everything else (delay, language, Embedded Data); this widget only
/// renders its props and reports what the page does.
class SurveyWebView extends StatefulWidget {
  /// Creates a survey WebView for [show].
  const SurveyWebView({
    super.key,
    required this.show,
    required this.onEvent,
    this.webViewHostBuilder,
    this.launch,
  });

  /// The survey SDK Core is showing.
  final SdkCoreSurveyShow show;

  /// Where the page's events go.
  final SurveyEventReporter onEvent;

  /// WebView host builder override.
  final WebViewHostBuilder? webViewHostBuilder;

  /// External-URL launcher override.
  final LaunchUrlFn? launch;

  @override
  State<SurveyWebView> createState() => _SurveyWebViewState();
}

class _SurveyWebViewState extends State<SurveyWebView> {
  _SurveyPhase _phase = _SurveyPhase.idle;
  bool _routeOpen = false;
  bool _closing = false;
  NavigatorState? _navigator;
  RawDialogRoute<void>? _route;

  // Non-overlay (box-none) placements present in a barrier-less [OverlayEntry]
  // instead of a modal route, so touches outside the survey card reach the host
  // app. The card's rect (WebView-local logical px) is reported over the
  // bridge; pointers outside it fall through. Overlay/backdrop placements keep
  // the full-screen modal route (the backdrop *should* block).
  OverlayEntry? _overlayEntry;
  bool _hasOverlay = false;
  // Starts at `everything`, so the SDK blocks pointers exactly as it used to
  // until the renderer tells us where the card is. See [SurveyTouchRegion].
  final ValueNotifier<SurveyTouchRegion> _touchRegion =
      ValueNotifier<SurveyTouchRegion>(SurveyTouchRegion.everything);

  // The resolved appearance of the open survey. The default host watches it.
  final ValueNotifier<String> _appearance = ValueNotifier<String>('light');
  // The value [_present] baked into the page; the host diffs changes against it.
  String? _frozenAppearance;

  @override
  void initState() {
    super.initState();
    AppearanceState.instance.addListener(_syncAppearance);
    // All store mutations / route pushes happen post-frame, never during build.
    WidgetsBinding.instance.addPostFrameCallback((_) => _present());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The app's theme changed (`system` follows it); reading the theme in
    // [resolveAppearance] subscribed this State to it. Notifying the scope here
    // would mark it dirty during build, so it waits for the frame to finish.
    if (_phase == _SurveyPhase.presenting) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncAppearance());
    }
  }

  void _syncAppearance() {
    if (!mounted || _phase != _SurveyPhase.presenting) return;
    _appearance.value = resolveAppearance(
      context,
      AppearanceState.instance.current,
    );
  }

  void _present() {
    if (!mounted) return;
    final props = widget.show.props;
    final overlay = props['overlay'];
    // A backdrop ("dark"/"light") is a real modal: it should block the host. No
    // overlay (or "none") is a corner/inline card and must be box-none.
    _hasOverlay = overlay is String && overlay != 'none';
    // Frozen into the page here; later changes reach the open survey through
    // [_appearance] and the host's `runJavaScript`.
    _appearance.value = resolveAppearance(
      context,
      AppearanceState.instance.current,
    );
    _frozenAppearance = _appearance.value;
    final html = buildSurveyHtml(props, appearance: _appearance.value);
    final appUrl = props['appUrl']! as String;

    _phase = _SurveyPhase.presenting;
    final builder = widget.webViewHostBuilder ?? defaultWebViewHost;
    try {
      if (_hasOverlay) {
        _presentModalRoute(builder, html, appUrl);
      } else {
        _presentOverlayEntry(builder, html, appUrl);
      }
    } catch (e) {
      // No Navigator or Overlay above the Formbricks widget.
      Logger.error('The survey could not be shown: $e');
      _closing = true;
      widget.onEvent('survey.failed', reason: 'the survey could not be shown');
    }
  }

  /// Overlay/backdrop placements: a full-screen modal route whose transparent
  /// barrier blocks the host (correct for a backdrop). The web runtime draws the
  /// dim and handles `clickOutside` via its own `onClose` bridge call.
  void _presentModalRoute(
    WebViewHostBuilder builder,
    String html,
    String appUrl,
  ) {
    _navigator = Navigator.of(context, rootNavigator: true);
    final route = RawDialogRoute<void>(
      barrierColor: const Color(0x00000000),
      barrierDismissible: false,
      barrierLabel: '',
      transitionDuration: Duration.zero,
      pageBuilder: (ctx, _, _) => _surveyContent(builder, html, appUrl),
    );
    _route = route;
    _routeOpen = true;
    _navigator!.push(route).then((_) {
      if (!mounted) return;
      _routeOpen = false;
      // Route dismissed without a bridge close (e.g. Android back): close now.
      if (!_closing) _closeSurvey(alreadyDismissed: true);
    });
  }

  /// Non-overlay placements: a barrier-less root [OverlayEntry]. Only the card
  /// rect ([_cardRect], reported over the bridge) hit-tests; everything outside
  /// falls through to the host app (box-none parity with RN).
  void _presentOverlayEntry(
    WebViewHostBuilder builder,
    String html,
    String appUrl,
  ) {
    final overlay = Overlay.of(context, rootOverlay: true);
    final entry = OverlayEntry(
      builder: (_) => _surveyContent(builder, html, appUrl),
    );
    _overlayEntry = entry;
    overlay.insert(entry);
  }

  Widget _surveyContent(
    WebViewHostBuilder builder,
    String html,
    String appUrl,
  ) {
    // Builder so the keyboard inset is read in a context that rebuilds on
    // keyboard show/hide.
    return AppearanceScope(
      appearance: _appearance,
      initial: _frozenAppearance,
      child: Builder(
        builder: (ctx) {
          final webView = Padding(
            padding: EdgeInsets.only(
              bottom: MediaQuery.viewInsetsOf(ctx).bottom,
            ),
            child: builder(
              ctx,
              html: html,
              appUrl: appUrl,
              onEvent: _onEvent,
              launch: widget.launch,
              onLoadError: _handleWebViewLoadError,
            ),
          );
          // Backdrop placements fill and block the screen. Non-overlay placements
          // only accept pointers within the reported card rect; the WebView paints
          // full-bleed (so shadows show) but rejects hits elsewhere. Passing the
          // WebView as `child` keeps its controller alive across geometry updates.
          if (_hasOverlay) return webView;
          return ValueListenableBuilder<SurveyTouchRegion>(
            valueListenable: _touchRegion,
            builder: (_, region, child) =>
                _PointerMask(region: region, child: child!),
            child: webView,
          );
        },
      ),
    );
  }

  void _onEvent(WebViewEvent event) {
    // The page may report these after the close, once the save returns.
    final mayComeLate =
        event is DisplayCreatedEvent ||
        event is ResponseCreatedEvent ||
        event is FinishedEvent;
    if (!mounted && !mayComeLate) return;
    switch (event) {
      case SurveyRenderedEvent():
        // Consumed by the WebView host, which flushes any held appearance change.
        break;
      case DisplayCreatedEvent():
        widget.onEvent('survey.displayCreated');
      case ResponseCreatedEvent(:final responseId):
        widget.onEvent('survey.responseCreated', responseId: responseId);
      case FinishedEvent(:final responseId):
        widget.onEvent('survey.finished', responseId: responseId);
      case OpenExternalUrlEvent(:final url):
        unawaited(openExternalUrl(url, launch: widget.launch));
      case FailedEvent(:final reason):
        _failSurvey(reason);
      case CloseEvent():
        _closeSurvey();
      case GeometryEvent(:final rect):
        _touchRegion.value = SurveyTouchRegion.forReported(rect);
      case ConsoleEvent(:final log):
        Logger.debug('[Console] $log');
    }
  }

  void _handleWebViewLoadError() =>
      _failSurvey('the survey WebView failed to load');

  void _failSurvey(String reason) {
    if (!mounted || _closing) return;
    Logger.error('The survey failed: $reason. Closing it.');
    _closing = true;
    _phase = _SurveyPhase.closing;
    _dismissPresentation();
    widget.onEvent('survey.failed', reason: reason);
  }

  void _closeSurvey({bool alreadyDismissed = false}) {
    if (_closing) return;
    _closing = true;
    _phase = _SurveyPhase.closing;
    _dismissPresentation(alreadyDismissed: alreadyDismissed);
    widget.onEvent('survey.closed');
  }

  /// Tears down whichever presentation is active (modal route or overlay
  /// entry). Idempotent: the active-route guard and null overlay entry make
  /// repeat calls (close then dispose) safe. [alreadyDismissed] skips the route
  /// removal when the route popped itself (e.g. Android back).
  void _dismissPresentation({bool alreadyDismissed = false}) {
    if (!alreadyDismissed && _routeOpen && _route != null && _route!.isActive) {
      _navigator?.removeRoute(_route!);
    }
    _routeOpen = false;
    _overlayEntry?.remove();
    _overlayEntry = null;
  }

  @override
  void dispose() {
    AppearanceState.instance.removeListener(_syncAppearance);
    _appearance.dispose();
    // SDK Core's `survey.close` unmounts us without a page close; tear down the
    // active presentation via captured handles (no live BuildContext required).
    // The guards make removal idempotent if it was already dismissed.
    _dismissPresentation();
    _touchRegion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

/// A render box that paints its child normally but only forwards pointer hits
/// within [rect] (local logical px). Hits outside [rect] — or all hits when
/// [rect] is `null` — are rejected so they fall through to whatever is behind
/// (the host app). This is how the SDK achieves RN's `pointerEvents="box-none"`
/// for a full-bleed platform WebView, which otherwise hit-tests its whole area.
class _PointerMask extends SingleChildRenderObjectWidget {
  const _PointerMask({required this.region, required super.child});

  final SurveyTouchRegion region;

  @override
  _RenderPointerMask createRenderObject(BuildContext context) =>
      _RenderPointerMask(region);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPointerMask renderObject,
  ) {
    renderObject.region = region;
  }
}

class _RenderPointerMask extends RenderProxyBox {
  _RenderPointerMask(this._region);

  SurveyTouchRegion _region;
  set region(SurveyTouchRegion value) {
    if (value == _region) return;
    _region = value;
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!_region.accepts(position)) return false;
    return super.hitTest(result, position: position);
  }
}
