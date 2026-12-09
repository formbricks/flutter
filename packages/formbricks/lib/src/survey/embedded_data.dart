/// Embedded Data values on their way to SDK Core.
///
/// SDK Core owns the bag and its rules (merge, `null` removes a key, cleared
/// on logout and on a user switch). It hands the bag to the shell with
/// `memory.save`, so a restarted copy gets it back. Only what JSON can't carry
/// is checked here.
library;

import '../common/logger.dart';

/// The [values] SDK Core can take, as JSON values. `null` passes through: it
/// removes the key.
///
/// A value must be a `String`, `num`, `bool` or `DateTime`. Anything else, or
/// a non-finite `num` (`jsonEncode` throws on it), is logged and skipped, so
/// one bad value costs only its key.
Map<String, Object?> embeddedDataForSdkCore(Map<String, Object?> values) {
  final accepted = <String, Object?>{};
  for (final MapEntry(:key, :value) in values.entries) {
    if (value is num && !value.isFinite) {
      Logger.error(
        'setEmbeddedData: "$key" is not a finite number — the key was skipped',
      );
      continue;
    }
    if (value != null &&
        value is! String &&
        value is! num &&
        value is! bool &&
        value is! DateTime) {
      Logger.error(
        'setEmbeddedData: "$key" is a ${value.runtimeType}, which '
        'cannot be stored — the key was skipped',
      );
      continue;
    }
    accepted[key] = value is DateTime ? value.toUtc().toIso8601String() : value;
  }
  return accepted;
}
