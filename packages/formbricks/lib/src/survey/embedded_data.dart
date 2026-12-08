/// The in-memory Embedded Data bag.
///
/// Context a host app attaches to future responses without tying it to a
/// trigger — `Formbricks.setEmbeddedData({'screen': 'checkout'})` once, instead
/// of repeating the same values on every possible `track(...)` call.
///
/// Mirrors the JS SDK's store key for key, so web and mobile behave identically.
library;

import '../common/logger.dart';

/// The shell's copy of the Embedded Data bag SDK Core holds. SDK Core keeps
/// the bag in memory and loses it when the `Formbricks` widget unmounts, so
/// this copy is replayed to each new SDK Core. The rules below are SDK Core's
/// too.
///
/// Lifetime rules, all deliberate:
///
/// * **In-memory, process scoped, never persisted.** Not `SharedPreferences`:
///   persisting this bag would blur the Embedded Data ↔ contact-attribute
///   boundary and create a stale-data / PII-at-rest surface. A cold app start
///   begins empty; the host re-pushes.
/// * **Snapshot at display, then frozen.** SDK Core copies the bag into the
///   survey's props when the survey is shown, so a later `setEmbeddedData`
///   affects the next response, never the one on screen.
/// * **No filtering here.** The SDK is a dumb pipe: the survey renderer applies
///   the ingest contract — allow-list, coercion, `locked`, size caps — and logs
///   what it refuses, and the server re-runs all of it on ingest. Filtering here
///   would ship a second copy of those rules for the four mobile SDKs to drift
///   from.
/// * **Independent of `setup`.** A host legitimately pushes context before the
///   SDK finishes initializing, and silently dropping that write is the failure
///   this API exists to avoid.
/// * **No network.** Every method is a synchronous memory write, so calling it
///   on every screen change is free. Values ride the existing response payload.
class EmbeddedDataStore {
  EmbeddedDataStore._();

  /// The process-wide bag.
  static final EmbeddedDataStore instance = EmbeddedDataStore._();

  final Map<String, Object> _data = <String, Object>{};

  /// Merges [values] into the bag — never replaces it — so refreshing a
  /// volatile field (`screen`) cannot wipe the stable ones (`plan`) set at
  /// launch. Per key: last write wins, and an explicit `null` removes the key.
  ///
  /// A key the caller simply leaves out is untouched; that is how a host skips a
  /// field it has no value for this screen. `null` is the deliberate "remove
  /// this" spelling, matching the JS SDK's `{ key: null }`.
  ///
  /// Values must be a `String`, `num`, `bool` or `DateTime` — the four scalars
  /// the ingest contract can store. Anything else is logged and skipped rather
  /// than thrown: a host mistake must never cost a response. A non-finite `num`
  /// is refused for the same reason, and a sharper one — `jsonEncode` throws on
  /// `NaN`/`Infinity`, and one bad value must cost the field, not the call.
  ///
  /// Returns the accepted changes as SDK Core takes them: JSON values, with
  /// `null` for a removed key.
  Map<String, Object?> set(Map<String, Object?> values) {
    final setKeys = <String>[];
    final removedKeys = <String>[];
    final accepted = <String, Object?>{};

    for (final entry in values.entries) {
      final value = entry.value;
      if (value == null) {
        _data.remove(entry.key);
        removedKeys.add(entry.key);
        accepted[entry.key] = null;
        continue;
      }
      if (value is num && !value.isFinite) {
        Logger.error(
          'setEmbeddedData: "${entry.key}" is not a finite number — '
          'the key was skipped',
        );
        continue;
      }
      if (value is! String &&
          value is! num &&
          value is! bool &&
          value is! DateTime) {
        Logger.error(
          'setEmbeddedData: "${entry.key}" is a ${value.runtimeType}, which '
          'cannot be stored — the key was skipped',
        );
        continue;
      }
      _data[entry.key] = value;
      setKeys.add(entry.key);
      accepted[entry.key] = _json(value);
    }

    _traceSet(setKeys, removedKeys);
    return accepted;
  }

  /// A success trace, because the bag is otherwise invisible: it lives in memory
  /// (nothing in `SharedPreferences` to inspect) and the API has no getter, so
  /// without this line a host wiring up `setEmbeddedData` gets no confirmation
  /// until a survey happens to display. Debug level, so it is silent unless
  /// `setup` was given [LogLevel.debug].
  ///
  /// Keys only, never values: the documented use of this bag includes hashed
  /// identity fields, and `Logger` is explicitly a no-PII channel.
  void _traceSet(List<String> setKeys, List<String> removedKeys) {
    final removed = removedKeys.isEmpty
        ? ''
        : ', removed [${removedKeys.join(', ')}]';
    Logger.debug(
      'setEmbeddedData: set [${setKeys.join(', ')}]$removed — the bag now '
      'holds [${_data.keys.join(', ')}]. Keys land on a response only if the '
      'survey declares them as ingested Embedded Data fields.',
    );
  }

  /// Removes one [key]. A key that is not set is a no-op.
  void remove(String key) {
    _data.remove(key);
    Logger.debug(
      'clearEmbeddedData: removed "$key" — the bag now holds '
      '[${_data.keys.join(', ')}]',
    );
  }

  /// Removes the keys [earlier] (a [snapshot]) holds that still have the same
  /// value: a user switch found out late clears what the bag held when it was
  /// asked for, not what was set since.
  void removeUnchanged(Map<String, Object> earlier) {
    for (final MapEntry(:key, :value) in earlier.entries) {
      final current = _data[key];
      if (current != null && _json(current) == value) _data.remove(key);
    }
  }

  /// Removes everything — logout, or a hard context switch.
  void clear() {
    final clearedCount = _data.length;
    _data.clear();
    Logger.debug(
      'clearEmbeddedData: cleared the whole bag ($clearedCount keys)',
    );
  }

  /// A detached, JSON-safe copy of the whole bag.
  Map<String, Object> snapshot() => <String, Object>{
    for (final entry in _data.entries) entry.key: _json(entry.value),
  };

  /// `DateTime` as ISO 8601, which the renderer's ingest contract accepts for
  /// a `date` field. Everything else `jsonEncode` already handles.
  static Object _json(Object value) =>
      value is DateTime ? value.toUtc().toIso8601String() : value;
}
