import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/common/appearance.dart';
import 'package:formbricks/src/common/logger.dart';
import 'package:formbricks/src/sdk_core/sdk_core_shell.dart';
import 'package:formbricks/src/widgets/survey_webview.dart';
import 'package:formbricks/src/widgets/webview_event.dart';
import 'package:formbricks/src/widgets/webview_navigation.dart';
import 'package:url_launcher/url_launcher.dart' show LaunchMode;

/// A stub WebView host that never touches a platform channel: it captures the
/// event callback so tests can fire bridge events, and renders a keyed box.
class _StubHost {
  void Function(WebViewEvent)? onEvent;
  VoidCallback? onLoadError;
  String? html;
  ValueNotifier<String>? appearance;
  String? initialAppearance;

  Widget build(
    BuildContext context, {
    required String html,
    required String appUrl,
    required void Function(WebViewEvent event) onEvent,
    LaunchUrlFn? launch,
    VoidCallback? onLoadError,
  }) {
    appearance = AppearanceScope.maybeOf(context);
    initialAppearance = AppearanceScope.initialOf(context);
    this.onEvent = onEvent;
    this.onLoadError = onLoadError;
    this.html = html;
    return const SizedBox(key: Key('stub-webview'), width: 50, height: 50);
  }
}

const _stub = Key('stub-webview');

/// A full-bleed, tappable stub host: counts taps that reach the WebView region
/// and captures the event callback so tests can push geometry.
class _TappableHost {
  void Function(WebViewEvent)? onEvent;
  int taps = 0;

  Widget build(
    BuildContext context, {
    required String html,
    required String appUrl,
    required void Function(WebViewEvent event) onEvent,
    LaunchUrlFn? launch,
    VoidCallback? onLoadError,
  }) {
    this.onEvent = onEvent;
    return GestureDetector(
      key: _stub,
      behavior: HitTestBehavior.opaque,
      onTap: () => taps++,
      child: const SizedBox.expand(),
    );
  }
}

SdkCoreSurveyShow _show({String? overlay}) => SdkCoreSurveyShow.forTest('s1', {
  'survey': {'id': 's1'},
  'appUrl': 'https://app.formbricks.com',
  'workspaceId': 'wsp_1',
  'overlay': ?overlay,
  'hiddenFieldsRecord': {'plan': 'pro'},
});

/// What the widget reported, as `type` or `type:detail`.
final List<String> _reported = [];

void _report(String type, {String? responseId, String? reason}) =>
    _reported.add([type, ?responseId, ?reason].join(':'));

Future<_StubHost> _present(
  WidgetTester tester, {
  SdkCoreSurveyShow? show,
  Future<bool> Function(Uri, {LaunchMode mode})? launch,
}) async {
  final host = _StubHost();
  await tester.pumpWidget(
    MaterialApp(
      home: SurveyWebView(
        show: show ?? _show(),
        onEvent: _report,
        webViewHostBuilder: host.build,
        launch: launch,
      ),
    ),
  );
  await tester.pump(); // post-frame _present
  await tester.pump(); // route push (transitionDuration: zero)
  return host;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    Logger.resetInstance();
    _reported.clear();
  });

  testWidgets("renders SDK Core's props as they came, appearance resolved", (
    tester,
  ) async {
    final host = await _present(tester);
    expect(find.byKey(_stub), findsOneWidget);
    expect(host.html, contains('"hiddenFieldsRecord":{"plan":"pro"}'));
    expect(host.html, contains('"isWebEnvironment":false'));
    expect(
      host.html,
      contains('https://app.formbricks.com/js/surveys.umd.cjs'),
    );
  });

  testWidgets("reports the page's events as the bridge's survey messages", (
    tester,
  ) async {
    final host = await _present(tester);
    host.onEvent!(const DisplayCreatedEvent());
    host.onEvent!(const ResponseCreatedEvent('r1'));
    host.onEvent!(const FinishedEvent('r1'));
    host.onEvent!(const CloseEvent());
    host.onEvent!(const CloseEvent());
    await tester.pump();

    expect(_reported, [
      'survey.displayCreated',
      'survey.responseCreated:r1',
      'survey.finished:r1',
      'survey.closed',
    ]);
    expect(find.byKey(_stub), findsNothing);
  });

  testWidgets('counting events that come after the close are still reported', (
    tester,
  ) async {
    final host = await _present(tester);
    host.onEvent!(const CloseEvent());
    await tester.pumpWidget(const SizedBox());
    host.onEvent!(const DisplayCreatedEvent());
    host.onEvent!(const ResponseCreatedEvent('r1'));
    host.onEvent!(const FinishedEvent('r1'));
    host.onEvent!(const FailedEvent('late'));

    expect(_reported, [
      'survey.closed',
      'survey.displayCreated',
      'survey.responseCreated:r1',
      'survey.finished:r1',
    ]);
  });

  testWidgets('a WebView load error dismisses the survey and fails the show', (
    tester,
  ) async {
    final host = await _present(tester);
    host.onLoadError!();
    await tester.pump();

    expect(_reported, ['survey.failed:the survey WebView failed to load']);
    expect(find.byKey(_stub), findsNothing);
  });

  testWidgets('a renderer failure on the page fails the show with its reason', (
    tester,
  ) async {
    final host = await _present(tester);
    parseWebViewEvents(
      '{"onFailed":true,"reason":"the survey renderer threw"}',
    ).forEach(host.onEvent!);
    await tester.pump();

    expect(_reported, ['survey.failed:the survey renderer threw']);
    expect(find.byKey(_stub), findsNothing);
  });

  testWidgets('without a Navigator above it the show fails', (tester) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: SurveyWebView(
          show: _show(overlay: 'dark'),
          onEvent: _report,
          webViewHostBuilder: _StubHost().build,
        ),
      ),
    );
    await tester.pump();
    expect(_reported, ['survey.failed:the survey could not be shown']);
  });

  testWidgets('OpenExternalUrlEvent launches via the injected launcher', (
    tester,
  ) async {
    final launched = <Uri>[];
    Future<bool> fakeLaunch(
      Uri url, {
      LaunchMode mode = LaunchMode.platformDefault,
    }) async {
      launched.add(url);
      return true;
    }

    final host = await _present(tester, launch: fakeLaunch);
    await tester.runAsync(() async {
      host.onEvent!(const OpenExternalUrlEvent('https://x.com'));
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (launched.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });

    expect(launched.map((u) => u.toString()).toList(), ['https://x.com']);
  });

  group('appearance', () {
    setUp(AppearanceState.instance.reset);
    tearDown(AppearanceState.instance.reset);

    testWidgets('opens in the appearance set before display', (tester) async {
      AppearanceState.instance.set(FormbricksAppearance.dark);
      final host = await _present(tester);
      expect(host.html, contains('"appearance":"dark"'));
      expect(host.initialAppearance, 'dark');
    });

    testWidgets('a change while open reaches the host without a reload', (
      tester,
    ) async {
      final host = await _present(tester);
      final openedWith = host.html;

      AppearanceState.instance.set(FormbricksAppearance.dark);
      await tester.pump();

      expect(host.appearance?.value, 'dark');
      // The page itself is frozen: reloading it would lose the answers.
      expect(host.html, openedWith);
      expect(host.initialAppearance, 'light');
    });

    testWidgets('system follows the app theme live', (tester) async {
      AppearanceState.instance.set(FormbricksAppearance.system);
      final host = _StubHost();
      final show = _show();
      Widget app(ThemeMode mode) => MaterialApp(
        themeMode: mode,
        theme: ThemeData.light(),
        darkTheme: ThemeData.dark(),
        home: SurveyWebView(
          show: show,
          onEvent: _report,
          webViewHostBuilder: host.build,
        ),
      );

      await tester.pumpWidget(app(ThemeMode.light));
      await tester.pump();
      await tester.pump();
      expect(host.appearance?.value, 'light');

      await tester.pumpWidget(app(ThemeMode.dark));
      await tester.pumpAndSettle();
      expect(host.appearance?.value, 'dark');
    });
  });

  group('box-none touch pass-through', () {
    // Presents the survey above a full-screen host tap target and returns both
    // so a test can assert which layer a tap reaches.
    Future<({_TappableHost host, int Function() hostTaps})> presentOver(
      WidgetTester tester, {
      String? overlay,
    }) async {
      final host = _TappableHost();
      var hostTaps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => hostTaps++,
                  child: const SizedBox.expand(),
                ),
              ),
              SurveyWebView(
                show: _show(overlay: overlay),
                onEvent: _report,
                webViewHostBuilder: host.build,
              ),
            ],
          ),
        ),
      );
      await tester.pump(); // post-frame _present
      await tester.pump(); // present
      return (host: host, hostTaps: () => hostTaps);
    }

    testWidgets(
      'non-overlay: taps outside the card reach the host, inside hit the card',
      (tester) async {
        final r = await presentOver(tester);
        // Card occupies the top-left 100x100; everything else is pass-through.
        r.host.onEvent!(const GeometryEvent(Rect.fromLTWH(0, 0, 100, 100)));
        await tester.pump();

        await tester.tapAt(const Offset(400, 400)); // outside the card
        await tester.tapAt(const Offset(50, 50)); // inside the card
        await tester.pump();

        expect(r.hostTaps(), 1, reason: 'outside-card tap falls through');
        expect(r.host.taps, 1, reason: 'inside-card tap hits the WebView');
      },
    );

    testWidgets(
      'non-overlay before geometry arrives: the survey takes the tap',
      (tester) async {
        // Against a server whose renderer predates `onCardRectChange` no
        // geometry ever comes, and the survey must stay usable.
        final r = await presentOver(tester);
        await tester.tapAt(const Offset(50, 50));
        await tester.pump();

        expect(r.hostTaps(), 0, reason: 'the host must not get the tap');
        expect(r.host.taps, 1, reason: 'the survey must stay usable');
      },
    );

    testWidgets('non-overlay after the card leaves: taps pass through again', (
      tester,
    ) async {
      final r = await presentOver(tester);
      r.host.onEvent!(const GeometryEvent(Rect.fromLTWH(0, 0, 100, 100)));
      await tester.pump();
      r.host.onEvent!(const GeometryEvent(null));
      await tester.pump();

      await tester.tapAt(const Offset(50, 50)); // where the card used to be
      await tester.pump();

      expect(r.hostTaps(), 1);
      expect(r.host.taps, 0);
    });

    testWidgets('overlay (backdrop): the survey blocks the whole host', (
      tester,
    ) async {
      final r = await presentOver(tester, overlay: 'dark');
      await tester.tapAt(const Offset(50, 50));
      await tester.tapAt(const Offset(400, 400));
      await tester.pump();

      expect(r.hostTaps(), 0, reason: 'backdrop must block the host entirely');
      expect(r.host.taps, 2, reason: 'all taps land on the full-screen survey');
    });
  });
}
