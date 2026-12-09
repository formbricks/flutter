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

  /// The saved string, once every earlier write has landed.
  Future<String?> read() async {
    await _writes;
    return (await SharedPreferences.getInstance()).getString(key);
  }

  /// Saves [value]. A failed write is logged.
  Future<void> save(String value) =>
      _write((prefs) => prefs.setString(key, value));

  /// Removes the saved string. A failed write is logged.
  Future<void> remove() => _write((prefs) => prefs.remove(key));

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
