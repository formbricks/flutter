import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/common/appearance.dart';
import 'package:formbricks/src/common/logger.dart';
import 'package:formbricks/src/sdk_core/sdk_core_shell.dart';
import 'package:formbricks/src/sdk_core/sdk_core_source.dart';
import 'package:formbricks/src/sdk_core/sdk_core_storage.dart';
import 'package:formbricks/src/widgets/formbricks_widget.dart';
import 'package:formbricks/src/widgets/survey_webview.dart';
import 'package:formbricks/src/widgets/webview_event.dart';
import 'package:formbricks/src/widgets/webview_navigation.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../sdk_core/fakes.dart';

class _StubHost {
  void Function(WebViewEvent)? onEvent;

  Widget build(
    BuildContext context, {
    required String html,
    required String appUrl,
    required void Function(WebViewEvent event) onEvent,
    LaunchUrlFn? launch,
    VoidCallback? onLoadError,
  }) {
    this.onEvent = onEvent;
    return const SizedBox(key: Key('stub-webview'), width: 50, height: 50);
  }
}

const _appUrl = 'https://app.formbricks.com';
const _engineView = Key('sdk-core-engine');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  TestShell? shell;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    Logger.resetInstance();
    shell = null;
  });

  Widget formbricks({_StubHost? host, FormbricksAppearance? appearance}) =>
      Formbricks(
        appUrl: _appUrl,
        workspaceId: 'wsp_1',
        appearance: appearance,
        webViewHostBuilder: (host ?? _StubHost()).build,
      );

  /// Mounts [child] and plays SDK Core up to `ready`.
  Future<FakeEngine> mountAndStart(WidgetTester tester, Widget child) async {
    // Made inside the test, so the shell's futures run in its fake time.
    final t = shell ??= TestShell();
    sdkCoreShell = t.shell;
    await tester.pumpWidget(MaterialApp(home: child));
    await tester.pump();
    t.engine.boot();
    await tester.pump();
    t.engine.ready();
    await tester.pump();
    return t.engine;
  }

  testWidgets('mounts the engine at 0×0, sets up, and lets touches through', (
    tester,
  ) async {
    var tapped = false;
    final engine = await mountAndStart(
      tester,
      Stack(
        children: [
          Center(
            child: ElevatedButton(
              onPressed: () => tapped = true,
              child: const Text('behind'),
            ),
          ),
          formbricks(),
        ],
      ),
    );

    expect(find.byKey(_engineView), findsOneWidget);
    expect(tester.getSize(find.byKey(_engineView)), Size.zero);
    final setup = engine.sentOfType('command').single;
    expect(setup['name'], 'setup');
    expect(setup['args'], {'appUrl': _appUrl, 'workspaceId': 'wsp_1'});

    await tester.tap(find.text('behind'));
    expect(tapped, isTrue);
  });

  testWidgets('the first mount picks the copy for its own app URL', (
    tester,
  ) async {
    final loader = _RecordingLoader();
    final t = shell = TestShell.from(
      SdkCoreShell(
        loader: loader,
        makeEngine: () => FakeEngine(),
        httpClient: MockClient((_) async => http.Response('nothing', 404)),
      ),
    );
    sdkCoreShell = t.shell;
    await tester.pumpWidget(MaterialApp(home: formbricks()));
    await tester.pump();

    expect(loader.pickedFor, [_appUrl]);
  });

  testWidgets('shows the survey SDK Core asks for, and ends it once', (
    tester,
  ) async {
    final host = _StubHost();
    final engine = await mountAndStart(tester, formbricks(host: host));
    engine.fromCore({
      'type': 'survey.show',
      'id': 'show-1',
      'props': {'appUrl': _appUrl, 'survey': <String, Object?>{}},
    });
    await tester.pump(); // rebuild
    await tester.pump(); // post-frame present
    expect(find.byKey(const Key('stub-webview')), findsOneWidget);

    host.onEvent!(const DisplayCreatedEvent());
    host.onEvent!(const CloseEvent());
    await tester.pump();
    await tester.pump();

    expect(find.byType(SurveyWebView), findsNothing);
    expect(engine.sent.where((m) => '${m['type']}'.startsWith('survey.')), [
      {'type': 'survey.displayCreated', 'id': 'show-1'},
      {'type': 'survey.closed', 'id': 'show-1'},
    ]);
  });

  testWidgets('SDK Core closing the survey takes it off the screen', (
    tester,
  ) async {
    final engine = await mountAndStart(tester, formbricks());
    engine.fromCore({
      'type': 'survey.show',
      'id': 'show-1',
      'props': {'appUrl': _appUrl, 'survey': <String, Object?>{}},
    });
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('stub-webview')), findsOneWidget);
    engine.fromCore({'type': 'survey.close', 'id': 'show-1'});
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('stub-webview')), findsNothing);
  });

  testWidgets('a remount starts SDK Core again from the saved state', (
    tester,
  ) async {
    final first = await mountAndStart(tester, formbricks());
    first.fromCore({'type': 'storage.save', 'value': 'user history'});

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await tester.pump();
    expect(first.sent.last, {'type': 'stop'});
    expect(find.byKey(_engineView), findsNothing);

    final second = await mountAndStart(tester, formbricks());
    expect(second, isNot(same(first)));
    expect(second.sent.first['saved'], 'user history');
    expect(second.sentOfType('command').single['name'], 'setup');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(SdkCoreStorage.key), 'user history');
  });

  testWidgets('applies the appearance prop before setup runs', (tester) async {
    sdkCoreShell = TestShell().shell;
    AppearanceState.instance.reset();
    addTearDown(AppearanceState.instance.reset);
    await tester.pumpWidget(
      MaterialApp(home: formbricks(appearance: FormbricksAppearance.dark)),
    );
    expect(AppearanceState.instance.current, FormbricksAppearance.dark);
  });
}

/// Picks the test copy and notes the app URL each pick was for.
class _RecordingLoader extends FixedLoader {
  _RecordingLoader()
    : super(
        const SdkCoreSource(
          code: '/* core */',
          version: '9.9.9',
          sha256: '',
          kind: SdkCoreSourceKind.test,
        ),
      );

  final pickedFor = <String?>[];

  @override
  Future<SdkCoreSource?> pickCopy(String? appUrl) {
    pickedFor.add(appUrl);
    return super.pickCopy(appUrl);
  }
}
