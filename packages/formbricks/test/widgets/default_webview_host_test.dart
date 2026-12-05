import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/widgets/default_webview_host.dart';
import 'package:mocktail/mocktail.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

class _MockController extends Mock implements WebViewController {}

class _MockAndroidController extends Mock implements AndroidWebViewController {}

void main() {
  // Regression guard for the "survey closes/reloads when you tap an input" bug:
  // the soft keyboard changes MediaQuery.viewInsets, which rebuilds the
  // keyboard-avoiding padding around the host. The host MUST be a StatefulWidget
  // that creates its WebViewController once in initState — if it ever regresses
  // to a StatelessWidget (or creates the controller in build()), the controller
  // is recreated and the survey reloads on every keystroke.
  //
  // Constructing the widget does NOT touch a platform channel: the controller is
  // only created in initState, which runs when the widget is mounted (it is not
  // here), so this is safe to run under `flutter test`.
  testWidgets(
    'defaultWebViewHost returns a StatefulWidget so its controller survives '
    'rebuilds',
    (tester) async {
      late Widget host;
      await tester.pumpWidget(
        Builder(
          builder: (context) {
            host = defaultWebViewHost(
              context,
              html: '<html></html>',
              appUrl: 'https://app.formbricks.com',
              onEvent: (_) {},
            );
            return const SizedBox();
          },
        ),
      );

      expect(host, isA<StatefulWidget>());
    },
  );

  group('hardenAndLoad', () {
    late _MockController controller;
    late _MockAndroidController android;

    setUp(() {
      controller = _MockController();
      android = _MockAndroidController();
      when(() => controller.platform).thenReturn(android);
      when(() => android.setAllowFileAccess(any())).thenAnswer((_) async {});
      when(() => android.setAllowContentAccess(any())).thenAnswer((_) async {});
      when(() => controller.loadHtmlString(any())).thenAnswer((_) async {});
      // Stubbed so a reintroduced call fails `verifyNever` below instead of
      // throwing into the catch block and reporting a load error.
      when(() => controller.clearCache()).thenAnswer((_) async {});
      when(() => controller.clearLocalStorage()).thenAnswer((_) async {});
    });

    // Regression guard for ENG-7679; see the hardening comment in the host
    // for why clearing is unsafe.
    test("loads the survey without clearing the app's WebView data", () async {
      await hardenAndLoad(controller, '<html></html>');

      verifyNever(() => controller.clearCache());
      verifyNever(() => controller.clearLocalStorage());
      verify(() => controller.loadHtmlString('<html></html>')).called(1);
    });

    test('still disables Android file and content access before loading',
        () async {
      await hardenAndLoad(controller, '<html></html>');

      verifyInOrder([
        () => android.setAllowFileAccess(false),
        () => android.setAllowContentAccess(false),
        () => controller.loadHtmlString('<html></html>'),
      ]);
    });

    test('reports a load failure through onError', () async {
      when(() => controller.loadHtmlString(any())).thenThrow(Exception('boom'));
      var errors = 0;

      await hardenAndLoad(
        controller,
        '<html></html>',
        onError: () => errors++,
      );

      expect(errors, 1);
    });
  });
}
