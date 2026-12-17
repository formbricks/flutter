/// SDK Core in the SDK's real 0×0 WebView, on a device, through the public
/// API and the `Formbricks` widget. A "restart" in the conformance README is a
/// remount of the widget: the shell starts SDK Core again from the saved
/// string, as an app does when the widget comes back.
///
/// The survey page itself is stubbed (`webViewHostBuilder`), so no renderer is
/// needed; the golden journey covers that against a real server. The server
/// is a `dart:io` one on the device's loopback, reached through the shell's
/// own HTTP client.
library;

// The tests swap the SDK's shell for one that runs a given copy of SDK Core,
// and patrol_test/ is not a folder the analyzer counts as tests.
// ignore_for_file: implementation_imports, invalid_use_of_visible_for_testing_member

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/formbricks.dart';
import 'package:formbricks/src/sdk_core/sdk_core_copy_store.dart';
import 'package:formbricks/src/sdk_core/sdk_core_loader.dart';
import 'package:formbricks/src/sdk_core/sdk_core_shell.dart';
import 'package:formbricks/src/sdk_core/sdk_core_source.dart';
import 'package:formbricks/src/sdk_core/webview_sdk_core_engine.dart';
import 'package:formbricks/src/widgets/formbricks_widget.dart'
    show replayMemoryState, sdkCoreShell;
import 'package:formbricks/src/widgets/webview_event.dart';
import 'package:formbricks/src/widgets/webview_navigation.dart';
import 'package:http/http.dart' as http;
import 'package:patrol/patrol.dart';

const _workspaceId = 'workspace-1';
const _resultPrefix = '[formbricks-conformance] ';
const _checks = [
  'baseline.timers',
  'baseline.globals',
  'start.preferredLanguages',
  'http.roundTrip',
  'http.status',
  'http.otherOrigin',
  'messages.unknown',
  'survey.oneEnd',
  'survey.busy',
  'storage.order',
  'storage.saved',
  'storage.removed',
  'queue.order',
  'protocol.mismatch',
  'queue.notSetup',
];

void main() {
  patrolTest('the conformance script passes in the 0×0 WebView', ($) async {
    final server = await _Server.start(_conformanceAnswer);
    final source = SdkCoreSource(
      code: await rootBundle.loadString(
        'patrol_test/assets/conformance.umd.cjs',
      ),
      version: 'conformance',
      sha256: '',
      kind: SdkCoreSourceKind.test,
    );
    final h = _Harness($, server, _FixedLoader(source));
    await h.run(() async {
      // 1. main: clear storage, start.
      await Formbricks.debugClearStoredConfig();
      await h.mount();
      h.call(Formbricks.track('conformance:main'));
      await h.waitForRun('main');

      // 2. and 3. restart.
      await h.remount();
      h.call(Formbricks.track('conformance:restart'));
      await h.waitForRun('restart');
      await h.remount();
      h.call(Formbricks.track('conformance:removed'));
      await h.waitForRun('removed');

      // 4. Arm the queue run in run 3's copy. 5. Restart, then 105 calls
      // before `ready`. The widget's own `setup` waits first and is kept, so
      // six of the tracks are dropped.
      await Formbricks.debugClearStoredConfig();
      await h.outcome(Formbricks.track('conformance:arm:queue'));
      await h.remount();
      for (var call = 1; call <= 105; call++) {
        h.call(Formbricks.track('conformance:queue:$call'));
      }
      await h.waitForRun('queue');
      expect(
        h.lines.where((l) => l.contains('[WARN] - Dropped ')),
        hasLength(6),
      );

      // 6. and 7. A copy that answers protocol 2 is refused.
      await Formbricks.debugClearStoredConfig();
      await h.remount();
      await h.outcome(Formbricks.track('conformance:arm:protocol-mismatch'));
      final mismatchFrom = h.lines.length;
      await h.remount();
      final mismatch = await h.outcome(
        Formbricks.track('conformance:after-mismatch'),
      );
      final reachedCopy = h
          .records(from: mismatchFrom)
          .any((r) => r['kind'] == 'check');
      h.harnessCheck(
        'protocol.mismatch',
        mismatch is NotSetupError && !reachedCopy,
        'the call ended as $mismatch, reached the copy: $reachedCopy',
      );

      // 8. and 9. A copy that never sends `ready`: calls end as not_setup
      // within 15 s. The clock starts at the remount, so it also counts the
      // page load; the 10 s ready limit starts only once the code runs.
      await Formbricks.debugClearStoredConfig();
      await h.remount();
      await h.outcome(Formbricks.track('conformance:arm:never-ready'));
      await h.remount();
      final started = DateTime.now();
      final outcomes = await h.outcomes([
        for (var i = 0; i < 3; i++) Formbricks.track('conformance:never-ready'),
      ]);
      final took = DateTime.now().difference(started);
      h.harnessCheck(
        'queue.notSetup',
        outcomes.every((o) => o is NotSetupError) &&
            took < const Duration(seconds: 15),
        '$outcomes after ${took.inMilliseconds} ms',
      );
      await Formbricks.debugClearStoredConfig();
    });

    final verdicts = h.verdicts();
    for (final check in _checks) {
      final (ok, message) = verdicts[check] ?? (false, 'no result arrived');
      expect(ok, isTrue, reason: '$check: $message');
    }
    await server.close();
  });

  patrolTest(
    'the bundled copy sets up, shows a survey once, and keeps that across a '
    'remount',
    ($) async {
      final server = await _Server.start(_workspaceAnswer);
      final source = (await loadBundledSdkCore())!;
      final h = _Harness($, server, _FixedLoader(source));
      await h.run(() async {
        await Formbricks.debugClearStoredConfig();
        // Before the widget mounts, as a host pushing context at launch does.
        Formbricks.setEmbeddedData({'plan': 'pro'});
        await h.mount();
        await h.waitUntil(
          'SDK Core is ready',
          () => sdkCoreShell.state == SdkCoreState.ready,
        );
        expect(
          h.lines.where((l) => l.contains('[INFO] - SDK Core ')).toList(),
          [
            contains(
              '[INFO] - SDK Core ${source.version} (bundled), protocol 1',
            ),
          ],
          reason: 'one info line after ready',
        );
        final environment = await h.waitFor(
          'the workspace is fetched',
          () => server.requests.firstWhereOrNull(
            (r) => r.path == '/api/v1/client/$_workspaceId/environment',
          ),
        );
        expect(environment.queryParameters['sdk'], 'flutter');
        expect(environment.queryParameters['core'], source.version);

        // The survey shows with SDK Core's props.
        expect(
          await h.outcome(Formbricks.track('checkout')),
          isA<Ok<void, FormbricksError>>(),
        );
        final show = await h.waitFor(
          'the survey shows',
          () => sdkCoreShell.survey.value,
        );
        final props = show.props;
        expect((props['survey']! as Map)['id'], 'survey-once');
        expect(props['appUrl'], server.url);
        expect(props['workspaceId'], _workspaceId);
        expect(props['hiddenFieldsRecord'], {'plan': 'pro'});
        await h.waitUntil('the page is built', () => h.page.onEvent != null);

        // The respondent sees it and closes it; SDK Core saves the display.
        h.page.onEvent!(const DisplayCreatedEvent());
        h.page.onEvent!(const CloseEvent());
        await h.waitUntil(
          'the survey is dismissed',
          () => sdkCoreShell.survey.value == null,
        );
        // The saved workspace already names `survey-once`, so wait for the
        // display record itself, not just the ID.
        await h.waitUntil(
          'the display is saved',
          () async => _savedDisplayFor(
            await Formbricks.debugStoredConfig(),
            'survey-once',
          ),
        );

        // A remount starts SDK Core again from the saved string, so "show
        // once" still holds. SDK Core runs commands one at a time: once the
        // track is answered, it has decided.
        await h.remount();
        expect(
          await h.outcome(Formbricks.track('checkout')),
          isA<Ok<void, FormbricksError>>(),
        );
        await $.pump(const Duration(seconds: 1));
        expect(sdkCoreShell.survey.value, isNull);
        expect(h.engineStarts, 2);
        expect(h.lines.where((l) => l.contains('[ERROR]')), isEmpty);
      });
      await server.close();
    },
  );

  patrolTest(
    "a downloaded copy runs, is kept in the SDK's own folder, and runs from "
    'there on the next mount',
    ($) async {
      final bundled = (await loadBundledSdkCore())!;
      final server = await _Server.start(_downloadAnswer(bundled));
      final store = SdkCoreCopyStore(sdkCoreCopyRoot());
      final h = _Harness(
        $,
        server,
        SdkCoreLoader(
          store: store,
          client: http.Client(),
          loadBundled: loadBundledSdkCore,
        ),
      );
      final info =
          '[INFO] - SDK Core ${bundled.version} (downloaded), protocol 1';
      int infoLines() => h.lines.where((l) => l.contains(info)).length;
      await h.run(() async {
        await Formbricks.debugClearStoredConfig();
        await h.mount();
        await h.waitUntil(
          'the downloaded copy is ready',
          () => infoLines() == 1,
        );
        expect(store.copyInfo(server.url)?.sha256, bundled.sha256);
        expect(
          store.folder(server.url)!.path,
          contains(
            Platform.isAndroid
                ? '/no_backup/formbricks/sdk-core/'
                : '/Library/Application Support/com.formbricks.sdk/sdk-core/',
          ),
        );
        expect(store.startingNote(server.url), isNull);

        await h.remount();
        await h.waitUntil('the stored copy is ready', () => infoLines() == 2);
        expect(
          server.requests.where((r) => r.path == '/js/sdk/mobile.umd.cjs'),
          hasLength(1),
          reason: 'the next mount runs the stored copy without downloading it',
        );
        expect(h.lines.where((l) => l.contains('[ERROR]')), isEmpty);
        store.deleteCopy(server.url);
      });
      await server.close();
    },
  );
}

/// Always runs the one copy a test gives it.
class _FixedLoader implements SdkCoreLoading {
  _FixedLoader(this.source);

  final SdkCoreSource source;

  @override
  Future<SdkCoreSource?> pickCopy(String? appUrl) async => source;

  @override
  Future<SdkCoreSource?> bundledCopy() async => source;

  @override
  void willStart(SdkCoreSource source) {}

  @override
  void didStart(SdkCoreSource source) {}

  @override
  void didFail(SdkCoreSource source) {}

  @override
  void didStop(SdkCoreSource source) {}
}

/// Serves the bundled copy as the server's download, next to the workspace.
_Reply Function(HttpRequest, String, _Server) _downloadAnswer(
  SdkCoreSource copy,
) =>
    (request, body, server) => switch (request.uri.path) {
      '/js/sdk/mobile.json' => (
        status: 200,
        headers: _json,
        body: jsonEncode({
          'copies': [
            {
              'protocol': 1,
              'version': copy.version,
              'sha256': copy.sha256,
              'url': 'mobile.umd.cjs?v=${copy.sha256.substring(0, 12)}',
            },
          ],
        }),
      ),
      '/js/sdk/mobile.umd.cjs' => (
        status: 200,
        headers: const {},
        body: copy.code,
      ),
      _ => _workspaceAnswer(request, body, server),
    };

/// Mounts and remounts the `Formbricks` widget on a shell that runs [source]
/// against [server], and keeps every log line.
class _Harness {
  _Harness(this.$, this.server, SdkCoreLoading loader) {
    sdkCoreShell = SdkCoreShell(
      loader: loader,
      makeEngine: () {
        engineStarts++;
        return WebViewSdkCoreEngine();
      },
      httpClient: http.Client(),
      onReady: replayMemoryState,
    );
  }

  final PatrolIntegrationTester $;
  final _Server server;
  final List<String> lines = [];
  final _StubPage page = _StubPage();
  final Map<String, (bool, String)> _harnessChecks = {};
  int engineStarts = 0;
  int _mounts = 0;

  /// Runs [body] with the log captured. flutter_test checks that `debugPrint`
  /// is restored before any tear-down runs.
  Future<void> run(Future<void> Function() body) async {
    final original = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      lines.add(message ?? '');
      original(message, wrapWidth: wrapWidth);
    };
    try {
      await body();
    } finally {
      debugPrint = original;
      await $.pumpWidget(const SizedBox());
      await $.pump();
    }
  }

  Future<void> mount() async {
    page.onEvent = null;
    await $.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Formbricks(
            key: ValueKey(++_mounts),
            appUrl: server.url,
            workspaceId: _workspaceId,
            logLevel: LogLevel.debug,
            webViewHostBuilder: page.build,
          ),
        ),
      ),
    );
  }

  /// The README's "restart": the widget goes away, which stops SDK Core,
  /// and comes back, which starts it again on the same storage.
  Future<void> remount() async {
    await $.pumpWidget(const MaterialApp(home: SizedBox()));
    await $.pump();
    await mount();
  }

  /// A call whose answer the test doesn't wait for.
  void call(Future<Object?> answer) =>
      unawaited(answer.then<void>((_) {}, onError: (Object _) {}));

  /// What [answer] ended with: the result, or the error it threw.
  Future<Object?> outcome(Future<Object?> answer) async =>
      (await outcomes([answer])).single;

  /// What each of [answers] ended with, pumping frames meanwhile.
  Future<List<Object?>> outcomes(List<Future<Object?>> answers) async {
    final settled = <Object?>[];
    final all = Future.wait([
      for (final a in answers)
        a.then<Object?>((r) => r, onError: (Object e) => e),
    ]).then(settled.addAll);
    var done = false;
    unawaited(all.then((_) => done = true));
    await waitUntil('calls are answered', () => done);
    return settled;
  }

  Future<void> waitUntil(
    String what,
    FutureOr<bool> Function() condition, {
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!await condition()) {
      if (DateTime.now().isAfter(deadline)) fail('timed out waiting: $what');
      await $.pump(const Duration(milliseconds: 100));
    }
  }

  Future<T> waitFor<T extends Object>(String what, T? Function() value) async {
    await waitUntil(what, () => value() != null);
    return value()!;
  }

  Future<void> waitForRun(String run) => waitUntil(
    'the $run run reported',
    () => records().any((r) => r['kind'] == 'run' && r['run'] == run),
  );

  /// The conformance results logged since line [from].
  Iterable<Map<String, Object?>> records({int from = 0}) sync* {
    for (final line in lines.skip(from)) {
      final at = line.indexOf(_resultPrefix);
      if (at < 0) continue;
      final record = jsonDecode(line.substring(at + _resultPrefix.length));
      if (record is Map<String, Object?>) yield record;
    }
  }

  void harnessCheck(String name, bool ok, String message) =>
      _harnessChecks[name] = (ok, message);

  /// One verdict per check: a failing report beats a passing one.
  Map<String, (bool, String)> verdicts() {
    final verdicts = <String, (bool, String)>{};
    final reported = [
      for (final r in records())
        if (r['kind'] == 'check' && r['check'] is String)
          (r['check']! as String, (r['ok'] == true, '${r['message']}')),
      for (final MapEntry(:key, :value) in _harnessChecks.entries) (key, value),
    ];
    for (final (name, verdict) in reported) {
      if (verdicts[name]?.$1 != false) verdicts[name] = verdict;
    }
    return verdicts;
  }
}

/// The survey page, stubbed: it keeps the event callback so the test can play
/// the respondent.
class _StubPage {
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
    return const SizedBox.expand();
  }
}

typedef _Reply = ({int status, Map<String, String> headers, String body});

/// A server on the device's loopback, at `127.0.0.1` and, on the same port,
/// `::1`, so `http://localhost:<port>` reaches it too: the conformance
/// README's second origin.
class _Server {
  _Server._(this._servers, this._answer) {
    for (final server in _servers) {
      server.listen(_serve);
    }
  }

  static Future<_Server> start(
    _Reply Function(HttpRequest request, String body, _Server server) answer,
  ) async {
    final v4 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final v6 = await HttpServer.bind(InternetAddress.loopbackIPv6, v4.port);
    return _Server._([v4, v6], answer);
  }

  final List<HttpServer> _servers;
  final _Reply Function(HttpRequest request, String body, _Server server)
  _answer;
  final List<Uri> requests = [];

  String get url => 'http://127.0.0.1:${_servers.first.port}';
  String get otherOrigin => 'http://localhost:${_servers.first.port}';

  Future<void> _serve(HttpRequest request) async {
    requests.add(request.uri);
    final body = await utf8.decodeStream(request);
    final reply = _answer(request, body, this);
    request.response.statusCode = reply.status;
    reply.headers.forEach(request.response.headers.set);
    request.response.add(utf8.encode(reply.body));
    await request.response.close();
  }

  Future<void> close() =>
      Future.wait([for (final s in _servers) s.close(force: true)]);
}

const _json = {'content-type': 'application/json'};

/// The README's test server.
_Reply _conformanceAnswer(HttpRequest request, String body, _Server server) =>
    switch ((request.method, request.uri.path)) {
      ('GET', '/conformance/config') => (
        status: 200,
        headers: _json,
        body: jsonEncode({'otherOrigin': server.otherOrigin}),
      ),
      ('POST', '/conformance/echo') => (
        status: 201,
        headers: {
          ..._json,
          'X-Conformance': request.headers.value('x-conformance') ?? '',
        },
        body: body,
      ),
      _ => (status: 404, headers: const {}, body: 'Not found'),
    };

/// A workspace with one code action, `checkout`, and one survey it shows once.
_Reply _workspaceAnswer(HttpRequest request, String body, _Server server) {
  if (request.uri.path != '/api/v1/client/$_workspaceId/environment') {
    return (
      status: 404,
      headers: _json,
      body: jsonEncode({'code': 'not_found', 'message': 'Not found'}),
    );
  }
  const actionClass = {
    'id': 'action-checkout',
    'key': 'checkout',
    'type': 'code',
    'name': 'checkout',
    'noCodeConfig': null,
  };
  final expiresAt = DateTime.now().toUtc().add(const Duration(hours: 1));
  return (
    status: 200,
    headers: _json,
    body: jsonEncode({
      'data': {
        'expiresAt': expiresAt.toIso8601String(),
        'data': {
          'surveys': [
            {
              'id': 'survey-once',
              'name': 'Show once',
              'welcomeCard': null,
              'questions': <Object>[],
              'variables': <Object>[],
              'type': 'app',
              'showLanguageSwitch': null,
              'endings': <Object>[],
              'autoClose': null,
              'status': 'inProgress',
              'recontactDays': null,
              'displayLimit': null,
              'displayOption': 'displayOnce',
              'hiddenFields': {'enabled': false},
              'delay': 0,
              'workspaceOverwrites': null,
              'isBackButtonHidden': false,
              'isAutoProgressingEnabled': false,
              'recaptcha': null,
              'languages': <Object>[],
              'triggers': [
                {'actionClass': actionClass},
              ],
              'displayPercentage': null,
              'segment': null,
            },
          ],
          'actionClasses': [actionClass],
          'settings': {
            'recontactDays': 0,
            'clickOutsideClose': true,
            'overlay': 'none',
            'placement': 'bottomRight',
            'inAppSurveyBranding': true,
            'styling': {'allowStyleOverwrite': false},
          },
        },
      },
    }),
  );
}

extension<T> on List<T> {
  T? firstWhereOrNull(bool Function(T) test) {
    for (final item in this) {
      if (test(item)) return item;
    }
    return null;
  }
}

/// Whether SDK Core's saved data holds a display of [surveyId]
/// (`user.data.displays`, spec section 4).
bool _savedDisplayFor(String? saved, String surveyId) {
  if (saved == null) return false;
  final decoded = jsonDecode(saved);
  if (decoded is! Map) return false;
  final user = decoded['user'];
  final data = user is Map ? user['data'] : null;
  final displays = data is Map ? data['displays'] : null;
  return displays is List &&
      displays.any((d) => d is Map && d['surveyId'] == surveyId);
}
