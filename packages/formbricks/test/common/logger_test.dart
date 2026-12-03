import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/common/logger.dart';

void main() {
  setUp(Logger.resetInstance);

  test('defaults to error level', () {
    expect(Logger.level, LogLevel.error);
  });

  test('configure sets the level', () {
    Logger.configure(level: LogLevel.debug);
    expect(Logger.level, LogLevel.debug);
  });

  test('configure(null) leaves the level unchanged', () {
    Logger.configure(level: LogLevel.debug);
    Logger.configure();
    expect(Logger.level, LogLevel.debug);
  });

  test('resetInstance restores the default level', () {
    Logger.configure(level: LogLevel.debug);
    Logger.resetInstance();
    expect(Logger.level, LogLevel.error);
  });

  test('debug and error do not throw at any level', () {
    Logger.configure(level: LogLevel.error);
    expect(() => Logger.debug('suppressed'), returnsNormally);
    expect(() => Logger.error('emitted'), returnsNormally);
  });

  test('info and warn show at the debug level only', () {
    final lines = <String>[];
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) => lines.add('$message');
    addTearDown(() => debugPrint = original);

    Logger.info('quiet');
    Logger.warn('quiet');
    Logger.configure(level: LogLevel.debug);
    Logger.info('version');
    Logger.warn('dropped');

    expect(lines, hasLength(2));
    expect(lines[0], endsWith('[INFO] - version'));
    expect(lines[1], endsWith('[WARN] - dropped'));
  });
}
