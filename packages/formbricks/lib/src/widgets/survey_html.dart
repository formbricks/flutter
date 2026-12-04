/// Builds the survey WebView HTML.
///
/// The runtime contract is `window.formbricksSurveys.renderSurvey({...})`. The
/// Flutter-specific additions are:
///   * a `postFormbricksMessage` helper that forwards lifecycle payloads to the
///     `Formbricks` JavaScript channel, and
///   * a `window.open` override that routes pop-ups through `onOpenExternalURL`
///     (Android enables multi-window by default with no public API to disable
///     it, and `window.open` bypasses the navigation delegate).
library;

import 'dart:convert';

import '../common/survey_script_url.dart';

/// The renderer's options: SDK Core's `survey.show` [props], passed through,
/// plus what this shell adds. A shell may add fields, never change one, except
/// `appearance`: the renderer takes only `light` or `dark`, so the shell
/// resolves it, `system` against the app's own theme.
Map<String, Object?> rendererOptions(
  Map<String, Object?> props, {
  required String appearance,
}) => {...props, 'appearance': appearance, 'isWebEnvironment': false};

/// Builds the full HTML document that loads `surveys.umd.cjs` from the props'
/// `appUrl` and renders the survey. Returns an empty doc when the script URL
/// can't be resolved.
String buildSurveyHtml(
  Map<String, Object?> props, {
  required String appearance,
}) {
  final appUrl = props['appUrl'];
  final scriptUrl = getSurveyScriptUrl(appUrl is String ? appUrl : null);
  if (scriptUrl == null) return _emptyHtml;

  final optionsJson = scriptSafeJson(
    jsonEncode(rendererOptions(props, appearance: appearance)),
  );
  final scriptUrlJson = scriptSafeJson(jsonEncode(scriptUrl));

  return '''
  <!doctype html>
  <html>
    <meta name="viewport" content="initial-scale=1.0, maximum-scale=1.0">
    <head>
      <title>Formbricks WebView Survey</title>
    </head>
    <body style="overflow: hidden; height: 100vh; margin: 0;">
    </body>

    <script type="text/javascript">
      function postFormbricksMessage(payload) {
        try {
          Formbricks.postMessage(JSON.stringify(payload));
        } catch (e) {}
      }
      window.open = function (u) { postFormbricksMessage({ onOpenExternalURL: true, onOpenExternalURLParams: { url: String(u) } }); return null; };
      const stringifyLog = (value) => {
        if (value instanceof Error) return value.message;
        if (typeof value === 'object') {
          try {
            return JSON.stringify(value);
          } catch (e) {
            return String(value);
          }
        }
        return String(value);
      };
      const consoleLog = (type, logs) => postFormbricksMessage({'type': 'Console', 'data': {'type': type, 'log': logs.map(stringifyLog).join(' ')}});
      console = {
        log: (...logs) => consoleLog('log', logs),
        debug: (...logs) => consoleLog('debug', logs),
        info: (...logs) => consoleLog('info', logs),
        warn: (...logs) => consoleLog('warn', logs),
        error: (...logs) => consoleLog('error', logs),
      };

      function onClose() {
        postFormbricksMessage({ onClose: true });
      };

      function onDisplayCreated() {
        postFormbricksMessage({ onDisplayCreated: true });
      };

      // Newer renderers pass the server's response id; older ones pass none.
      function onResponseCreated(responseId) {
        postFormbricksMessage({ onResponseCreated: true, responseId: typeof responseId === 'string' ? responseId : undefined });
      };

      // Fires once the finished response has been accepted by the backend — the
      // runtime gates this on isResponseSendingFinished, and passing
      // getSetIsResponseSendingFinished below flips that initial state to false.
      function onFinished(responseId) {
        postFormbricksMessage({ onFinished: true, responseId: typeof responseId === 'string' ? responseId : undefined });
      };

      function getSetIsResponseSendingFinished() { /* noop */ };
      function getSetIsError() { /* noop */ };

      // Where the survey card is, so the host can pass pointers outside it through
      // to the app. The renderer measures and calls this (ENG-3155); `rect` is
      // null when no card is on screen.
      //
      // This used to be scraped out of the DOM here. A correct a11y fix upstream
      // moved the attribute that probe matched on, the rect went null forever and
      // the card became untappable — with nothing to catch it, because a selector
      // in a string has no compile step and the renderer is fetched at runtime.
      //
      // Only a renderer from Formbricks 6.0+ calls this. Against an older
      // self-hosted server it never fires, and the mask stays at
      // SurveyTouchRegion.everything — exactly how the SDK behaved before.
      function onCardRectChange(rect) {
        postFormbricksMessage({ type: 'Geometry', data: rect });
      };

      // A failure ends the show as failed, not closed: SDK Core doesn't count
      // it as a display.
      let closedForError = false;
      function closeOnError(reason, error) {
        if (closedForError) return;
        closedForError = true;
        console.error(reason, error || '');
        postFormbricksMessage({ onFailed: true, reason: reason });
      }

      function loadSurvey() {
        try {
          const options = $optionsJson;
          const surveyProps = {
            ...options,
            onDisplayCreated,
            onResponseCreated,
            onFinished,
            onClose,
            onCardRectChange,
            getSetIsResponseSendingFinished,
            getSetIsError,
          };

          const runtime = window.formbricksSurveys;
          if (!runtime || typeof runtime.renderSurvey !== 'function') {
            closeOnError('the survey renderer is unavailable');
            return;
          }
          runtime.renderSurvey(surveyProps);
          postFormbricksMessage({ onSurveyRendered: true });
        } catch (error) {
          closeOnError('the survey renderer threw', error);
        }
      }

      const script = document.createElement("script");
      script.src = $scriptUrlJson;
      script.async = true;
      const scriptLoadTimeout = window.setTimeout(
        () => closeOnError('the survey renderer did not load within 15 s'),
        15000,
      );
      script.onload = () => {
        window.clearTimeout(scriptLoadTimeout);
        if (!closedForError) loadSurvey();
      };
      script.onerror = (error) => {
        window.clearTimeout(scriptLoadTimeout);
        closeOnError('the survey renderer failed to load', error);
      };

      document.head.appendChild(script);
    </script>
  </html>
  ''';
}

// JS unicode-escape prefix: a backslash (0x5C) followed by 'u'. Built from a
// char code so the literal "backslash-u" sequence never appears in source.
final String _u = '${String.fromCharCode(0x5c)}u';

/// Escapes a JSON string for safe inlining inside a `<script>` element.
///
/// Dart's `jsonEncode` does not escape `</script>` or the JS line separators
/// (U+2028 / U+2029), so a survey field containing the literal `</script>`
/// would terminate the inline script early and allow markup/JS injection. Each
/// replacement emits a JS unicode escape that the engine decodes back to the
/// original character inside the JSON string literal.
///
/// Exposed so tests can assert the neutralization.
String scriptSafeJson(String json) => json
    .replaceAll('<', '${_u}003c')
    .replaceAll('>', '${_u}003e')
    .replaceAll(String.fromCharCode(0x2028), '${_u}2028')
    .replaceAll(String.fromCharCode(0x2029), '${_u}2029');

const String _emptyHtml = '''
  <!doctype html>
  <html>
    <meta name="viewport" content="initial-scale=1.0, maximum-scale=1.0">
    <head>
      <title>Formbricks WebView Survey</title>
    </head>
    <body style="overflow: hidden; height: 100vh; margin: 0;">
    </body>
  </html>
  ''';
