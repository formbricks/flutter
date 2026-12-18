import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Locale;

import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/common/logger.dart';
import 'package:formbricks/src/sdk_core/sdk_core_shell.dart';
import 'package:formbricks/src/sdk_core/sdk_core_source.dart';
import 'package:formbricks/src/sdk_core/sdk_core_storage.dart';
import 'package:formbricks/src/sdk_version.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes.dart';

const _appUrl = 'https://app.formbricks.test';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Object host;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    Logger.resetInstance();
    host = Object();
  });

  /// Mounts [t] without booting its engine.
  void mount(TestShell t, FakeAsync async) {
    t.shell
      ..appUrl = _appUrl
      ..mount(host);
    async.flushMicrotasks();
  }

  /// Mounts [t], if not yet, and lets its engine boot, without `ready`.
  FakeEngine boot(TestShell t, FakeAsync async) {
    if (t.shell.host == null) mount(t, async);
    t.engine.boot();
    async.flushMicrotasks();
    return t.engine;
  }

  /// Collects [future]'s answer once it completes.
  List<SdkCoreAnswer> collect(Future<SdkCoreAnswer> future) {
    final answers = <SdkCoreAnswer>[];
    future.then(answers.add);
    return answers;
  }

  group('starting', () {
    test(
      'sends start with the saved string, then commands only after ready',
      () {
        fakeAsync((async) {
          SharedPreferences.setMockInitialValues({SdkCoreStorage.key: 'saved'});
          Logger.configure(level: LogLevel.debug);
          final t = TestShell();
          final answer = collect(t.shell.call('setup', {'appUrl': _appUrl}));
          final engine = boot(t, async);

          expect(engine.code, '/* core */');
          expect(engine.sent, [
            {
              'type': 'start',
              'protocol': 1,
              'features': ['memory'],
              'platform': 'flutter',
              'sdkVersion': sdkVersion,
              'saved': 'saved',
              'logLevel': 'debug',
              'debug': true,
            },
          ]);

          engine.ready();
          final command = engine.sentOfType('command').single;
          expect(command['name'], 'setup');
          expect(command['args'], {'appUrl': _appUrl});
          expect(t.shell.state, SdkCoreState.ready);

          engine.answerAll();
          async.flushMicrotasks();
          expect(answer.single.code, isNull);
        });
      },
    );

    test('the error level starts SDK Core quiet and out of debug mode', () {
      fakeAsync((async) {
        final start = boot(TestShell(), async).sent.single;
        expect(start['logLevel'], 'error');
        expect(start['debug'], false);
        expect(start['saved'], isNull);
      });
    });

    // 1.3.x ran without UI, so an app may await a call where no widget is
    // mounted.
    test(
      'with no widget mounted, a call completes at once and goes out on the next mount',
      () {
        fakeAsync((async) {
          final t = TestShell();
          final early = collect(t.shell.call('track', {'code': 'a'}));
          async.flushMicrotasks();
          expect(early.single.code, isNull);

          async.elapse(const Duration(minutes: 1));
          final engine = boot(t, async)..ready();
          expect(engine.sentOfType('command').single['args'], {'code': 'a'});
        });
      },
    );

    test('SDK Core\'s later answer to such a call is only logged', () {
      fakeAsync((async) {
        final t = TestShell();
        t.shell.call('setup', {'appUrl': _appUrl});
        final engine = boot(t, async)..ready();
        final lines = _captureLogs(() {
          engine.fromCore({
            'type': 'command.result',
            'id': engine.sentOfType('command').single['id'],
            'error': {'code': 'network_error', 'message': 'offline'},
          });
        });
        expect(
          lines,
          contains(contains('Initialization failed: network_error: offline')),
        );
      });
    });

    test('a logout with no widget mounted clears the saved string at once', () {
      fakeAsync((async) {
        final t = TestShell();
        t.shell.storage.save('user-1');
        final logout = collect(t.shell.call('logout'));
        async.flushMicrotasks();
        expect(logout.single.code, isNull);

        String? saved = 'not read';
        t.shell.storage.read().then((value) => saved = value);
        async.flushMicrotasks();
        expect(saved, isNull);
      });
    });

    test(
      'a waiting setup goes out first, since SDK Core refuses anything sent before it',
      () {
        fakeAsync((async) {
          final t = TestShell();
          t.shell
            ..call('track', {'code': 'a'})
            ..call('setup', {'appUrl': _appUrl});
          final engine = boot(t, async)..ready();
          expect(
            [for (final c in engine.sentOfType('command')) c['name']],
            ['setup', 'track'],
          );
        });
      },
    );

    test(
      'the last widget unmounting completes the waiting calls and keeps them for the next mount',
      () {
        fakeAsync((async) {
          final t = TestShell();
          boot(t, async);
          final waiting = collect(t.shell.call('track', {'code': 'a'}));
          t.shell.unmount(host);
          async.flushMicrotasks();
          expect(waiting.single.code, isNull);

          final engine = boot(t, async)..ready();
          expect(engine.sentOfType('command').single['args'], {'code': 'a'});
        });
      },
    );

    test('keeps the newest 100 waiting calls and drops the oldest', () {
      fakeAsync((async) {
        final t = TestShell();
        mount(t, async);
        final answers = [
          for (var i = 1; i <= 101; i++)
            collect(t.shell.call('track', {'code': '$i'})),
        ];
        async.flushMicrotasks();
        expect(answers.first.single.code, SdkCoreAnswer.dropped);

        final engine = boot(t, async)..ready();
        final codes = [
          for (final c in engine.sentOfType('command'))
            (c['args']! as Map)['code'],
        ];
        expect(codes.first, '2');
        expect(codes.last, '101');
        expect(codes, hasLength(100));
      });
    });

    // SDK Core refuses every other call until a setup has run.
    test('never drops a waiting setup: the oldest call after it goes', () {
      fakeAsync((async) {
        final t = TestShell();
        mount(t, async);
        final setup = collect(t.shell.call('setup', {'appUrl': _appUrl}));
        final first = collect(t.shell.call('track', {'code': '1'}));
        for (var i = 2; i <= 100; i++) {
          t.shell.call('track', {'code': '$i'});
        }
        async.flushMicrotasks();
        expect(first.single.code, SdkCoreAnswer.dropped);
        expect(setup, isEmpty);

        final engine = boot(t, async)..ready();
        final names = [for (final c in engine.sentOfType('command')) c['name']];
        expect(names, hasLength(100));
        expect(names.first, 'setup');
      });
    });

    test('replays what SDK Core keeps in memory before the waiting calls', () {
      fakeAsync((async) {
        final t = TestShell(
          onReady: () => [
            ('setAppearance', {'appearance': 'dark'}),
          ],
        );
        t.shell.call('track', {'code': 'a'});
        final engine = boot(t, async)..ready();
        expect(
          [for (final c in engine.sentOfType('command')) c['name']],
          ['setAppearance', 'track'],
        );
      });
    });

    test(
      'logs one info line naming the version, the copy and the protocol',
      () {
        fakeAsync((async) {
          Logger.configure(level: LogLevel.debug);
          final lines = <String>[];
          final engine = boot(TestShell(), async);
          lines.addAll(
            _captureLogs(
              () => engine.ready(),
            ).where((l) => l.contains('[INFO]')),
          );
          expect(lines.single, endsWith('SDK Core 9.9.9 (test), protocol 1'));
        });
      },
    );
  });

  group('preferred languages', () {
    Map<String, Object?> startWith(List<Locale> locales) {
      late Map<String, Object?> start;
      fakeAsync((async) {
        start = boot(TestShell(locales: locales), async).sent.single;
      });
      return start;
    }

    test('go in start as BCP-47 tags, most preferred first', () {
      final start = startWith(const [
        Locale('fr', 'CH'),
        Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
        Locale('de'),
      ]);
      expect(start['preferredLanguages'], ['fr-CH', 'zh-Hant', 'de']);
    });

    test('drop repeats, keeping the first, and undefined languages', () {
      final start = startWith(const [
        Locale('und'),
        Locale('de', 'CH'),
        Locale('en'),
        Locale('de', 'CH'),
      ]);
      expect(start['preferredLanguages'], ['de-CH', 'en']);
    });

    test('drop repeats that differ only in case, keeping the first', () {
      final start = startWith(const [
        Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
        Locale.fromSubtags(languageCode: 'zh', scriptCode: 'HANT'),
        Locale('pt', 'br'),
        Locale('pt', 'BR'),
      ]);
      expect(start['preferredLanguages'], ['zh-Hant', 'pt-br']);
    });

    test('are left out of start when there are none', () {
      expect(startWith(const []), isNot(contains('preferredLanguages')));
      expect(
        startWith(const [Locale('und')]),
        isNot(contains('preferredLanguages')),
      );
    });

    test('are read again on each start', () {
      fakeAsync((async) {
        var locales = const [Locale('fr')];
        final t = TestShell.from(
          SdkCoreShell(
            loader: const FixedLoader(
              SdkCoreSource(
                code: '/* core */',
                version: '9.9.9',
                sha256: '',
                kind: SdkCoreSourceKind.test,
              ),
            ),
            makeEngine: FakeEngine.new,
            httpClient: MockClient((_) async => http.Response('', 404)),
            preferredLocales: () => locales,
          ),
        );
        final first = boot(t, async);
        expect(first.sentOfType('start').single['preferredLanguages'], ['fr']);
        t.shell.unmount(host);
        async.flushMicrotasks();
        locales = const [Locale('it')];
        final second = boot(t, async);
        expect(second.sentOfType('start').single['preferredLanguages'], ['it']);
      });
    });
  });

  group('reading the saved string', () {
    TestShell shellWith(SdkCoreStorage storage, _RecordingLoader loader) =>
        TestShell.from(
          SdkCoreShell(
            loader: loader,
            makeEngine: FakeEngine.new,
            httpClient: MockClient((_) async => http.Response('', 404)),
            storage: storage,
          ),
        );

    test('a failed read breaks the shell and leaves the copy good', () {
      fakeAsync((async) {
        final loader = _RecordingLoader();
        final t = shellWith(
          _Storage(() async => throw StateError('no')),
          loader,
        );
        mount(t, async);
        final answer = collect(t.shell.call('track', {'code': 'a'}));
        boot(t, async);
        expect(t.shell.state, SdkCoreState.broken);
        expect(answer.single.code, 'not_setup');
        async.elapse(const Duration(seconds: 20));
        expect(loader.failed, isEmpty);
      });
    });

    test('the 10 s for ready start once start is sent', () {
      fakeAsync((async) {
        final saved = Completer<String?>();
        final loader = _RecordingLoader();
        final t = shellWith(_Storage(() => saved.future), loader);
        final engine = boot(t, async);
        async.elapse(const Duration(seconds: 9));
        saved.complete('saved');
        async.flushMicrotasks();
        expect(engine.sentOfType('start').single['saved'], 'saved');
        async.elapse(const Duration(seconds: 9));
        expect(loader.failed, isEmpty);
        async.elapse(const Duration(seconds: 1));
        expect(loader.failed, hasLength(1));
      });
    });

    test(
      'a read with no answer within 10 s breaks the shell, not the copy',
      () {
        fakeAsync((async) {
          final loader = _RecordingLoader();
          final t = shellWith(
            _Storage(() => Completer<String?>().future),
            loader,
          );
          mount(t, async);
          final answer = collect(t.shell.call('track', {'code': 'a'}));
          boot(t, async);
          async.elapse(const Duration(seconds: 10));
          expect(t.shell.state, SdkCoreState.broken);
          expect(answer.single.code, 'not_setup');
          expect(loader.failed, isEmpty);
        });
      },
    );
  });

  group('a copy that cannot start', () {
    void expectBroken(
      TestShell t,
      List<SdkCoreAnswer> answer,
      FakeAsync async,
    ) {
      async.flushMicrotasks();
      expect(t.shell.state, SdkCoreState.broken);
      expect(answer.single.code, 'not_setup');
      expect(t.engine.closed, isTrue);
    }

    test(
      'no ready within 10 s after the code ran: stop, and every call ends as not_setup',
      () {
        fakeAsync((async) {
          final t = TestShell();
          mount(t, async);
          final answer = collect(t.shell.call('track', {'code': 'a'}));
          final engine = boot(t, async);
          async.elapse(const Duration(seconds: 9));
          expect(answer, isEmpty);
          async.elapse(const Duration(seconds: 1));
          expect(engine.sent.last, {'type': 'stop'});
          expectBroken(t, answer, async);

          final later = collect(t.shell.call('track', {'code': 'b'}));
          async.flushMicrotasks();
          expect(later.single.code, 'not_setup');
        });
      },
    );

    test('the 10 s for ready start only once the code is about to run', () {
      fakeAsync((async) {
        final t = TestShell();
        t.shell.mount(host);
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 8));
        t.engine.boot();
        async.elapse(const Duration(seconds: 8));
        expect(t.shell.state, SdkCoreState.loading);
      });
    });

    test('an engine that never comes up in 30 s is broken without a stop', () {
      fakeAsync((async) {
        final t = TestShell();
        t.shell.mount(host);
        async.flushMicrotasks();
        final answer = collect(t.shell.call('track', {'code': 'a'}));
        async.elapse(const Duration(seconds: 29));
        expect(t.shell.state, SdkCoreState.loading);
        async.elapse(const Duration(seconds: 1));
        expect(t.engine.sent, isEmpty);
        expectBroken(t, answer, async);
      });
    });

    test('a slow page load (a cold WebView) still starts SDK Core', () {
      fakeAsync((async) {
        final t = TestShell();
        t.shell.mount(host);
        async.flushMicrotasks();
        final answer = collect(t.shell.call('track', {'code': 'a'}));
        async.elapse(const Duration(seconds: 20));
        t.engine.boot();
        async.flushMicrotasks();
        t.engine.ready();
        async.flushMicrotasks();
        expect(t.shell.state, SdkCoreState.ready);
        expect(t.engine.sentOfType('command').single['args'], {'code': 'a'});
        expect(answer, isEmpty);
      });
    });

    test('another protocol is refused', () {
      fakeAsync((async) {
        final t = TestShell();
        mount(t, async);
        final answer = collect(t.shell.call('track', {'code': 'a'}));
        boot(t, async).ready(protocol: 2);
        expect(t.engine.sentOfType('command'), isEmpty);
        expect(t.engine.sent.last, {'type': 'stop'});
        expectBroken(t, answer, async);
      });
    });

    test(
      'a throw during start breaks it; a throw after ready is only logged',
      () {
        fakeAsync((async) {
          final t = TestShell();
          mount(t, async);
          final answer = collect(t.shell.call('track', {'code': 'a'}));
          boot(t, async).listener!.onThrow('boom');
          expectBroken(t, answer, async);

          final other = TestShell();
          final engine = boot(other, async)..ready();
          engine.listener!.onThrow('later');
          expect(other.shell.state, SdkCoreState.ready);
        });
      },
    );

    test(
      'an engine failure breaks it, and the next setup starts a new copy',
      () {
        fakeAsync((async) {
          final t = TestShell();
          boot(t, async).listener!.onFailure('renderer gone');
          expect(t.shell.state, SdkCoreState.broken);

          final setup = collect(t.shell.call('setup', {'appUrl': _appUrl}));
          async.flushMicrotasks();
          expect(t.engines, hasLength(2));
          t.engine
            ..boot()
            ..ready();
          async.flushMicrotasks();
          t.engine.answerAll();
          async.flushMicrotasks();
          expect(setup.single.code, isNull);
        });
      },
    );
  });

  group('the app URL', () {
    // Mounts without [boot], which sets the app URL by hand.
    FakeEngine start(TestShell t, FakeAsync async) {
      t.shell.mount(host);
      async.flushMicrotasks();
      t.engine
        ..boot()
        ..ready();
      async.flushMicrotasks();
      return t.engine;
    }

    void expectAnswered(FakeEngine engine, String url, FakeAsync async) {
      engine.fromCore({
        'type': 'http.request',
        'id': 'h1',
        'method': 'GET',
        'url': '$url/x',
      });
      async.flushMicrotasks();
      expect(engine.sentOfType('http.response').single['status'], 200);
    }

    final client = MockClient((_) async => http.Response('', 200));

    test('comes from the first setup, which a full queue never drops', () {
      fakeAsync((async) {
        final t = TestShell(client: client);
        t.shell.call('setup', {'appUrl': 'https://a.test'});
        for (var i = 0; i < 100; i++) {
          t.shell.call('track', {'code': '$i'});
        }
        expectAnswered(start(t, async), 'https://a.test', async);
      });
    });

    test('stays for the app run: a remount refuses another origin', () {
      fakeAsync((async) {
        final t = TestShell(client: client);
        t.shell.call('setup', {'appUrl': 'https://a.test'});
        final first = start(t, async);
        first.answerAll();
        async.flushMicrotasks();
        t.shell.unmount(host);
        async.flushMicrotasks();

        final answer = collect(
          t.shell.call('setup', {'appUrl': 'https://b.test'}),
        );
        final second = start(t, async);
        async.flushMicrotasks();

        expect(answer.single.code, 'invalid_input');
        final setup = second.sentOfType('command').single;
        expect(setup['name'], 'setup');
        expect(setup['args'], {'appUrl': 'https://a.test'});
        expectAnswered(second, 'https://a.test', async);
      });
    });
  });

  group('commands', () {
    test(
      'an error answer carries its code and message; unknown ids are ignored',
      () {
        fakeAsync((async) {
          final t = TestShell();
          final engine = boot(t, async)..ready();
          final answer = collect(t.shell.call('track', {'code': 'x'}));
          engine
            ..fromCore({
              'type': 'command.result',
              'id': 'never-sent',
              'ok': true,
            })
            ..fromCore({'type': 'conformance.unknown'})
            ..fromCore({
              'type': 'command.result',
              'id': engine.sentOfType('command').single['id'],
              'error': {'code': 'invalid_input', 'message': 'no such code'},
            });
          async.flushMicrotasks();
          expect(answer.single.code, 'invalid_input');
          expect(answer.single.message, 'no such code');
        });
      },
    );
  });

  group('storage', () {
    test(
      'saves and removes in the order sent, and the next start gets the last',
      () {
        fakeAsync((async) {
          final t = TestShell();
          boot(t, async)
            ..ready()
            ..fromCore({'type': 'storage.save', 'value': 'one'})
            ..fromCore({'type': 'storage.remove'})
            ..fromCore({'type': 'storage.save', 'value': 'three'});
          t.shell.unmount(host);
          async.flushMicrotasks();
          expect(boot(t, async).sent.single['saved'], 'three');

          t.engine
            ..ready()
            ..fromCore({'type': 'storage.remove'});
          async.flushMicrotasks();
          String? read = 'not read';
          t.shell.storage.read().then((value) => read = value);
          async.flushMicrotasks();
          expect(read, isNull);
        });
      },
    );
  });

  group('mounting', () {
    test(
      'unmounting stops SDK Core; mounting again starts a new one from the saved string',
      () {
        fakeAsync((async) {
          final t = TestShell();
          final first = boot(t, async)..ready();
          first.fromCore({'type': 'storage.save', 'value': 'state'});
          final inFlight = collect(t.shell.call('track', {'code': 'a'}));

          t.shell.unmount(host);
          async.flushMicrotasks();
          expect(first.sent.last, {'type': 'stop'});
          expect(first.closed, isTrue);
          expect(t.shell.engine.value, isNull);
          expect(inFlight.single.code, 'not_setup');

          final waiting = collect(t.shell.call('setup', {'appUrl': _appUrl}));
          final second = boot(t, async);
          expect(second, isNot(same(first)));
          expect(second.sent.single['saved'], 'state');
          second.ready();
          expect(second.sentOfType('command').single['name'], 'setup');
          second.answerAll();
          async.flushMicrotasks();
          expect(waiting.single.code, isNull);
        });
      },
    );

    test('a second mounted widget takes over when the hosting one goes', () {
      fakeAsync((async) {
        final t = TestShell();
        final other = Object();
        boot(t, async).ready();
        t.shell.mount(other);
        async.flushMicrotasks();
        expect(t.engines, hasLength(1));

        t.shell.unmount(host);
        async.flushMicrotasks();
        expect(t.shell.host, same(other));
        expect(t.engines, hasLength(2));
      });
    });

    test('a widget that takes over sets SDK Core up with the last setup', () {
      fakeAsync((async) {
        final t = TestShell();
        final first = boot(t, async)..ready();
        t.shell.call('setup', {'appUrl': _appUrl, 'workspaceId': 'w'});
        first.answerAll();

        t.shell
          ..mount(Object())
          ..unmount(host);
        async.flushMicrotasks();
        t.engine.boot();
        async.flushMicrotasks();
        t.engine.ready();

        final setup = t.engine.sentOfType('command').single;
        expect(setup['name'], 'setup');
        expect(setup['args'], {'appUrl': _appUrl, 'workspaceId': 'w'});
      });
    });

    test(
      "a remounted widget's new copy gets the last memory.save in start",
      () {
        fakeAsync((async) {
          final t = TestShell();
          final first = boot(t, async)..ready();
          expect(first.sentOfType('start').single, isNot(contains('memory')));
          first
            ..fromCore({'type': 'memory.save', 'value': 'bag-1'})
            ..fromCore({'type': 'memory.save', 'value': 'bag-2'});

          t.shell.unmount(host);
          async.flushMicrotasks();
          final second = boot(t, async);
          expect(second.sentOfType('start').single['memory'], 'bag-2');
          // Memory only: the saved string is untouched.
          String? read = 'not read';
          t.shell.storage.read().then((value) => read = value);
          async.flushMicrotasks();
          expect(read, isNull);
        });
      },
    );

    test('messages from an engine that has gone are dropped', () {
      fakeAsync((async) {
        final t = TestShell();
        final first = boot(t, async)..ready();
        t.shell.unmount(host);
        async.flushMicrotasks();
        first.fromCore({'type': 'storage.save', 'value': 'late'});
        async.flushMicrotasks();
        String? read = 'not read';
        t.shell.storage.read().then((value) => read = value);
        async.flushMicrotasks();
        expect(read, isNull);
      });
    });
  });

  group('an engine that dies after ready', () {
    test(
      'starts again once, set up as before, and resends an unanswered logout',
      () {
        fakeAsync((async) {
          final t = TestShell();
          final first = boot(t, async)..ready();
          t.shell.call('setup', {'appUrl': _appUrl});
          first.answerAll();
          final logout = collect(t.shell.call('logout'));

          first.listener!.onFailure('its content process ended');
          async.flushMicrotasks();
          expect(logout.single.code, 'not_setup');
          expect(t.engines, hasLength(2));
          t.engine.boot();
          async.flushMicrotasks();
          t.engine.ready();
          expect(
            [for (final c in t.engine.sentOfType('command')) c['name']],
            ['setup', 'logout'],
          );

          t.engine.listener!.onFailure('its content process ended again');
          async.flushMicrotasks();
          expect(t.shell.state, SdkCoreState.broken);
        });
      },
    );
  });

  test(
    'Embedded Data writes the dead engine never answered go to the next one, in order',
    () {
      fakeAsync((async) {
        final t = TestShell();
        final first = boot(t, async)..ready();
        t.shell.call('setup', {'appUrl': _appUrl});
        first.answerAll();
        t.shell.call('setEmbeddedData', {
          'data': {'plan': 'pro'},
        });
        t.shell.call('clearEmbeddedData', {'key': 'seats'});

        first.listener!.onFailure('its content process ended');
        async.flushMicrotasks();
        t.engine.boot();
        async.flushMicrotasks();
        t.engine.ready();

        expect(
          [
            for (final c in t.engine.sentOfType('command'))
              [c['name'], c['args']],
          ],
          [
            [
              'setup',
              {'appUrl': _appUrl},
            ],
            [
              'setEmbeddedData',
              {
                'data': {'plan': 'pro'},
              },
            ],
            [
              'clearEmbeddedData',
              {'key': 'seats'},
            ],
          ],
        );
      });
    },
  );

  group('logout', () {
    test('with no SDK Core to run it, removes the saved state', () {
      fakeAsync((async) {
        final t = TestShell();
        String? read() {
          String? value = 'not read';
          t.shell.storage.read().then((v) => value = v);
          async.flushMicrotasks();
          return value;
        }

        t.shell.storage.save('user-1');
        t.shell
          ..appUrl = _appUrl
          ..mount(host);
        async.flushMicrotasks();
        final waiting = collect(t.shell.call('logout'));
        t.engine.listener!.onFailure('the WebView failed');
        async.flushMicrotasks();
        expect(t.shell.state, SdkCoreState.broken);
        expect(waiting.single.code, 'not_setup');
        expect(read(), isNull);

        t.shell.storage.save('user-1');
        final whileBroken = collect(t.shell.call('logout'));
        async.flushMicrotasks();
        expect(whileBroken.single.code, isNull);
        expect(read(), isNull);
      });
    });
  });

  group('logout with no SDK Core to run it drops the held memory', () {
    Map<String, Object?> start(FakeEngine engine) =>
        engine.sentOfType('start').single;

    test('when no widget is mounted', () {
      fakeAsync((async) {
        final t = TestShell();
        boot(t, async)
          ..ready()
          ..fromCore({'type': 'memory.save', 'value': 'bag'});
        t.shell.unmount(host);
        async.flushMicrotasks();
        expect(start(boot(t, async))['memory'], 'bag');

        t.shell.unmount(host);
        async.flushMicrotasks();
        t.shell.call('logout');
        async.flushMicrotasks();
        expect(start(boot(t, async)), isNot(contains('memory')));
      });
    });

    test('when SDK Core is broken', () {
      fakeAsync((async) {
        final t = TestShell();
        final first = boot(t, async)
          ..ready()
          ..fromCore({'type': 'memory.save', 'value': 'bag'});
        // The first death restarts it with the memory; the second breaks it.
        first.listener!.onFailure('its content process ended');
        async.flushMicrotasks();
        t.engine.boot();
        async.flushMicrotasks();
        expect(start(t.engine)['memory'], 'bag');
        t.engine.listener!.onFailure('its content process ended again');
        async.flushMicrotasks();
        expect(t.shell.state, SdkCoreState.broken);

        t.shell
          ..call('logout')
          ..call('setup', {'appUrl': _appUrl});
        async.flushMicrotasks();
        t.engine.boot();
        async.flushMicrotasks();
        expect(start(t.engine), isNot(contains('memory')));
      });
    });
  });

  group('http', () {
    Map<String, Object?> request(String url) => {
      'type': 'http.request',
      'id': 'h1',
      'method': 'POST',
      'url': url,
      'headers': {'x-conformance': 'yes'},
      'body': 'body ü 😀',
      'timeoutMs': 10000,
    };

    test(
      "answers the app URL's origin with status, lower-case headers and the raw body",
      () {
        fakeAsync((async) {
          late http.Request seen;
          final t = TestShell(
            client: MockClient((r) async {
              seen = r;
              return http.Response.bytes(
                utf8.encode(r.body),
                201,
                headers: {'X-Conformance': r.headers['x-conformance']!},
              );
            }),
          );
          final engine = boot(t, async)..ready();
          engine.fromCore(request('$_appUrl/conformance/echo'));
          async.flushMicrotasks();

          expect(seen.method, 'POST');
          expect(engine.sentOfType('http.response').single, {
            'type': 'http.response',
            'id': 'h1',
            'status': 201,
            'headers': {'x-conformance': 'yes'},
            'body': 'body ü 😀',
          });
        });
      },
    );

    test(
      'refuses any other origin with a network error, without a request',
      () {
        fakeAsync((async) {
          var requests = 0;
          final t = TestShell(
            client: MockClient((_) async {
              requests++;
              return http.Response('', 200);
            }),
          );
          final engine = boot(t, async)..ready();
          engine
            ..fromCore(request('https://other.test/x'))
            ..fromCore(request('http://app.formbricks.test/x'));
          async.flushMicrotasks();
          expect(requests, 0);
          expect(engine.sentOfType('http.response'), [
            {'type': 'http.response', 'id': 'h1', 'error': 'network'},
            {'type': 'http.response', 'id': 'h1', 'error': 'network'},
          ]);
        });
      },
    );

    test('follows a redirect on the same origin only', () {
      fakeAsync((async) {
        final paths = <String>[];
        final t = TestShell(
          client: MockClient((r) async {
            paths.add('${r.url}');
            return switch (r.url.path) {
              '/a' => http.Response('', 302, headers: {'location': '/b'}),
              '/b' => http.Response(
                '',
                302,
                headers: {'location': 'https://other.test/c'},
              ),
              _ => http.Response('', 500),
            };
          }),
        );
        final engine = boot(t, async)..ready();
        engine.fromCore(request('$_appUrl/a'));
        async.flushMicrotasks();
        expect(paths, ['$_appUrl/a', '$_appUrl/b']);
        expect(engine.sentOfType('http.response').single['status'], 302);
      });
    });

    test('a failed request is a network error, and says why', () {
      fakeAsync((async) {
        Logger.configure(level: LogLevel.debug);
        final t = TestShell(
          client: MockClient((_) async => throw http.ClientException('down')),
        );
        final engine = boot(t, async)..ready();
        final lines = _captureLogs(() {
          engine.fromCore(request('$_appUrl/x'));
          async.flushMicrotasks();
        });
        expect(engine.sentOfType('http.response').single['error'], 'network');
        expect(lines.single, endsWith('failed: ClientException: down'));
      });
    });
  });

  group('surveys', () {
    Map<String, Object?> show(String id, {String appUrl = _appUrl}) => {
      'type': 'survey.show',
      'id': id,
      'props': {'appUrl': appUrl, 'survey': <String, Object?>{}},
    };

    List<Map<String, Object?>> ends(FakeEngine engine) => engine.sent
        .where(
          (m) => m['type'] == 'survey.closed' || m['type'] == 'survey.failed',
        )
        .toList();

    test(
      'shows one survey; a second show is busy; SDK Core closes it once',
      () {
        fakeAsync((async) {
          final t = TestShell();
          final engine = boot(t, async)..ready();
          engine
            ..fromCore(show('s1'))
            ..fromCore(show('s2'));
          expect(t.shell.survey.value!.id, 's1');
          expect(ends(engine), [
            {'type': 'survey.failed', 'id': 's2', 'reason': 'busy'},
          ]);

          final open = t.shell.survey.value!;
          engine.fromCore({'type': 'survey.close', 'id': 's1'});
          t.shell.reportSurvey(open, 'survey.closed');
          expect(t.shell.survey.value, isNull);
          expect(ends(engine).last, {'type': 'survey.closed', 'id': 's1'});
          expect(ends(engine), hasLength(2));

          engine.fromCore(show('s3'));
          expect(t.shell.survey.value!.id, 's3');
        });
      },
    );

    test("forwards the page's events, and a failure ends the show", () {
      fakeAsync((async) {
        final t = TestShell();
        final engine = boot(t, async)..ready();
        engine.fromCore(show('s1'));
        final open = t.shell.survey.value!;
        t.shell
          ..reportSurvey(open, 'survey.displayCreated')
          ..reportSurvey(open, 'survey.responseCreated', responseId: 'r1')
          ..reportSurvey(open, 'survey.failed', reason: 'load error')
          ..reportSurvey(open, 'survey.responseCreated', responseId: 'r2')
          ..reportSurvey(open, 'survey.finished', responseId: 'r1');
        expect(engine.sent.where((m) => '${m['type']}'.startsWith('survey.')), [
          {'type': 'survey.displayCreated', 'id': 's1'},
          {'type': 'survey.responseCreated', 'id': 's1', 'responseId': 'r1'},
          {'type': 'survey.failed', 'id': 's1', 'reason': 'load error'},
          {'type': 'survey.responseCreated', 'id': 's1', 'responseId': 'r2'},
          {'type': 'survey.finished', 'id': 's1', 'responseId': 'r1'},
        ]);
      });
    });

    // The save can return after the respondent closed the survey; SDK Core
    // must still count the show as answered.
    test('a late displayCreated or responseCreated after a close is sent', () {
      fakeAsync((async) {
        final t = TestShell();
        final engine = boot(t, async)..ready();
        engine.fromCore(show('s1'));
        final open = t.shell.survey.value!;
        t.shell
          ..reportSurvey(open, 'survey.closed')
          ..reportSurvey(open, 'survey.displayCreated')
          ..reportSurvey(open, 'survey.responseCreated', responseId: 'r1')
          ..reportSurvey(open, 'survey.closed');
        expect(t.shell.survey.value, isNull);
        expect(engine.sent.where((m) => '${m['type']}'.startsWith('survey.')), [
          {'type': 'survey.closed', 'id': 's1'},
          {'type': 'survey.displayCreated', 'id': 's1'},
          {'type': 'survey.responseCreated', 'id': 's1', 'responseId': 'r1'},
        ]);
      });
    });

    test('events for a show from before SDK Core restarted are dropped', () {
      fakeAsync((async) {
        final t = TestShell();
        boot(t, async).ready();
        t.engine.fromCore(show('s1'));
        final open = t.shell.survey.value!;
        t.shell.mount(Object());
        t.shell.unmount(host);
        async.flushMicrotasks();
        final next = t.engine..boot();
        async.flushMicrotasks();
        next.ready();
        expect(t.engines, hasLength(2));

        t.shell
          ..reportSurvey(open, 'survey.displayCreated')
          ..reportSurvey(open, 'survey.responseCreated', responseId: 'r1')
          ..reportSurvey(open, 'survey.finished', responseId: 'r1');
        expect(
          next.sent.where((m) => '${m['type']}'.startsWith('survey.')),
          isEmpty,
        );
      });
    });

    test(
      'a survey whose appUrl is on another origin fails instead of showing',
      () {
        fakeAsync((async) {
          final t = TestShell();
          final engine = boot(t, async)..ready();
          engine.fromCore(show('s1', appUrl: 'https://evil.test'));
          expect(t.shell.survey.value, isNull);
          expect(ends(engine).single['type'], 'survey.failed');
        });
      },
    );

    test('an unmount takes the survey down; its late events are dropped', () {
      fakeAsync((async) {
        final t = TestShell();
        final engine = boot(t, async)..ready();
        engine.fromCore(show('s1'));
        final open = t.shell.survey.value!;
        t.shell.unmount(host);
        async.flushMicrotasks();
        expect(t.shell.survey.value, isNull);
        final sentBefore = engine.sent.length;
        t.shell.reportSurvey(open, 'survey.closed');
        expect(engine.sent, hasLength(sentBefore));
      });
    });
  });

  test('maps SDK Core log levels onto the Logger', () {
    fakeAsync((async) {
      Logger.configure(level: LogLevel.debug);
      final engine = boot(TestShell(), async)..ready();
      final lines = _captureLogs(() {
        for (final level in ['error', 'warn', 'info', 'debug']) {
          engine.fromCore({'type': 'log', 'level': level, 'message': level});
        }
      });
      expect(lines.map((l) => l.split(' - ')[1].split(' ').last), [
        '[ERROR]',
        '[WARN]',
        '[INFO]',
        '[DEBUG]',
      ]);
    });
  });
}

/// The Logger lines [run] printed.
List<String> _captureLogs(void Function() run) {
  final lines = <String>[];
  final previous = debugPrint;
  debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
  try {
    run();
  } finally {
    debugPrint = previous;
  }
  return lines;
}

class _Storage extends SdkCoreStorage {
  _Storage(this._read);

  final Future<String?> Function() _read;

  @override
  Future<String?> read() => _read();
}

/// Picks a downloaded copy and records the ones that failed.
class _RecordingLoader extends FixedLoader {
  _RecordingLoader()
    : super(
        const SdkCoreSource(
          code: '/* core */',
          version: '9.9.9',
          sha256: 'abc',
          kind: SdkCoreSourceKind.downloaded,
        ),
      );

  final List<SdkCoreSource> failed = [];

  @override
  void didFail(SdkCoreSource source) => failed.add(source);
}
