import 'package:flutter/widgets.dart';

/// What an engine reports back. Every callback arrives on Dart's event loop.
class SdkCoreEngineListener {
  /// Creates a listener.
  const SdkCoreEngineListener({
    required this.onCodeWillRun,
    required this.onStarted,
    required this.onMessage,
    required this.onThrow,
    required this.onFailure,
  });

  /// The page is up and SDK Core's code runs next. Failures before this are
  /// the engine's, never the copy's.
  final VoidCallback onCodeWillRun;

  /// SDK Core is loaded and listening: messages sent from now on reach it.
  final VoidCallback onStarted;

  /// A message SDK Core sent with `host.send`.
  final void Function(String json) onMessage;

  /// `receive` or a timer callback threw. SDK Core itself keeps running.
  final void Function(String message) onThrow;

  /// The copy could not start, or the engine broke.
  final void Function(String reason) onFailure;
}

/// One copy of SDK Core running in a JavaScript engine, used once: [start],
/// any number of [send], then [close].
abstract interface class SdkCoreEngine {
  /// Loads [code] and creates SDK Core.
  void start(String code, SdkCoreEngineListener listener);

  /// Hands one JSON message to SDK Core's `receive`, in order.
  void send(String json);

  /// Stops the engine. Nothing reaches the listener afterwards.
  void close();

  /// What the hosting `Formbricks` widget mounts. A WebView only runs its
  /// timers on time while it is in the widget tree (ENG-7685).
  Widget get view;
}
