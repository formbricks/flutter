import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/widgets/default_webview_host.dart';
import 'package:mocktail/mocktail.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

class _MockController extends Mock implements WebViewController {}

class _MockAndroidController extends Mock implements AndroidWebViewController {}

void main() {
  late _MockController controller;
  late _MockAndroidController android;

  setUp(() {
    controller = _MockController();
    android = _MockAndroidController();
    when(() => controller.platform).thenReturn(android);
    when(() => android.setAllowFileAccess(any())).thenAnswer((_) async {});
    when(() => android.setAllowContentAccess(any())).thenAnswer((_) async {});
    when(() => controller.loadHtmlString(any())).thenAnswer((_) async {});
    when(() => controller.clearCache()).thenAnswer((_) async {});
    when(() => controller.clearLocalStorage()).thenAnswer((_) async {});
  });

  // Both calls are app-wide on Android (WebView.clearCache(true) and
  // WebStorage.deleteAllData()) and hit the shared default data store on iOS,
  // so they wiped the host app's own WebView data before every survey.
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

    await hardenAndLoad(controller, '<html></html>', onError: () => errors++);

    expect(errors, 1);
  });
}
