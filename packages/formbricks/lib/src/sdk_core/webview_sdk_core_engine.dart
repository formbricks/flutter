// coverage:ignore-file
//
// Drives a platform WebView, which can't run under `flutter test`. The device
// tests in apps/playground/patrol_test run it: the conformance script, the
// bundled journey and a remount.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import 'sdk_core_engine.dart';

/// SDK Core in a 0×0 WebView inside the `Formbricks` widget, on iOS and
/// Android. Off screen, WebKit slows timers 2× to 100× (ENG-7685), and SDK
/// Core relies on them, so the WebView must be mounted.
///
/// - The page is blank with the CSP `default-src 'none'; form-action 'none';
///   base-uri 'none'`: nothing loads into it, `fetch` is refused and no form
///   or `<base>` can point anywhere. It follows no navigation.
/// - SDK Core goes in with one `runJavaScript`. It reaches the shell through a
///   JavaScript channel; the shell reaches it by calling one global. Each frame
///   starts with a character saying what it carries: `m` a message, `e` a
///   throw, `s` started, `f` failed.
/// - Nothing app-wide is touched: no cache or storage is cleared (ENG-7679).
class WebViewSdkCoreEngine implements SdkCoreEngine {
  /// Creates an engine; [start] loads it.
  WebViewSdkCoreEngine() : _controller = WebViewController();

  final WebViewController _controller;
  SdkCoreEngineListener? _listener;
  bool _started = false;

  static const String _page =
      '<!doctype html><html><head><meta http-equiv="Content-Security-Policy" '
      "content=\"default-src 'none'; form-action 'none'; base-uri 'none'\">"
      '</head><body></body></html>';
  static const String _channel = 'formbricksSdkCoreHost';
  static const String _deliver = '__formbricksSdkCoreDeliver';
  static const String _loaded = 'formbricks-sdk-core-loaded';

  @override
  late final Widget view = SizedBox(
    width: 0,
    height: 0,
    child: WebViewWidget(controller: _controller),
  );

  @override
  void start(String code, SdkCoreEngineListener listener) {
    _listener = listener;
    unawaited(_load(code));
  }

  Future<void> _load(String code) async {
    final pageLoaded = Completer<void>();
    try {
      final platform = _controller.platform;
      if (platform is AndroidWebViewController) {
        await platform.setAllowFileAccess(false);
        await platform.setAllowContentAccess(false);
      }
      await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      // Safe: our own blank page with CSP `default-src 'none'`, and every
      // navigation away is blocked, so only SDK Core can post here.
      final addChannel = _controller.addJavaScriptChannel;
      await addChannel(_channel, onMessageReceived: _onFrame); // NOSONAR
      await _controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) => request.url == 'about:blank'
              ? NavigationDecision.navigate
              : NavigationDecision.prevent,
          onPageFinished: (_) {
            if (!pageLoaded.isCompleted) pageLoaded.complete();
          },
          // iOS ends a hidden WebView's process to get memory back, and SDK
          // Core goes with it; this is the only place WebKit says so.
          onWebResourceError: (error) {
            if (error.errorType ==
                WebResourceErrorType.webContentProcessTerminated) {
              _fail('its content process ended');
            }
          },
        ),
      );
      await _controller.loadHtmlString(_page);
      await pageLoaded.future;
      if (_listener == null) return;
      _listener!.onCodeWillRun();
      final result = await _controller.runJavaScriptReturningResult(
        _script(code),
      );
      // A file that doesn't parse never reaches its end, so neither `s` nor
      // `f` comes; the completion value shows it. Android returns it quoted.
      if ('$result'.replaceAll('"', '') != _loaded) {
        _fail('SDK Core could not be evaluated in the WebView');
      }
    } catch (e) {
      _fail('the WebView failed: $e');
    }
  }

  void _onFrame(JavaScriptMessage frame) {
    final listener = _listener;
    final text = frame.message;
    if (listener == null || text.isEmpty) return;
    final body = text.substring(1);
    switch (text[0]) {
      case 'm':
        listener.onMessage(body);
      case 'e':
        listener.onThrow(body);
      case 's':
        _started = true;
        listener.onStarted();
      case 'f':
        _fail('SDK Core could not start in the WebView: $body');
    }
  }

  void _fail(String reason) {
    final listener = _listener;
    close();
    listener?.onFailure(reason);
  }

  @override
  void send(String json) {
    if (!_started || _listener == null) return;
    // U+2028 and U+2029 end a line inside a JS string literal before ES2019,
    // and jsonEncode leaves them as they are.
    final frame = jsonEncode(
      'm$json',
    ).replaceAll('\u2028', r'\u2028').replaceAll('\u2029', r'\u2029');
    unawaited(
      _controller.runJavaScript('$_deliver($frame);').catchError((Object e) {
        _fail('the WebView failed: $e');
      }),
    );
  }

  @override
  void close() {
    if (_listener == null) return;
    _listener = null;
    // Unloads SDK Core now rather than when the WebView is collected. Not an
    // empty string: webview_flutter asserts against one.
    unawaited(
      _controller.loadHtmlString('<html></html>').catchError((Object _) {}),
    );
  }

  /// SDK Core inside one function, so the helpers never become globals. The
  /// UMD file still sets `globalThis.formbricksSdkCore` itself.
  static String _script(String code) =>
      '''
(function () {
  var core = null;
  function post(frame) { $_channel.postMessage(frame); }
  function describe(error) {
    try { return error && error.stack ? String(error.stack) : String(error); }
    catch (ignored) { return "unknown error"; }
  }
  Object.defineProperty(globalThis, "$_deliver", { value: function (frame) {
    if (!core || frame.charAt(0) !== "m") { return; }
    try { core.receive(frame.slice(1)); } catch (error) { post("e" + describe(error)); }
  } });
$code
;
  try {
    var api = globalThis.formbricksSdkCore;
    if (!api || typeof api.createSdkCore !== "function") {
      throw new Error("the file does not define formbricksSdkCore.createSdkCore");
    }
    core = api.createSdkCore({ send: function (json) {
      // The contract sends JSON strings only; anything else is not a message.
      if (typeof json === "string") { post("m" + json); }
    } });
    if (!core || typeof core.receive !== "function") {
      throw new Error("createSdkCore returned no receive function");
    }
    post("s");
  } catch (error) {
    post("f" + describe(error));
  }
  return "$_loaded";
})();
''';
}
