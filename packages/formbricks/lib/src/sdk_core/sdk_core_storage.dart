import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../common/logger.dart';

/// The one string SDK Core saves (spec section 4), under the key the SDK has
/// always used, so no migration is needed. The shell reads it once per start,
/// as `start.saved`, and after that only writes what SDK Core sends.
class SdkCoreStorage {
  /// The `SharedPreferences` key.
  static const String key = 'formbricks-flutter';

  // Writes run one after another, so they land in the order SDK Core sent
  // them, and a read waits for the writes before it.
  Future<void> _writes = Future<void>.value();

  // What the last read found or the last write asked for, so the shell can
  // look at it without waiting.
  ({String? value})? _latest;

  /// The saved string as of the last read or write, at once; null before the
  /// first read of this run.
  ({String? value})? get latest => _latest;

  /// The saved string, once every earlier write has landed.
  Future<String?> read() async {
    await _writes;
    final value = (await SharedPreferences.getInstance()).getString(key);
    // A write asked for meanwhile is newer than what this read found.
    _latest ??= (value: value);
    return value;
  }

  /// Saves [value]. A failed write is logged.
  Future<void> save(String value) {
    _latest = (value: value);
    return _write((prefs) => prefs.setString(key, value));
  }

  /// Removes the saved string. A failed write is logged.
  Future<void> remove() {
    _latest = (value: null);
    return _write((prefs) => prefs.remove(key));
  }

  Future<void> _write(Future<bool> Function(SharedPreferences) write) =>
      _writes = _writes.then((_) async {
        try {
          if (!await write(await SharedPreferences.getInstance())) {
            Logger.error('Could not write the SDK state to storage');
          }
        } catch (e) {
          Logger.error('Could not write the SDK state to storage: $e');
        }
      });
}
