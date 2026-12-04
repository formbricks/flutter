import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/widgets/survey_html.dart';

Map<String, Object?> _props([Map<String, Object?> extra = const {}]) => {
  'survey': {
    'id': 's1',
    'questions': [
      {'headline': 'Hi'},
    ],
  },
  'appUrl': 'https://app.formbricks.com',
  'workspaceId': 'wsp_1',
  'isBrandingEnabled': true,
  'languageCode': 'default',
  'hiddenFieldsRecord': <String, Object?>{},
  ...extra,
};

String _html([
  Map<String, Object?> extra = const {},
  String appearance = 'light',
]) => buildSurveyHtml(_props(extra), appearance: appearance);

void main() {
  group('buildSurveyHtml', () {
    test(
      'includes script url, renderSurvey, all 5 callbacks, shim & window.open',
      () {
        final html = _html();
        expect(html, contains('https://app.formbricks.com/js/surveys.umd.cjs'));
        expect(html, contains('const runtime = window.formbricksSurveys'));
        expect(html, contains('runtime.renderSurvey'));
        expect(html, contains('onDisplayCreated'));
        expect(html, contains('onResponseCreated'));
        expect(html, contains('onClose'));
        expect(html, contains('getSetIsResponseSendingFinished'));
        expect(html, contains('getSetIsError'));
        expect(html, contains('function postFormbricksMessage'));
        expect(html, contains('window.open = function'));
        expect(html, contains('Formbricks.postMessage'));
        expect(html, contains('"isWebEnvironment":false'));
      },
    );

    test('bridges onFinished and hands it to renderSurvey', () {
      final html = _html();

      expect(html, contains('function onFinished(responseId)'));
      expect(
        html,
        contains('postFormbricksMessage({ onFinished: true, responseId'),
      );

      // Defining the shim is not enough — the runtime only calls it if it is
      // listed in the props object, so assert it inside that block.
      final propsBlock = html.substring(
        html.indexOf('const surveyProps = {'),
        html.indexOf('const runtime = window.formbricksSurveys'),
      );
      expect(propsBlock, contains('onFinished,'));
      expect(propsBlock, contains('onDisplayCreated,'));
      expect(propsBlock, contains('onResponseCreated,'));
      expect(propsBlock, contains('onClose,'));
    });

    test('a renderer load error, timeout or throw fails the show', () {
      final html = _html();
      final start = html.indexOf('function closeOnError');
      final closeOnError = html.substring(
        start,
        html.indexOf('function loadSurvey', start),
      );

      expect(html, contains('let closedForError = false'));
      expect(html, contains('if (!closedForError) loadSurvey()'));
      // Failed, not closed: SDK Core doesn't count a failed show.
      expect(
        closeOnError,
        contains('postFormbricksMessage({ onFailed: true, reason: reason })'),
      );
      expect(closeOnError, isNot(contains('onClose')));
      for (final reason in [
        'the survey renderer failed to load',
        'the survey renderer did not load within 15 s',
        'the survey renderer is unavailable',
        'the survey renderer threw',
      ]) {
        expect(html, contains("closeOnError('$reason'"));
      }
    });

    test('reports the render once renderSurvey has returned', () {
      final html = _html();
      final render = html.indexOf('runtime.renderSurvey(surveyProps);');
      final rendered = html.indexOf(
        'postFormbricksMessage({ onSurveyRendered: true })',
      );

      expect(render, isNonNegative);
      expect(rendered, greaterThan(render));
    });

    test('console bridge forwards multiple log arguments', () {
      final html = _html();

      expect(html, contains('(...logs) => consoleLog'));
      expect(html, contains("logs.map(stringifyLog).join(' ')"));
    });

    test("passes SDK Core's props through unchanged", () {
      final html = _html({
        'placement': 'center',
        'overlay': 'dark',
        'contactId': 'c1',
        'styling': {'brandColor': 'x'},
        'customCss': {
          'workspace': {'dark': '.a{color:red}'},
        },
        'futureField': 'XYZ',
      });
      expect(html, contains('"placement":"center"'));
      expect(html, contains('"overlay":"dark"'));
      expect(html, contains('"contactId":"c1"'));
      expect(html, contains('"styling":{"brandColor":"x"}'));
      expect(
        html,
        contains('"customCss":{"workspace":{"dark":".a{color:red}"}}'),
      );
      expect(html, contains('"futureField":"XYZ"'));
    });

    test('neutralizes a </script> breakout in survey content', () {
      final html = _html({
        'survey': {'headline': '</script><img src=x onerror=alert(1)>'},
      });
      // The raw breakout sequence must not survive.
      expect(html.contains('</script><img'), isFalse);
      // The opening <img tag must be escaped (no raw "<img" anywhere).
      expect(html.contains('<img src=x'), isFalse);
      // The (now-inert) content text still survives in escaped form, and the
      // unicode-escape prefix is present.
      expect(html.contains('img src=x onerror=alert(1)'), isTrue);
      final escapedLt = '${String.fromCharCode(0x5c)}u003c';
      expect(html.contains('${escapedLt}img'), isTrue);
    });

    test('invalid appUrl → empty doc with no renderSurvey', () {
      final html = _html({'appUrl': 'ftp://x.com'});
      expect(html, isNot(contains('renderSurvey')));
      expect(html, contains('Formbricks WebView Survey'));
    });
  });

  group('appearance', () {
    test("replaces SDK Core's appearance with the resolved one", () {
      final options = rendererOptions(
        _props({'appearance': 'system'}),
        appearance: 'dark',
      );
      expect(options['appearance'], 'dark');
      expect(_html({}, 'dark'), contains('"appearance":"dark"'));
    });
  });
}
