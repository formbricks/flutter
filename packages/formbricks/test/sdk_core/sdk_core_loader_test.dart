// The Loader against a fake server (spec section 5, Testing Decision 9): a
// real `dart:io` server on the loopback, the real store in a temporary folder
// and the real shell, so each case checks what actually starts and what the
// `info` line says. The copies are [FakeCopy] scripts, played by
// [ScriptedEngine].
//
// No test binding here: it would answer every real HTTP request with a 400.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/common/logger.dart';
import 'package:formbricks/src/sdk_core/sdk_core_copy_store.dart';
import 'package:formbricks/src/sdk_core/sdk_core_engine.dart';
import 'package:formbricks/src/sdk_core/sdk_core_hash.dart';
import 'package:formbricks/src/sdk_core/sdk_core_http.dart';
import 'package:formbricks/src/sdk_core/sdk_core_loader.dart';
import 'package:formbricks/src/sdk_core/sdk_core_shell.dart';
import 'package:formbricks/src/sdk_core/sdk_core_source.dart';
import 'package:formbricks/src/sdk_version.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _bundledVersion = '0.0.1-bundled';
const _tenSeconds = Duration(seconds: 10);

void main() {
  late _Server server;
  late Directory root;
  late SdkCoreCopyStore store;
  late String appUrl;
  late SdkCoreSource bundled;
  late SdkCoreEngine Function() nextEngine;
  final lines = <String>[];
  final running = <(SdkCoreShell, Object)>[];
  final originalDebugPrint = debugPrint;

  setUp(() async {
    server = await _Server.start();
    root = Directory.systemTemp.createTempSync('sdk-core-loader');
    store = SdkCoreCopyStore(root);
    appUrl = server.url;
    bundled = FakeCopy(_bundledVersion).source(SdkCoreSourceKind.bundled);
    nextEngine = ScriptedEngine.new;
    SharedPreferences.setMockInitialValues({});
    Logger.configure(level: LogLevel.debug);
    lines.clear();
    debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
  });

  void quit() {
    for (final (shell, host) in running) {
      shell.unmount(host);
    }
    running.clear();
  }

  tearDown(() async {
    quit();
    debugPrint = originalDebugPrint;
    Logger.resetInstance();
    await server.close();
    root.deleteSync(recursive: true);
  });

  /// The text of every line logged at [tag].
  List<String> logged(String tag) => [
    for (final line in lines)
      if (line.contains('[$tag] - ')) line.split('[$tag] - ').last,
  ];

  List<String> infoLines() =>
      logged('INFO').where((l) => l.startsWith('SDK Core ')).toList();

  String info(String version, String kind) =>
      'SDK Core $version ($kind), protocol 1';

  final bundledInfo = info(_bundledVersion, 'bundled');

  Future<void> waitUntil(String what, bool Function() condition) async {
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(end)) fail('Timed out waiting until $what');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> waitForLog(String text) => waitUntil(
    'a log line with $text',
    () => lines.any((l) => l.contains(text)),
  );

  /// Starts a shell, as an app launch mounting the widget does.
  SdkCoreShell start({
    Duration readyTimeout = _tenSeconds,
    Duration firstStartDeadline = _tenSeconds,
  }) {
    final source = bundled;
    final shell = SdkCoreShell(
      loader: SdkCoreLoader(
        store: store,
        client: http.Client(),
        loadBundled: () async => source,
        firstStartDeadline: firstStartDeadline,
      ),
      makeEngine: () => nextEngine(),
      httpClient: http.Client(),
      timeout: readyTimeout,
    )..appUrl = appUrl;
    final host = Object();
    running.add((shell, host));
    shell.mount(host);
    return shell;
  }

  /// [start], then waits for `ready`.
  Future<SdkCoreShell> launch({
    Duration readyTimeout = _tenSeconds,
    Duration firstStartDeadline = _tenSeconds,
  }) async {
    final shell = start(
      readyTimeout: readyTimeout,
      firstStartDeadline: firstStartDeadline,
    );
    await waitUntil('ready', () => shell.state == SdkCoreState.ready);
    return shell;
  }

  /// Downloads [copy] on a first start and quits, leaving it stored.
  Future<void> storeCopy(FakeCopy copy) async {
    server.serve(copy);
    await launch();
    expect(store.copyInfo(appUrl)?.sha256, copy.sha256);
    quit();
  }

  Future<String?> track(SdkCoreShell shell) async =>
      (await shell.call('track', {'code': 'a'})).code;

  group('first start', () {
    test('runs the downloaded copy and stores it', () async {
      final copy = FakeCopy('1.3.0');
      server.serve(copy);
      final shell = start();
      // A call made while the copy downloads waits for it.
      expect(await track(shell), isNull);

      expect(infoLines(), [info('1.3.0', 'downloaded')]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(server.requests, [
        '/js/sdk/mobile.json',
        '/js/sdk/${copy.fileName}',
      ], reason: 'one manifest read per start');
      expect(store.copyInfo(appUrl), (
        appUrl: appUrl,
        protocol: 1,
        version: '1.3.0',
        sha256: copy.sha256,
      ));
      expect(store.startingNote(appUrl), isNull);
    });

    test('keeps a path in the app URL for the manifest and the file', () async {
      appUrl = '${server.url}/formbricks/';
      final copy = FakeCopy('1.3.0');
      server.serve(copy);
      await launch();
      expect(server.requests, [
        '/formbricks/js/sdk/mobile.json',
        '/formbricks/js/sdk/${copy.fileName}',
      ]);
      expect(infoLines(), [info('1.3.0', 'downloaded')]);
    });

    test('offline: runs the bundled copy and stores nothing', () async {
      server.serveOffline();
      await launch();
      expect(infoLines(), [bundledInfo]);
      expect(store.copyInfo(appUrl), isNull);
    });

    test(
      'a server without a manifest (before 6.3) runs the bundled copy',
      () async {
        server.serveStatus(404);
        await launch();
        expect(infoLines(), [bundledInfo]);
        expect(server.requests, ['/js/sdk/mobile.json']);
      },
    );

    test('a 5xx runs the bundled copy', () async {
      server.serveStatus(503);
      await launch();
      expect(infoLines(), [bundledInfo]);
      expect(logged('DEBUG'), contains('GET $appUrl/js/sdk/mobile.json → 503'));
    });

    test('a manifest it cannot use runs the bundled copy', () async {
      final copy = FakeCopy('1.3.0');
      final entry = {
        'protocol': 1,
        'version': '1.3.0',
        'sha256': copy.sha256,
        'url': copy.fileName,
      };
      final manifests = {
        'not JSON': 'oops',
        'no copies': '{}',
        'only another protocol': jsonEncode({
          'copies': [
            {...entry, 'protocol': 2},
          ],
        }),
        'a protocol as a string': jsonEncode({
          'copies': [
            {...entry, 'protocol': '1'},
          ],
        }),
        'no valid hash': jsonEncode({
          'copies': [
            {...entry, 'sha256': 'abc'},
          ],
        }),
      };
      for (final MapEntry(key: name, value: manifest) in manifests.entries) {
        server.answer = (uri) =>
            (status: 200, body: manifest, delay: Duration.zero);
        lines.clear();
        await launch();
        expect(infoLines(), [bundledInfo], reason: name);
        quit();
      }
      expect(server.requests.where((r) => r.contains('umd.cjs')), isEmpty);
      expect(store.copyInfo(appUrl), isNull);
    });

    test('past the 10 s budget: the bundled copy runs, and the late download '
        'is kept for the next start', () async {
      final copy = FakeCopy('1.3.0');
      server.serve(copy, fileDelay: const Duration(milliseconds: 600));
      await launch(firstStartDeadline: const Duration(milliseconds: 150));
      expect(infoLines(), [bundledInfo]);
      expect(
        logged('WARN'),
        contains(
          'SDK Core could not be downloaded within 150 ms; the bundled copy '
          'runs instead',
        ),
      );

      await waitUntil(
        'the late download is stored',
        () => store.copyInfo(appUrl) != null,
      );
      quit();
      server.serveOffline();
      await launch();
      expect(infoLines().last, info('1.3.0', 'downloaded'));
    });

    test('a download that fails the hash check never runs', () async {
      final copy = FakeCopy('1.3.0');
      final cutOff = copy.code.substring(0, 20);
      server.serve(copy, fileBody: cutOff);
      await launch();

      expect(infoLines(), [bundledInfo]);
      expect(logged('ERROR'), [
        'SDK Core 1.3.0 failed the hash check: the manifest says '
            '${copy.sha256}, the download is ${sha256Hex(utf8.encode(cutOff))}. '
            "It doesn't run; the bundled copy runs instead.",
      ]);
      expect(store.copyInfo(appUrl), isNull);
    });

    test('a file on another origin is never fetched', () async {
      final port = Uri.parse(server.url).port;
      final urls = [
        'https://elsewhere.test/mobile.umd.cjs',
        '//elsewhere.test/mobile.umd.cjs',
        'http://localhost:$port/mobile.umd.cjs',
        'https://127.0.0.1:$port/mobile.umd.cjs',
      ];
      for (final url in urls) {
        server
          ..requests.clear()
          ..serve(FakeCopy('1.3.0'), url: url);
        await launch();
        expect(infoLines().last, bundledInfo, reason: url);
        expect(server.requests, ['/js/sdk/mobile.json'], reason: url);
        quit();
      }
      expect(
        logged('WARN').where((l) => l.contains("only the app URL's origin")),
        hasLength(urls.length),
      );
    });

    test('a copy that cannot be stored runs the bundled copy', () async {
      store = SdkCoreCopyStore(null);
      server.serve(FakeCopy('1.3.0'));
      await launch();
      expect(infoLines(), [bundledInfo]);
      expect(
        logged('WARN').single,
        startsWith('SDK Core 1.3.0 could not be stored'),
      );
    });
  });

  group('an app URL that is not https', () {
    const httpUrl = 'http://app.formbricks.test';

    SdkCoreLoader loaderCounting(List<Uri> requests) => SdkCoreLoader(
      store: store,
      client: MockClient((request) async {
        requests.add(request.url);
        return http.Response('', 404);
      }),
      loadBundled: () async => bundled,
    );

    test('never downloads; the bundled copy runs', () async {
      final requests = <Uri>[];
      final loader = loaderCounting(requests);
      expect((await loader.pickCopy(httpUrl))!.kind, SdkCoreSourceKind.bundled);
      loader.didStart(bundled);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(requests, isEmpty);
      expect(logged('DEBUG').join('\n'), contains('not https'));
    });

    test('never runs a stored copy', () async {
      final copy = FakeCopy('1.3.0');
      store.saveCopy((
        appUrl: httpUrl,
        protocol: 1,
        version: '1.3.0',
        sha256: copy.sha256,
      ), copy.bytes);
      final picked = await loaderCounting([]).pickCopy(httpUrl);
      expect(picked!.kind, SdkCoreSourceKind.bundled);
    });

    test('is allowed on a loopback host, for local development', () {
      for (final url in [
        'https://app.formbricks.test',
        'http://localhost:3000',
        'http://formbricks.localhost',
        'http://127.0.0.1:3000',
        'http://[::1]:3000',
      ]) {
        expect(allowsSdkCoreDownload(url), isTrue, reason: url);
      }
      for (final url in [
        httpUrl,
        'http://192.168.1.10:3000',
        'http://localhost.evil.test',
        'ftp://app.formbricks.test',
      ]) {
        expect(allowsSdkCoreDownload(url), isFalse, reason: url);
      }
    });
  });

  group('later starts', () {
    test('run the stored copy without waiting for the network', () async {
      await storeCopy(FakeCopy('1.3.0'));
      server.serveOffline();
      await launch();
      expect(infoLines().last, info('1.3.0', 'downloaded'));
    });

    test('a stored copy that fails the hash check on disk runs the bundled '
        'copy', () async {
      final copy = FakeCopy('1.3.0');
      await storeCopy(copy);
      const tampered = '//{}';
      File(
        '${store.folder(appUrl)!.path}/${copy.sha256}.umd.cjs',
      ).writeAsStringSync(tampered);

      server.serveOffline();
      await launch();
      expect(infoLines().last, bundledInfo);
      expect(logged('ERROR'), [
        'The stored SDK Core 1.3.0 failed the hash check: expected '
            '${copy.sha256}, found ${sha256Hex(utf8.encode(tampered))}. '
            "It doesn't run; the bundled copy runs instead.",
      ]);
      expect(
        store.copyInfo(appUrl),
        isNull,
        reason: 'the next update replaces it',
      );
    });

    test(
      'a stored copy that is missing its file runs the bundled copy',
      () async {
        final copy = FakeCopy('1.3.0');
        await storeCopy(copy);
        File(
          '${store.folder(appUrl)!.path}/${copy.sha256}.umd.cjs',
        ).deleteSync();
        server.serveOffline();
        await launch();
        expect(infoLines().last, bundledInfo);
        expect(logged('WARN'), contains(contains('could not be read')));
        expect(store.copyInfo(appUrl), isNull);
      },
    );

    test('a stored copy of another protocol does not run', () async {
      final copy = FakeCopy('2.0.0', protocol: 2, readyProtocol: 2);
      store.saveCopy((
        appUrl: appUrl,
        protocol: 2,
        version: '2.0.0',
        sha256: copy.sha256,
      ), copy.bytes);
      await launch();
      expect(infoLines(), [bundledInfo]);
      expect(logged('WARN'), contains(contains('speaks protocol 2')));
      expect(store.copyInfo(appUrl), isNull);
    });

    test('a stored copy from another app URL does not run', () async {
      final copy = FakeCopy('1.3.0');
      await storeCopy(copy);
      // Its record names another app URL than the folder it sits in.
      final record = File('${store.folder(appUrl)!.path}/copy.json');
      record.writeAsStringSync(
        record.readAsStringSync().replaceAll(appUrl, 'https://other.test'),
      );
      server.serveOffline();
      await launch();
      expect(infoLines().last, bundledInfo);
      expect(logged('WARN'), contains(contains('came from another app URL')));
    });

    test('a stored copy marked bad does not run', () async {
      final copy = FakeCopy('1.3.0');
      await storeCopy(copy);
      store.setBadCopy((sha256: copy.sha256, sdkVersion: sdkVersion), appUrl);
      server.serveOffline();
      await launch();
      expect(infoLines().last, bundledInfo);
      expect(logged('WARN'), contains(contains('it is marked bad')));
    });

    test('each app URL has its own stored copy', () async {
      final copy = FakeCopy('1.3.0');
      await storeCopy(copy);
      final first = appUrl;
      appUrl = '${server.url}/other';
      server.serveOffline();
      await launch();
      expect(infoLines().last, bundledInfo);
      expect(store.copyInfo(first)?.sha256, copy.sha256);
      expect(store.folder(first)!.path, isNot(store.folder(appUrl)!.path));
      expect(store.folder(first)!.path, store.folder('$first/')!.path);
    });
  });

  group('updates after ready', () {
    test(
      'run from the next start, and a rollback is just another update',
      () async {
        final first = FakeCopy('1.3.0');
        final second = FakeCopy('1.4.0');
        await storeCopy(first);

        server
          ..requests.clear()
          ..serve(second);
        await launch();
        expect(
          infoLines().last,
          info('1.3.0', 'downloaded'),
          reason: 'the stored copy runs this start',
        );
        await waitUntil(
          '1.4.0 replaces the stored copy',
          () => store.copyInfo(appUrl)?.version == '1.4.0',
        );
        expect(server.requests, [
          '/js/sdk/mobile.json',
          '/js/sdk/${second.fileName}',
        ]);
        quit();

        // Rollback: the manifest names the older copy again.
        server.serve(first);
        await launch();
        expect(infoLines().last, info('1.4.0', 'downloaded'));
        await waitUntil(
          '1.3.0 is back',
          () => store.copyInfo(appUrl)?.version == '1.3.0',
        );
        quit();

        server.serveOffline();
        await launch();
        expect(infoLines().last, info('1.3.0', 'downloaded'));
      },
    );

    test('the same hash is not downloaded again', () async {
      final copy = FakeCopy('1.3.0');
      await storeCopy(copy);
      server
        ..requests.clear()
        ..serve(copy);
      await launch();
      await waitUntil(
        'the manifest is read',
        () => server.requests.contains('/js/sdk/mobile.json'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(server.requests, ['/js/sdk/mobile.json']);
    });

    test('an update that fails the hash check keeps the stored copy', () async {
      final stored = FakeCopy('1.3.0');
      final next = FakeCopy('1.4.0');
      await storeCopy(stored);

      server.serve(next, fileBody: 'mixed CDN copy');
      await launch();
      await waitForLog('SDK Core 1.4.0 failed the hash check');
      expect(logged('ERROR'), [
        'SDK Core 1.4.0 failed the hash check: the manifest says '
            '${next.sha256}, the download is '
            "${sha256Hex(utf8.encode('mixed CDN copy'))}. It doesn't run; the "
            'stored SDK Core 1.3.0 stays in use.',
      ]);
      expect(store.copyInfo(appUrl)?.sha256, stored.sha256);
    });

    test('a manifest 404 deletes the stored copy', () async {
      await storeCopy(FakeCopy('1.3.0'));
      server.serveStatus(404);
      await launch();
      expect(infoLines().last, info('1.3.0', 'downloaded'));
      await waitUntil(
        'the stored copy is deleted',
        () => store.copyInfo(appUrl) == null,
      );
      expect(
        logged('INFO'),
        contains(
          'The server has no SDK Core manifest; removed the stored copy',
        ),
      );
    });

    test('a 5xx or a network error deletes nothing', () async {
      final copy = FakeCopy('1.3.0');
      await storeCopy(copy);

      server.serveStatus(503);
      await launch();
      await waitForLog('/js/sdk/mobile.json → 503');
      expect(store.copyInfo(appUrl)?.sha256, copy.sha256);
      quit();

      server.serveOffline();
      await launch();
      await waitForLog('/js/sdk/mobile.json → network error');
      expect(store.copyInfo(appUrl)?.sha256, copy.sha256);
    });
  });

  group('a bad copy', () {
    /// The fallback ran in the same session: the bundled copy answers calls,
    /// the downloaded copy is deleted and its hash marked bad.
    Future<void> expectGaveWay(
      FakeCopy copy,
      SdkCoreShell shell,
      String reason,
    ) async {
      expect(infoLines(), [bundledInfo]);
      expect(await track(shell), isNull);
      final errors = logged('ERROR');
      expect(errors, hasLength(1));
      expect(errors.single, contains(reason));
      expect(
        errors.single,
        endsWith('It is removed; the bundled copy starts instead.'),
      );
      expect(store.badCopy(appUrl)?.sha256, copy.sha256);
      expect(store.copyInfo(appUrl), isNull);
      expect(store.startingNote(appUrl), isNull);
    }

    test('that throws during start gives way to the bundled copy, and is not '
        'downloaded again', () async {
      final broken = FakeCopy('1.3.0', onStart: OnStart.throws);
      server.serve(broken);
      final shell = await launch();
      await expectGaveWay(
        broken,
        shell,
        'SDK Core 1.3.0 (downloaded) threw '
        'during start: boom',
      );

      quit();
      server.requests.clear();
      await launch();
      await waitForLog(
        'SDK Core 1.3.0 is marked bad; not downloading it again',
      );
      expect(server.requests, ['/js/sdk/mobile.json']);
      expect(infoLines().last, bundledInfo);
    });

    test('that sends no ready in time gives way', () async {
      final silent = FakeCopy('1.3.0', onStart: OnStart.silent);
      server.serve(silent);
      final shell = await launch(
        readyTimeout: const Duration(milliseconds: 300),
      );
      await expectGaveWay(
        silent,
        shell,
        'SDK Core 1.3.0 (downloaded) sent no '
        'ready within',
      );
    });

    test('that reports another protocol gives way', () async {
      final other = FakeCopy('1.3.0', readyProtocol: 2);
      server.serve(other);
      final shell = await launch();
      await expectGaveWay(
        other,
        shell,
        'Refused SDK Core 1.3.0 (downloaded): '
        'protocol 2, this shell speaks 1',
      );
    });

    test('that fails once its code runs gives way', () async {
      final failing = FakeCopy('1.3.0', onStart: OnStart.fails);
      server.serve(failing);
      final shell = await launch();
      await expectGaveWay(failing, shell, 'createSdkCore threw');
    });

    test('then the bundled copy failing breaks the shell', () async {
      bundled = FakeCopy(
        '0.0.1',
        onStart: OnStart.throws,
      ).source(SdkCoreSourceKind.bundled);
      server.serve(FakeCopy('1.3.0', onStart: OnStart.throws));
      final shell = start();
      expect(await track(shell), 'not_setup');
      expect(shell.state, SdkCoreState.broken);
      expect(
        logged('ERROR').last,
        startsWith('SDK Core 0.0.1 (bundled) threw during start'),
      );
    });

    test('the crash guard: a copy that was starting when the app died is bad '
        'on the next start', () async {
      final hanging = FakeCopy('1.3.0', onStart: OnStart.silent);
      server.serve(hanging);
      start();
      await waitUntil(
        'the note is written before the code runs',
        () => store.startingNote(appUrl) == hanging.sha256,
      );

      // The app dies before `ready`: nothing clears the note. The next launch
      // is another session on the same device.
      server.serveOffline();
      await launch();
      expect(infoLines().last, bundledInfo);
      expect(
        logged('WARN'),
        contains(
          'SDK Core ${hanging.sha256.substring(0, 12)} sent no ready on the '
          "last start; it counts as bad and doesn't run again",
        ),
      );
      expect(store.badCopy(appUrl)?.sha256, hanging.sha256);
      expect(store.copyInfo(appUrl), isNull);
      expect(store.startingNote(appUrl), isNull);
    });

    test('a widget that unmounts before ready leaves the copy good', () async {
      final copy = FakeCopy('1.3.0', onStart: OnStart.silent);
      server.serve(copy);
      start();
      await waitUntil(
        'the note is written',
        () => store.startingNote(appUrl) == copy.sha256,
      );
      quit();
      await waitUntil(
        'the note is cleared',
        () => store.startingNote(appUrl) == null,
      );
      expect(store.copyInfo(appUrl)?.sha256, copy.sha256);
      expect(store.badCopy(appUrl), isNull);
    });

    test(
      'an engine that cannot start never counts against the stored copy',
      () async {
        final copy = FakeCopy('1.3.0');
        await storeCopy(copy);
        nextEngine = () => ScriptedEngine(engineFailure: 'no WebView');
        server.serveOffline();
        final shell = start();
        await waitUntil(
          'the shell breaks',
          () => shell.state == SdkCoreState.broken,
        );
        expect(store.copyInfo(appUrl)?.sha256, copy.sha256);
        expect(store.badCopy(appUrl), isNull);
        expect(store.startingNote(appUrl), isNull);
        quit();

        nextEngine = ScriptedEngine.new;
        await launch();
        expect(infoLines().last, info('1.3.0', 'downloaded'));
      },
    );

    test('its hash is forgotten when the manifest names another', () async {
      store.setBadCopy((sha256: 'a' * 64, sdkVersion: sdkVersion), appUrl);
      server.serve(FakeCopy('1.3.1'));
      await launch();
      expect(infoLines(), [info('1.3.1', 'downloaded')]);
      expect(store.badCopy(appUrl), isNull);
    });

    test('its hash is forgotten when the SDK release changes', () async {
      final copy = FakeCopy('1.3.0');
      store.setBadCopy((sha256: copy.sha256, sdkVersion: '2.3.0'), appUrl);
      server.serve(copy);
      await launch();
      expect(infoLines(), [info('1.3.0', 'downloaded')]);
      expect(store.badCopy(appUrl), isNull);
    });
  });

  test(
    'without an app URL the bundled copy runs and nothing is fetched',
    () async {
      final shell = SdkCoreShell(
        loader: SdkCoreLoader(
          store: store,
          client: http.Client(),
          loadBundled: () async => bundled,
        ),
        makeEngine: ScriptedEngine.new,
        httpClient: http.Client(),
      );
      final host = Object();
      running.add((shell, host));
      shell.mount(host);
      await waitUntil('ready', () => shell.state == SdkCoreState.ready);
      expect(infoLines(), [bundledInfo]);
      expect(server.requests, isEmpty);
    },
  );

  test('a save that fails leaves no temporary file behind', () {
    const info = (
      appUrl: 'https://app.test',
      protocol: 1,
      version: '1.0.0',
      sha256: 'abc',
    );
    final folder = store.folder(info.appUrl)!;
    // A folder where the copy goes makes the rename fail.
    Directory(
      '${folder.path}/abc.umd.cjs/in-the-way',
    ).createSync(recursive: true);
    expect(
      () => store.saveCopy(info, [1, 2, 3]),
      throwsA(isA<FileSystemException>()),
    );
    expect(File('${folder.path}/abc.umd.cjs.tmp').existsSync(), isFalse);
  });

  test('the store lives in the app\'s own folder, as on the native SDKs', () {
    const temp = '/data/user/0/com.example/code_cache';
    expect(
      sdkCoreCopyRoot(temp: temp, os: 'android')!.path,
      '/data/user/0/com.example/no_backup/formbricks/sdk-core',
    );
    expect(
      sdkCoreCopyRoot(
        temp: '/var/mobile/Containers/Data/Application/A/tmp',
        os: 'ios',
      )!.path,
      '/var/mobile/Containers/Data/Application/A/Library/Application Support/'
      'com.formbricks.sdk/sdk-core',
    );
    expect(sdkCoreCopyRoot(temp: temp, os: 'linux'), isNull);
  });
}

enum OnStart { ready, throws, silent, fails }

/// A copy of SDK Core for [ScriptedEngine]: its code says what it does.
class FakeCopy {
  FakeCopy(
    this.version, {
    this.protocol = 1,
    this.readyProtocol = 1,
    this.onStart = OnStart.ready,
  });

  final String version;
  final int protocol;
  final int readyProtocol;
  final OnStart onStart;

  String get code =>
      '//${jsonEncode({'version': version, 'readyProtocol': readyProtocol, 'onStart': onStart.name})}';

  List<int> get bytes => utf8.encode(code);

  String get sha256 => sha256Hex(bytes);

  /// The manifest's `url`, relative to the manifest.
  String get fileName => 'mobile.umd.cjs?v=${sha256.substring(0, 12)}';

  SdkCoreSource source(SdkCoreSourceKind kind) =>
      SdkCoreSource(code: code, version: version, sha256: sha256, kind: kind);
}

/// Plays a [FakeCopy]: `ready` with its protocol, a throw during `start`, no
/// `ready` at all, or a failure once its code runs. Every command is `ok`.
/// [engineFailure] fails before the code runs; [hangs] never comes up.
class ScriptedEngine implements SdkCoreEngine {
  ScriptedEngine({this.engineFailure, this.hangs = false});

  final String? engineFailure;
  final bool hangs;
  SdkCoreEngineListener? _listener;
  Map<String, Object?> _script = const {};

  @override
  void start(String code, SdkCoreEngineListener listener) {
    _listener = listener;
    _script = jsonDecode(code.substring(2)) as Map<String, Object?>;
    Timer.run(() {
      if (hangs || _listener == null) return;
      if (engineFailure != null) return listener.onFailure(engineFailure!);
      listener.onCodeWillRun();
      if (_script['onStart'] == OnStart.fails.name) {
        return listener.onFailure('createSdkCore threw');
      }
      listener.onStarted();
    });
  }

  @override
  void send(String json) {
    final message = jsonDecode(json) as Map<String, Object?>;
    Timer.run(() {
      final listener = _listener;
      if (listener == null) return;
      switch ((message['type'], _script['onStart'])) {
        case ('start', 'ready'):
          listener.onMessage(
            jsonEncode({
              'type': 'ready',
              'protocol': _script['readyProtocol'],
              'coreVersion': _script['version'],
            }),
          );
        case ('start', 'throws'):
          listener.onThrow('boom');
        case ('command', _):
          listener.onMessage(
            jsonEncode({
              'type': 'command.result',
              'id': message['id'],
              'ok': true,
            }),
          );
      }
    });
  }

  @override
  void close() => _listener = null;

  @override
  Widget get view => const SizedBox.shrink();
}

/// What the server sends for one request: null drops the connection.
typedef _Reply = ({int status, String body, Duration delay});

/// A `dart:io` server on the loopback that records each `path?query`.
class _Server {
  _Server._(this._server) {
    _server.listen((request) async {
      requests.add('${request.uri}');
      final reply = answer(request.uri);
      if (reply == null) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      }
      await Future<void>.delayed(reply.delay);
      request.response
        ..statusCode = reply.status
        ..write(reply.body);
      await request.response.close();
    });
  }

  static Future<_Server> start() async =>
      _Server._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final List<String> requests = [];
  _Reply? Function(Uri uri) answer = (_) => null;

  String get url => 'http://127.0.0.1:${_server.port}';

  /// The manifest names [copy] at [url]; the file answers with [fileBody], the
  /// copy's own code by default. Anything else is a 404.
  void serve(
    FakeCopy copy, {
    String? url,
    String? fileBody,
    Duration fileDelay = Duration.zero,
  }) {
    final manifest = jsonEncode({
      'copies': [
        {
          'protocol': copy.protocol,
          'version': copy.version,
          'sha256': copy.sha256,
          'url': url ?? copy.fileName,
        },
      ],
    });
    answer = (uri) => switch ('$uri') {
      final path when path.endsWith('/js/sdk/mobile.json') => (
        status: 200,
        body: manifest,
        delay: Duration.zero,
      ),
      final path when path.endsWith(copy.fileName) => (
        status: 200,
        body: fileBody ?? copy.code,
        delay: fileDelay,
      ),
      _ => (status: 404, body: '', delay: Duration.zero),
    };
  }

  void serveStatus(int status) =>
      answer = (_) => (status: status, body: '', delay: Duration.zero);

  void serveOffline() => answer = (_) => null;

  Future<void> close() => _server.close(force: true);
}
