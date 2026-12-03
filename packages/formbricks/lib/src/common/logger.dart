import 'dart:developer' as developer;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

/// Log verbosity. `error` (default) logs only errors; `debug` logs everything.
/// It also sets SDK Core's `logLevel`, and `debug` turns on its debug mode.
enum LogLevel {
  /// Verbose: logs debug and error messages.
  debug,

  /// Quiet: logs only error messages.
  error,
}

/// Static logging facade over a hidden singleton.
///
/// Emits `🧱 Formbricks - <ts> [LEVEL] - msg` lines and is configured once in
/// `setup()` for deterministic behavior.
/// Routes through `dart:developer`'s `log()` rather than `print()` (the
/// `avoid_print` lint is on) and never logs attribute values or other PII.
class Logger {
  Logger._();

  static final Logger _instance = Logger._();

  LogLevel _level = LogLevel.error;

  /// Sets the log [level]. Called from `setup()`.
  static void configure({LogLevel? level}) {
    if (level != null) _instance._level = level;
  }

  /// The current log level, which also sets SDK Core's `logLevel`.
  static LogLevel get level => _instance._level;

  /// Logs a debug message (suppressed unless level is [LogLevel.debug]).
  static void debug(String message) => _instance._log(message, 'DEBUG', 500);

  /// Logs an info message, such as SDK Core's version after it started
  /// (suppressed unless level is [LogLevel.debug]).
  static void info(String message) => _instance._log(message, 'INFO', 800);

  /// Logs a warning (suppressed unless level is [LogLevel.debug]).
  static void warn(String message) => _instance._log(message, 'WARN', 900);

  /// Logs an error message (always emitted).
  static void error(String message) => _instance._log(message, 'ERROR', 1000);

  void _log(String message, String tag, int severity) {
    if (severity < 1000 && _level != LogLevel.debug) return;
    final timestamp = clock.now().toIso8601String();
    final formatted = '🧱 Formbricks - $timestamp [$tag] - $message';
    developer.log(formatted, name: 'Formbricks', level: severity);
    if (kDebugMode) debugPrint(formatted);
  }

  /// Resets the singleton level to the default. Test-only.
  @visibleForTesting
  static void resetInstance() => _instance._level = LogLevel.error;
}
