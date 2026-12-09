import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/formbricks.dart';
import 'package:formbricks/src/common/logger.dart';
import 'package:formbricks/src/survey/embedded_data.dart';
import 'package:formbricks/src/widgets/formbricks_widget.dart'
    show sdkCoreShell;
import 'package:shared_preferences/shared_preferences.dart';

import '../sdk_core/fakes.dart';

/// Captures the lines `Logger` writes while [body] runs. `Logger` routes through
/// `debugPrint`, which `flutter_test` lets us swap for the duration of a test.
List<String> _captureLogs(void Function() body) {
  final lines = <String>[];
  final original = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) lines.add(message);
  };
  try {
    body();
  } finally {
    debugPrint = original;
  }
  return lines;
}

/// The Embedded Data API (ENG-1844 / ENG-2472). SDK Core owns the bag and its
/// rules; the shell checks only what JSON can't carry and sends the rest on.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(Logger.resetInstance);

  group('value types', () {
    test('every scalar passes, with DateTime as ISO 8601 and null kept', () {
      expect(
        embeddedDataForSdkCore({
          'plan': 'pro',
          'seats': 25,
          'score': 9.5,
          'isTrial': false,
          'signedUpAt': DateTime.utc(2026, 8, 20, 10),
          'gone': null,
        }),
        {
          'plan': 'pro',
          'seats': 25,
          'score': 9.5,
          'isTrial': false,
          // ISO 8601 is what the renderer's ingest contract accepts for a `date`.
          'signedUpAt': '2026-08-20T10:00:00.000Z',
          // `null` is how SDK Core removes a key.
          'gone': null,
        },
      );
    });

    test('a local DateTime is normalized to UTC, not left ambiguous', () {
      final local = DateTime.utc(2026, 8, 20, 10).toLocal();

      expect(embeddedDataForSdkCore({'signedUpAt': local}), {
        'signedUpAt': '2026-08-20T10:00:00.000Z',
      });
    });

    test('a non-finite number is skipped and logged, never thrown', () {
      // jsonEncode throws on NaN/Infinity; one bad value must cost its key,
      // not the call.
      late Map<String, Object?> accepted;
      final lines = _captureLogs(
        () => accepted = embeddedDataForSdkCore({
          'plan': 'pro',
          'broken': double.nan,
          'alsoBroken': double.infinity,
        }),
      );

      expect(accepted, {'plan': 'pro'});
      expect(() => jsonEncode(accepted), returnsNormally);
      expect(lines, [
        contains('"broken" is not a finite number — the key was skipped'),
        contains('"alsoBroken" is not a finite number — the key was skipped'),
      ]);
    });

    test('an unsupported value type is skipped and logged, never thrown', () {
      late Map<String, Object?> accepted;
      final lines = _captureLogs(
        () => accepted = embeddedDataForSdkCore({
          'plan': 'pro',
          'items': ['a', 'b'],
          'nested': {'a': 1},
        }),
      );

      expect(accepted, {'plan': 'pro'});
      expect(lines, hasLength(2));
      expect(lines.first, contains('"items" is a List<String>, which cannot'));
    });
  });

  group('the API', () {
    late TestShell t;
    late FakeEngine engine;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      t = TestShell();
      sdkCoreShell = t.shell..appUrl = 'https://app.formbricks.test';
      t.shell.mount(Object());
      await pumpEventQueue();
      engine = t.engine
        ..boot()
        ..ready();
      await pumpEventQueue();
    });

    Future<List<Object?>> sent() async {
      await pumpEventQueue();
      return [
        for (final c in engine.sentOfType('command')) [c['name'], c['args']],
      ];
    }

    test('setEmbeddedData sends what passed the checks', () async {
      Formbricks.setEmbeddedData({'plan': 'pro', 'bad': double.nan});

      expect(await sent(), [
        [
          'setEmbeddedData',
          {
            'data': {'plan': 'pro'},
          },
        ],
      ]);
    });

    test('setEmbeddedData with nothing that passed sends nothing', () async {
      Formbricks.setEmbeddedData({'bad': double.nan});
      Formbricks.setEmbeddedData({});

      expect(await sent(), isEmpty);
    });

    test('clearEmbeddedData() with no argument clears everything', () async {
      Formbricks.clearEmbeddedData();

      expect(await sent(), [
        ['clearEmbeddedData', <String, Object?>{}],
      ]);
    });

    test('clearEmbeddedData(key) clears one key', () async {
      Formbricks.clearEmbeddedData('screen');

      expect(await sent(), [
        [
          'clearEmbeddedData',
          {'key': 'screen'},
        ],
      ]);
    });

    test('clearEmbeddedData(null) is a no-op, NOT a full clear', () async {
      // One keystroke from the no-argument form and the opposite behaviour. A
      // host reading the key from its own state must not wipe the whole bag
      // when that state is empty — the sentinel default is what keeps the two
      // apart, the same distinction the JS SDK draws by argument count.
      final lines = _captureLogs(() => Formbricks.clearEmbeddedData(null));

      expect(await sent(), isEmpty);
      expect(lines.single, contains('nothing was cleared'));
    });

    test('clearEmbeddedData with a non-string key is a no-op', () async {
      Formbricks.clearEmbeddedData(42);

      expect(await sent(), isEmpty);
    });

    test('an outside const Object() cannot forge the sentinel', () async {
      // Dart canonicalizes const instances, so a `const Object()` sentinel would
      // be identical to every `const Object()` in the program and this call
      // would wipe the bag. The sentinel is a const instance of a private class
      // instead, which host code cannot name.
      Formbricks.clearEmbeddedData(const Object());
      Formbricks.clearEmbeddedData(Object());

      expect(await sent(), isEmpty);
    });
  });
}
