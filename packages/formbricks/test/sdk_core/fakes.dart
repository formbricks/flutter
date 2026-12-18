import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:formbricks/src/sdk_core/sdk_core_engine.dart';
import 'package:formbricks/src/sdk_core/sdk_core_loader.dart';
import 'package:formbricks/src/sdk_core/sdk_core_shell.dart';
import 'package:formbricks/src/sdk_core/sdk_core_source.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// An engine that runs no JavaScript: the test plays SDK Core.
class FakeEngine implements SdkCoreEngine {
  SdkCoreEngineListener? listener;
  String? code;
  bool closed = false;

  /// Every message the shell sent to SDK Core, decoded.
  final List<Map<String, Object?>> sent = [];

  @override
  void start(String code, SdkCoreEngineListener listener) {
    this.code = code;
    this.listener = listener;
  }

  @override
  void send(String json) =>
      sent.add((jsonDecode(json) as Map).cast<String, Object?>());

  @override
  void close() => closed = true;

  @override
  Widget get view => const SizedBox(key: Key('sdk-core-engine'));

  /// The page loaded and SDK Core is listening.
  void boot() {
    listener!.onCodeWillRun();
    listener!.onStarted();
  }

  /// SDK Core sends [message].
  void fromCore(Map<String, Object?> message) =>
      listener!.onMessage(jsonEncode(message));

  void ready({Object protocol = 1}) =>
      fromCore({'type': 'ready', 'protocol': protocol, 'coreVersion': '9.9.9'});

  List<Map<String, Object?>> sentOfType(String type) =>
      sent.where((m) => m['type'] == type).toList();

  /// Answers every `command` sent so far with `ok`.
  void answerAll() {
    for (final command in sentOfType('command')) {
      fromCore({'type': 'command.result', 'id': command['id'], 'ok': true});
    }
  }
}

/// A Loader that always picks [source].
class FixedLoader implements SdkCoreLoading {
  const FixedLoader(this.source);

  final SdkCoreSource source;

  @override
  Future<SdkCoreSource?> pickCopy(String? appUrl) async => source;

  @override
  Future<SdkCoreSource?> bundledCopy() async => source;

  @override
  void willStart(SdkCoreSource source) {}

  @override
  void didStart(SdkCoreSource source) {}

  @override
  void didFail(SdkCoreSource source) {}

  @override
  void didStop(SdkCoreSource source) {}
}

/// A shell on fake engines; [engines] lists them in the order they started.
class TestShell {
  TestShell({
    http.Client? client,
    List<(String, Map<String, Object?>)> Function()? onReady,
    List<Locale> locales = const [],
  }) : this.from(
         SdkCoreShell(
           loader: const FixedLoader(
             SdkCoreSource(
               code: '/* core */',
               version: '9.9.9',
               sha256: '',
               kind: SdkCoreSourceKind.test,
             ),
           ),
           makeEngine: () => FakeEngine(),
           httpClient:
               client ?? MockClient((_) async => http.Response('nothing', 404)),
           onReady: onReady,
           preferredLocales: () => locales,
         ),
       );

  /// Watches a shell built by the test, which must make [FakeEngine]s.
  TestShell.from(this.shell) {
    shell.engine.addListener(() {
      final engine = shell.engine.value;
      if (engine is FakeEngine && !engines.contains(engine)) {
        engines.add(engine);
      }
    });
  }

  final SdkCoreShell shell;
  final List<FakeEngine> engines = [];

  FakeEngine get engine => engines.last;
}
