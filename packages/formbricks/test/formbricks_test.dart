import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/formbricks.dart';
import 'package:formbricks/src/common/appearance.dart';
import 'package:formbricks/src/sdk_core/sdk_core_storage.dart';
import 'package:formbricks/src/sdk_version.dart';
import 'package:formbricks/src/survey/embedded_data.dart';
import 'package:formbricks/src/widgets/formbricks_widget.dart'
    show replayMemoryState, sdkCoreShell;
import 'package:shared_preferences/shared_preferences.dart';

import 'sdk_core/fakes.dart';

/// The public API against a running fake SDK Core: what each method sends,
/// and how SDK Core's answers come back.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TestShell t;
  late FakeEngine engine;

  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    EmbeddedDataStore.instance.clear();
    t = TestShell(onReady: replayMemoryState);
    sdkCoreShell = t.shell..appUrl = 'https://app.formbricks.test';
    t.shell.mount(Object());
    await settle();
    engine = t.engine
      ..boot()
      ..ready();
    await settle();
  });

  /// Calls [method], answers its command with [error] (or `ok`), and returns
  /// what the method completed with.
  Future<Object?> run(
    Future<Result<void, FormbricksError>> Function() method, {
    Map<String, Object?>? error,
  }) async {
    final before = engine.sentOfType('command').length;
    Object? outcome;
    final done = method().then<void>(
      (result) => outcome = result,
      onError: (Object e) => outcome = e,
    );
    await settle();
    final command = engine.sentOfType('command')[before];
    engine.fromCore({
      'type': 'command.result',
      'id': command['id'],
      if (error == null) 'ok': true else 'error': error,
    });
    await done;
    return outcome;
  }

  Map<String, Object?> lastCommand() => engine.sentOfType('command').last;

  group('setup', () {
    test('refuses invalid input before SDK Core sees it', () async {
      for (final (appUrl, workspaceId) in [
        ('https://app.x', ''),
        ('', 'wsp'),
        ('ftp://app.x', 'wsp'),
      ]) {
        final result = await Formbricks.setup(
          appUrl: appUrl,
          workspaceId: workspaceId,
        );
        expect((result as Err).error, isA<MissingFieldError>());
      }
      expect(engine.sentOfType('command'), isEmpty);
    });

    test('sends the app URL without a trailing slash', () async {
      final result = await run(
        () => Formbricks.setup(appUrl: 'https://app.x//', workspaceId: 'wsp'),
      );
      expect(result, isA<Ok<void, FormbricksError>>());
      expect(lastCommand()['args'], {
        'appUrl': 'https://app.x',
        'workspaceId': 'wsp',
      });
      expect(t.shell.appUrl, 'https://app.x');
    });

    test('a second setup keeps the first app URL, as SDK Core does', () async {
      await run(
        () => Formbricks.setup(appUrl: 'https://a.x', workspaceId: 'w'),
      );
      await run(
        () => Formbricks.setup(appUrl: 'https://b.x', workspaceId: 'w'),
      );
      expect(t.shell.appUrl, 'https://a.x');

      engine.fromCore({
        'type': 'survey.show',
        'id': 's1',
        'props': {'appUrl': 'https://a.x', 'survey': <String, Object?>{}},
      });
      expect(t.shell.survey.value?.id, 's1');
    });

    test(
      'a failed setup throws FormbricksSetupError with the reason',
      () async {
        Future<Object?> setupFailing(String code) => run(
          () => Formbricks.setup(appUrl: 'https://app.x', workspaceId: 'wsp'),
          error: {'code': code, 'message': 'Could not set up formbricks'},
        );
        expect(
          await setupFailing('network_error'),
          isA<FormbricksSetupError>().having(
            (e) => e.code,
            'code',
            FormbricksErrorCode.networkError,
          ),
        );
        expect(
          await setupFailing('forbidden'),
          isA<FormbricksSetupError>().having(
            (e) => e.code,
            'code',
            FormbricksErrorCode.forbidden,
          ),
        );
      },
    );
  });

  // 1.3.x's README suggested `await Formbricks.setup(...)` before `runApp`.
  group('setup with no Formbricks widget mounted', () {
    late TestShell bare;

    setUp(() {
      bare = TestShell(onReady: replayMemoryState);
      sdkCoreShell = bare.shell..appUrl = 'https://app.formbricks.test';
    });

    Future<Map<String, Object?>> mountAndStart() async {
      bare.shell.mount(Object());
      await settle();
      bare.engine
        ..boot()
        ..ready();
      await settle();
      return bare.engine.sentOfType('command').first;
    }

    test('returns Ok at once, and SDK Core sets up once one mounts', () async {
      final result = await Formbricks.setup(
        appUrl: 'https://app.x',
        workspaceId: 'wsp',
      );
      expect(result, isA<Ok<void, FormbricksError>>());

      final command = await mountAndStart();
      expect(command['name'], 'setup');
      expect(command['args'], {
        'appUrl': 'https://app.x',
        'workspaceId': 'wsp',
      });
    });

    test("logs SDK Core's failure, which it can't return", () async {
      await Formbricks.setup(appUrl: 'https://app.x', workspaceId: 'wsp');
      final command = await mountAndStart();

      final lines = <String>[];
      final previous = debugPrint;
      debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
      try {
        bare.engine.fromCore({
          'type': 'command.result',
          'id': command['id'],
          'error': {'code': 'network_error', 'message': 'offline'},
        });
        await settle();
      } finally {
        debugPrint = previous;
      }
      expect(lines, contains(contains('Initialization failed: network_error')));
    });
  });

  group("SDK Core's errors map onto the existing ones", () {
    test(
      'not_setup throws NotSetupError, as calls before setup always did',
      () async {
        expect(
          await run(
            () => Formbricks.track('a'),
            error: {'code': 'not_setup', 'message': 'not set up'},
          ),
          isA<NotSetupError>(),
        );
      },
    );

    test('an unknown code is InvalidCodeError', () async {
      final result = await run(
        () => Formbricks.track('nope'),
        error: {'code': 'invalid_input', 'message': 'unknown code nope'},
      );
      expect(lastCommand()['args'], {'code': 'nope'});
      expect(
        (result! as Err).error,
        isA<InvalidCodeError>().having(
          (e) => e.message,
          'message',
          'unknown code nope',
        ),
      );
    });

    test(
      'network_error and forbidden are NetworkError, anything else InternalError',
      () async {
        final network = await run(
          Formbricks.logout,
          error: {'code': 'network_error', 'message': 'down'},
        );
        expect((network! as Err).error, isA<NetworkError>());
        final forbidden = await run(
          () => Formbricks.setLanguage('de'),
          error: {'code': 'forbidden', 'message': 'no'},
        );
        expect(
          (forbidden! as Err).error,
          isA<NetworkError>().having((e) => e.status, 'status', 403),
        );
        final unsupported = await run(
          () => Formbricks.setUserId('u'),
          error: {'code': 'unsupported', 'message': 'no such command'},
        );
        expect((unsupported! as Err).error, isA<InternalError>());
      },
    );
  });

  group('attributes', () {
    test('dates go as ISO strings, numbers and strings as they are', () async {
      await run(
        () => Formbricks.setAttributes({
          'plan': 'pro',
          'seats': 25,
          'since': DateTime.utc(2026, 1, 2, 3, 4, 5),
        }),
      );
      expect(lastCommand()['name'], 'setAttributes');
      expect(lastCommand()['args'], {
        'attributes': {
          'plan': 'pro',
          'seats': 25,
          'since': '2026-01-02T03:04:05.000Z',
        },
      });
    });

    test('an unsupported value is refused without a command', () async {
      final result = await Formbricks.setAttribute('flag', true);
      expect((result as Err).error, isA<UnsupportedAttributeValueError>());
      expect(engine.sentOfType('command'), isEmpty);
    });

    test('NaN and infinity are refused without a command', () async {
      for (final value in [double.nan, double.infinity]) {
        final result = await Formbricks.setAttribute('score', value);
        expect((result as Err).error, isA<UnsupportedAttributeValueError>());
      }
      expect(engine.sentOfType('command'), isEmpty);
    });
  });

  test(
    'setUserId keeps its place ahead of a call made right after it',
    () async {
      unawaited(Formbricks.setUserId('b'));
      unawaited(Formbricks.track('checkout'));
      await settle();
      expect(
        [for (final c in engine.sentOfType('command')) c['name']],
        ['setUserId', 'track'],
      );
    },
  );

  group('Embedded Data', () {
    test(
      'goes to a running SDK Core, and every new one gets the bag first',
      () async {
        Formbricks.setEmbeddedData({
          'plan': 'pro',
          'gone': null,
          'bad': double.nan,
        });
        Formbricks.clearEmbeddedData('plan');
        Formbricks.setEmbeddedData({'seats': 3});
        await settle();
        expect(
          [for (final c in engine.sentOfType('command')) c['args']],
          [
            {
              'data': {'plan': 'pro', 'gone': null},
            },
            {'key': 'plan'},
            {
              'data': {'seats': 3},
            },
          ],
        );
        final (name, args) = replayMemoryState().single;
        expect(name, 'setEmbeddedData');
        expect(args, {
          'data': {'seats': 3},
        });
      },
    );

    test(
      'a different user clears the copy at once, so data set right after survives',
      () async {
        engine.fromCore({
          'type': 'storage.save',
          'value': '{"user":{"data":{"userId":"first"}}}',
        });
        Formbricks.setEmbeddedData({'old': 1});
        unawaited(Formbricks.setUserId('second'));
        Formbricks.setEmbeddedData({'new': 2});
        await settle();
        expect(replayMemoryState().single.$2, {
          'data': {'new': 2},
        });
      },
    );

    test(
      'logout and a different user clear the copy; a first identification keeps it',
      () async {
        Formbricks.setEmbeddedData({'plan': 'pro'});
        await run(() => Formbricks.setUserId('first'));
        expect(replayMemoryState(), isNotEmpty);

        // SDK Core saved the identified user.
        engine.fromCore({
          'type': 'storage.save',
          'value': '{"user":{"data":{"userId":"first"}}}',
        });
        await run(() => Formbricks.setUserId('first'));
        expect(replayMemoryState(), isNotEmpty);
        await run(() => Formbricks.setUserId('second'));
        expect(replayMemoryState(), isEmpty);

        Formbricks.setEmbeddedData({'plan': 'pro'});
        await run(Formbricks.logout);
        expect(replayMemoryState(), isEmpty);
      },
    );
  });

  test(
    'Embedded Data set after a user switch that waits for SDK Core stays, and goes after it',
    () async {
      SharedPreferences.setMockInitialValues({
        SdkCoreStorage.key: '{"user":{"data":{"userId":"first"}}}',
      });
      final fresh = TestShell(onReady: replayMemoryState);
      sdkCoreShell = fresh.shell..appUrl = 'https://app.formbricks.test';
      fresh.shell.mount(Object());
      await settle();

      unawaited(Formbricks.setUserId('second'));
      Formbricks.setEmbeddedData({'new': 2});
      await settle();
      expect(replayMemoryState().single.$2, {
        'data': {'new': 2},
      });

      fresh.engine.boot();
      await settle();
      fresh.engine.ready();
      await settle();
      final commands = fresh.engine.sentOfType('command');
      expect(
        [for (final c in commands) c['name']],
        ['setEmbeddedData', 'setUserId', 'setEmbeddedData'],
      );
      expect(commands.last['args'], {
        'data': {'new': 2},
      });
    },
  );

  test(
    'setAppearance reaches SDK Core, and every new one gets it on ready',
    () async {
      addTearDown(AppearanceState.instance.reset);
      Formbricks.setAppearance(FormbricksAppearance.system);
      await settle();
      expect(lastCommand()['name'], 'setAppearance');
      expect(lastCommand()['args'], {'appearance': 'system'});
      final (name, args) = replayMemoryState().first;
      expect(name, 'setAppearance');
      expect(args, {'appearance': 'system'});
    },
  );

  test(
    'debugStoredConfig reads and debugClearStoredConfig removes the saved string',
    () async {
      expect(await Formbricks.debugStoredConfig(), isNull);
      engine.fromCore({'type': 'storage.save', 'value': '{"saved":true}'});
      expect(await Formbricks.debugStoredConfig(), '{"saved":true}');
      await Formbricks.debugClearStoredConfig();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(SdkCoreStorage.key), isNull);
    },
  );

  test('the SDK version SDK Core sees matches the pubspec', () {
    final pubspec = File('pubspec.yaml').readAsLinesSync();
    expect(pubspec, contains('version: $sdkVersion'));
  });
}
