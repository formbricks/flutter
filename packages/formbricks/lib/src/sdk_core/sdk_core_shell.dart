import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../common/logger.dart';
import '../sdk_version.dart';
import 'sdk_core_engine.dart';
import 'sdk_core_http.dart';
import 'sdk_core_loader.dart';
import 'sdk_core_source.dart';
import 'sdk_core_storage.dart';

const _appUrlChanged =
    'The app URL changed. Restart the app to use the new server.';

/// How SDK Core answered a command: [code] is null for `ok`.
class SdkCoreAnswer {
  /// The command finished.
  const SdkCoreAnswer.ok() : code = null, message = '';

  /// The command failed with SDK Core's error [code].
  const SdkCoreAnswer.error(String this.code, this.message);

  /// SDK Core's error code, or [dropped]; null for `ok`.
  final String? code;

  /// Why it failed.
  final String message;

  /// Not an SDK Core code: the shell dropped the call because 100 newer ones
  /// were waiting.
  static const String dropped = 'dropped';
}

/// A survey SDK Core asked the shell to show, with its `survey.show` props.
class SdkCoreSurveyShow {
  const SdkCoreSurveyShow._(this.id, this.props, this._generation);

  /// A show no shell sent, for widget tests.
  @visibleForTesting
  const SdkCoreSurveyShow.forTest(this.id, this.props) : _generation = -1;

  /// The show's id, which its `survey.closed` or `survey.failed` repeats.
  final String id;

  /// The renderer's props, passed through.
  final Map<String, Object?> props;

  final int _generation;
}

/// Where the shell is. Commands wait while it is [idle] or [loading].
enum SdkCoreState {
  /// No `Formbricks` widget is mounted, so SDK Core isn't running.
  idle,

  /// SDK Core is starting.
  loading,

  /// SDK Core sent `ready`.
  ready,

  /// The copy couldn't start. Commands end as `not_setup` until the next
  /// `setup` tries again.
  broken,
}

class _Call {
  _Call(this.id, this.name, this.args);

  final String id;
  final String name;
  final Map<String, Object?> args;
  final Completer<SdkCoreAnswer> answer = Completer<SdkCoreAnswer>();

  // Answered when it was made, as no widget was mounted: SDK Core's answer
  // can only be logged.
  bool answeredEarly = false;

  void finish(SdkCoreAnswer result) {
    if (!answeredEarly) {
      if (!answer.isCompleted) answer.complete(result);
      return;
    }
    if (result.code == null) return;
    final failure = '${result.code}: ${result.message}';
    if (name == 'setup') return Logger.error('Initialization failed: $failure');
    Logger.debug('$name failed: $failure');
  }
}

/// [locales] as BCP-47 tags in the same order, without undefined languages
/// or repeats (compared ignoring case; the first one stays as it was). SDK
/// Core opens a survey in the first one it has, when the survey asks for the
/// respondent's language.
List<String> preferredLanguageTags(List<Locale> locales) {
  final seen = <String>{};
  return [
    for (final locale in locales)
      if (locale.toLanguageTag() case final tag
          when tag.isNotEmpty && tag != 'und' && seen.add(tag.toLowerCase()))
        tag,
  ];
}

/// The Flutter shell around SDK Core (spec sections 3, 5 and 7). SDK Core
/// runs in an engine that the mounted `Formbricks` widget hosts, and the shell
/// does only what SDK Core asks: save a string, hold one in memory, make an
/// HTTP call to the app URL's origin, show a survey and write a log line. Every
/// rule about surveys, users, the workspace and Embedded Data lives in SDK
/// Core.
///
/// Lifecycle, the same as the React Native shell's:
/// - Each mount of the hosting widget starts SDK Core afresh from the saved
///   string; unmounting sends `stop` and drops the engine. Commands wait for
///   `ready`, up to 100 (the oldest is dropped with a warning, never a
///   `setup`). With no widget mounted, a call completes at once and waits for
///   the next mount; a waiting `setup` goes out first on `ready`.
/// - A downloaded copy that throws during `start`, sends no `ready` within
///   10 s, speaks another protocol or fails once its code runs gives way to
///   the bundled copy in the same session; the Loader deletes it and marks its
///   hash bad.
/// - The engine gets 30 s to come up (a cold WebView can take several seconds
///   to load its page), and the copy then 10 s to send `ready`.
/// - An engine that fails before the code runs, a saved string that can't be
///   read, or the bundled copy failing breaks the shell: one error is logged,
///   every waiting call ends as `not_setup`, no survey shows, and the next
///   `setup` tries again. The app never crashes.
class SdkCoreShell {
  /// Creates a shell. [onReady] gives the commands every new copy gets first,
  /// before the waiting ones: what SDK Core keeps only in memory.
  SdkCoreShell({
    required this.loader,
    required this.makeEngine,
    required this.httpClient,
    SdkCoreStorage? storage,
    this.onReady,
    this.timeout = const Duration(seconds: 10),
    this.pageLoadTimeout = const Duration(seconds: 30),
    List<Locale> Function()? preferredLocales,
  }) : storage = storage ?? SdkCoreStorage(),
       preferredLocales =
           preferredLocales ?? (() => PlatformDispatcher.instance.locales);

  /// Picks the copy to run, and hears how it went.
  final SdkCoreLoading loader;

  /// Creates a fresh engine for each start.
  final SdkCoreEngine Function() makeEngine;

  /// Makes SDK Core's HTTP calls.
  http.Client httpClient;

  /// The saved string.
  final SdkCoreStorage storage;

  /// Commands to replay after each `ready`, behind the shell's own `setup`
  /// and `logout`; their answers are ignored.
  final List<(String, Map<String, Object?>)> Function()? onReady;

  /// How long SDK Core gets to send `ready` once its code runs.
  final Duration timeout;

  /// How long the engine gets to come up before the code runs.
  final Duration pageLoadTimeout;

  /// The device's languages, most preferred first; read on each `start`.
  final List<Locale> Function() preferredLocales;

  /// The engine the hosting widget mounts, while one runs.
  final ValueNotifier<SdkCoreEngine?> engine = ValueNotifier(null);

  /// The survey the hosting widget shows, while one is open.
  final ValueNotifier<SdkCoreSurveyShow?> survey = ValueNotifier(null);

  /// The app URL of the first `setup` SDK Core got: HTTP calls and the
  /// survey renderer are allowed on its origin only. Until then, the first
  /// `setup` call's, which picks the copy to start.
  String? appUrl;

  // SDK Core refuses a later `setup` on another origin until it restarts, so
  // the shell keeps the first one's app URL. A `setup` that timed out or was
  // dropped never reached SDK Core, so only one sent to it counts.
  bool _appUrlFromSetup = false;
  bool _setupSent = false;

  // The origin of the first `setup` sent to SDK Core. It holds for the app
  // run, across remounts, as in the other SDKs: a fresh copy would take any
  // origin, so the shell refuses another one. Only a broken start clears it.
  String? _runOrigin;

  // The last `setup` SDK Core got. A widget that takes over as host, or an
  // engine started again, gets no `setup` of its own: it went to the engine
  // before. Then the next `ready` sends this one first.
  Map<String, Object?>? _lastSetup;
  bool _setUpAgain = false;

  // Calls SDK Core took but never answered before its engine went, whose
  // effect lives only in its state: a `logout` (or the next start would bring
  // the user back) and Embedded Data writes (SDK Core sends `memory.save`
  // before it answers one). The next engine gets them again, in order.
  List<(String, Map<String, Object?>)> _resend = [];

  // An engine that dies after `ready` starts again once per load.
  bool _mayRestart = true;

  // The last `memory.save` value: what SDK Core keeps only in memory (the
  // Embedded Data bag), handed to the next copy in `start`. Never written to
  // disk, and never read here.
  String? _memory;

  SdkCoreState _state = SdkCoreState.idle;
  final List<Object> _hosts = [];
  SdkCoreSource? _source;

  // Whether the running copy's code got to run: only then does a failure
  // count against the copy.
  bool _codeIsRunning = false;

  // Bumped whenever an engine starts or goes away, so a late message, HTTP
  // answer or survey event of an earlier engine is dropped.
  int _generation = 0;
  Timer? _timer;
  int _nextId = 0;
  final Queue<_Call> _waiting = Queue<_Call>();
  final Map<String, _Call> _inFlight = {};

  /// Where the shell is.
  SdkCoreState get state => _state;

  /// Whether calls wait for SDK Core to be ready.
  bool get hasWaitingCalls => _waiting.isNotEmpty;

  /// The widget that hosts the engine and shows surveys: the first mounted.
  Object? get host => _hosts.firstOrNull;

  /// A `Formbricks` widget mounted. The first one starts SDK Core.
  void mount(Object widget) {
    _hosts.add(widget);
    if (_hosts.length > 1) return;
    // A microtask later, so a `setup` sent in the same frame (the widget's own,
    // right after it mounts) has set [appUrl] before a copy is picked for it.
    scheduleMicrotask(() {
      if (_state == SdkCoreState.idle) unawaited(_load());
    });
  }

  /// A `Formbricks` widget unmounted. When it hosted the engine, SDK Core
  /// stops, and starts again in the next mounted one, if any.
  void unmount(Object widget) {
    final wasHost = identical(widget, host);
    _hosts.remove(widget);
    if (!wasHost) return;
    // Called from dispose: the widgets listening to [engine] and [survey]
    // can't be rebuilt while the tree is locked.
    scheduleMicrotask(() {
      _stop();
      _setUpAgain = host != null;
      if (host != null) return unawaited(_load());
      if (_resend.any((call) => call.$1 == 'logout')) _forgetSavedState();
      _waiting.forEach(_answerWithoutWidget);
    });
  }

  /// Sends a command and completes with SDK Core's answer once it has really
  /// finished. A `setup` while broken starts SDK Core again.
  Future<SdkCoreAnswer> call(
    String name, [
    Map<String, Object?> args = const {},
  ]) {
    final call = _Call('call-${++_nextId}', name, args);
    if (name == 'setup') {
      final refused = _takeSetup(args);
      if (refused != null) return refused;
    }
    switch (_state) {
      case SdkCoreState.broken when name == 'logout':
        _forgetSavedState();
        call.finish(const SdkCoreAnswer.ok());
      case SdkCoreState.broken:
        call.finish(
          const SdkCoreAnswer.error('not_setup', "SDK Core didn't load"),
        );
      case SdkCoreState.ready:
        _send(call);
      case SdkCoreState.idle || SdkCoreState.loading:
        _waiting.add(call);
        if (host == null) _answerWithoutWidget(call);
        if (_waiting.length > 100) _dropOneWaitingCall();
    }
    return call.answer.future;
  }

  /// The refusal for a `setup` with another app URL's origin, else null. The
  /// first `setup` sets [appUrl]; one while broken starts SDK Core again.
  Future<SdkCoreAnswer>? _takeSetup(Map<String, Object?> args) {
    final url = args['appUrl'];
    final origin = url is String ? originOf(url) : null;
    final runOrigin = _runOrigin;
    if (runOrigin != null && origin != null && origin != runOrigin) {
      return _refuseOtherOrigin();
    }
    if (!_appUrlFromSetup && url is String) {
      appUrl = url;
      _appUrlFromSetup = true;
    }
    if (_state == SdkCoreState.broken) unawaited(_load());
    return null;
  }

  void _dropOneWaitingCall() {
    // Never a `setup`: SDK Core refuses every other call until one ran.
    final dropped = _waiting.firstWhere(
      (call) => call.name != 'setup',
      orElse: () => _waiting.first,
    );
    _waiting.remove(dropped);
    Logger.warn(
      'Dropped "${dropped.name}": 100 calls already wait for SDK Core',
    );
    dropped.finish(
      const SdkCoreAnswer.error(
        SdkCoreAnswer.dropped,
        'Too many calls waited for SDK Core',
      ),
    );
  }

  /// What the survey page did for [show]: `survey.displayCreated`,
  /// `survey.responseCreated`, `survey.finished`, `survey.closed` or
  /// `survey.failed`. Exactly one `closed` or `failed` ends a show.
  void reportSurvey(
    SdkCoreSurveyShow show,
    String type, {
    String? responseId,
    String? reason,
  }) {
    if (show._generation != _generation) return;
    switch (type) {
      case 'survey.closed' || 'survey.failed':
        if (identical(survey.value, show)) _endShow(type, reason: reason);
      // displayCreated, responseCreated and finished may come just after the
      // close, once the save returns; SDK Core still counts them.
      default:
        _post({'type': type, 'id': show.id, 'responseId': ?responseId});
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    if (host == null) {
      _state = SdkCoreState.idle;
      return;
    }
    _state = SdkCoreState.loading;
    _mayRestart = true;
    final source = await loader.pickCopy(appUrl);
    if (generation == _generation) _run(source);
  }

  void _run(SdkCoreSource? source) {
    if (source == null) {
      return _breakDown(
        'SDK Core could not start: the bundled copy is missing',
      );
    }
    final generation = ++_generation;
    _source = source;
    _codeIsRunning = false;
    final created = makeEngine();
    engine.value = created;
    final name = 'SDK Core ${source.version} (${source.kind.name})';
    void ifCurrent(void Function() task) {
      if (generation == _generation &&
          (_state == SdkCoreState.loading || _state == SdkCoreState.ready)) {
        task();
      }
    }

    void noReady() {
      _post({'type': 'stop'});
      _copyFailed('$name sent no ready${_within(timeout)}');
    }

    _arm(
      generation,
      pageLoadTimeout,
      () => _breakDown('The engine did not start${_within(pageLoadTimeout)}'),
    );
    created.start(
      source.code,
      SdkCoreEngineListener(
        // The ready timer starts only now, so a slow engine never counts
        // against the copy. The crash-guard note is on disk before the code
        // runs.
        onCodeWillRun: () => ifCurrent(() {
          loader.willStart(source);
          _codeIsRunning = true;
          _arm(generation, timeout, noReady);
        }),
        onStarted: () =>
            ifCurrent(() => unawaited(_sendStart(generation, noReady))),
        onMessage: (json) => ifCurrent(() => _handle(json)),
        onThrow: (message) => ifCurrent(
          () => _state == SdkCoreState.loading
              ? _copyFailed('$name threw during start: $message')
              : Logger.error('SDK Core threw: $message'),
        ),
        // Before the code ran it is the engine's failure, not the copy's.
        onFailure: (reason) => ifCurrent(() {
          final failure = '$name stopped: $reason';
          if (_state == SdkCoreState.ready) return _engineDied(failure, source);
          _codeIsRunning ? _copyFailed(failure) : _breakDown(failure);
        }),
      ),
    );
  }

  String _within(Duration limit) => ' within ${limit.inSeconds} s';

  // The time for `ready` starts again once `start` is sent, so a slow read
  // never counts against the copy. A failed or stuck read is the shell's
  // failure, not the copy's.
  Future<void> _sendStart(int generation, void Function() noReady) async {
    void readFailed(String reason) {
      final source = _source;
      if (source != null) loader.didStop(source);
      _breakDown('Could not read the saved SDK state: $reason');
    }

    _arm(generation, timeout, () => readFailed('no answer${_within(timeout)}'));
    final String? saved;
    try {
      saved = await storage.read();
    } catch (error) {
      if (generation == _generation && _state == SdkCoreState.loading) {
        readFailed('$error');
      }
      return;
    }
    if (generation == _generation && _state == SdkCoreState.loading) {
      _post(_startMessage(saved));
      _arm(generation, timeout, noReady);
    }
  }

  void _arm(int generation, Duration after, void Function() onTimeout) {
    _timer?.cancel();
    _timer = Timer(after, () {
      if (generation == _generation && _state == SdkCoreState.loading) {
        onTimeout();
      }
    });
  }

  /// The running copy failed before `ready`. A downloaded copy gives way to
  /// the bundled one; the bundled copy failing breaks the shell.
  void _copyFailed(String reason) {
    final failed = _source;
    if (failed == null || failed.kind != SdkCoreSourceKind.downloaded) {
      return _breakDown(reason);
    }
    Logger.error('$reason. It is removed; the bundled copy starts instead.');
    _tearDown();
    loader.didFail(failed);
    final generation = _generation;
    unawaited(
      loader.bundledCopy().then((bundled) {
        if (generation == _generation && _state == SdkCoreState.loading) {
          _run(bundled);
        }
      }),
    );
  }

  Map<String, Object?> _startMessage(String? saved) {
    // Pinned by the monorepo fixture `shell-starts/flutter-1.4.0.json`: SDK
    // Core never sends a message a shell didn't list in `features`.
    final debug = Logger.level == LogLevel.debug;
    final languages = preferredLanguageTags(preferredLocales());
    return {
      'type': 'start',
      'protocol': sdkCoreProtocol,
      'features': ['memory'],
      'platform': 'flutter',
      'sdkVersion': sdkVersion,
      'saved': saved,
      'memory': ?_memory,
      if (languages.isNotEmpty) 'preferredLanguages': languages,
      'logLevel': debug ? 'debug' : 'error',
      'debug': debug,
    };
  }

  /// The copy ran fine until its engine went (iOS ends a hidden WebView's
  /// process to get memory back): run it again, once, set up as before.
  void _engineDied(String failure, SdkCoreSource source) {
    if (!_mayRestart) return _breakDown(failure);
    _mayRestart = false;
    Logger.error('$failure. SDK Core starts again.');
    _setUpAgain = true;
    _keepUnanswered();
    _tearDown();
    _failInFlight(failure);
    _state = SdkCoreState.loading;
    _run(source);
  }

  void _breakDown(String reason) {
    Logger.error('$reason. Surveys stay off until the next setup.');
    final logoutLost =
        _resend.any((call) => call.$1 == 'logout') ||
        _hasLogout(_inFlight.values) ||
        _hasLogout(_waiting);
    if (logoutLost) _forgetSavedState();
    _tearDown();
    _state = SdkCoreState.broken;
    _runOrigin = null;
    _appUrlFromSetup = false;
    _setupSent = false;
    _failInFlight(reason);
    _failWaiting(reason);
  }

  /// A `logout` with no SDK Core to run it. 2.3 cleared the user at once; the
  /// saved string is SDK Core's and the shell can't take the user out of it
  /// alone, so all of it goes, and the next setup fetches the workspace again.
  void _forgetSavedState() {
    // What a lost logout would have cleared; writes made after it stay.
    final lastLogout = _resend.lastIndexWhere((call) => call.$1 == 'logout');
    _resend = _resend.sublist(lastLogout + 1);
    _memory = null;
    unawaited(storage.remove());
  }

  static bool _hasLogout(Iterable<_Call> calls) =>
      calls.any((call) => call.name == 'logout');

  static const _resentAfterRestart = {
    'logout',
    'setEmbeddedData',
    'clearEmbeddedData',
  };

  void _keepUnanswered() {
    for (final call in _inFlight.values) {
      if (_resentAfterRestart.contains(call.name)) {
        _resend.add((call.name, call.args));
      }
    }
  }

  void _failInFlight(String reason) {
    for (final call in _inFlight.values) {
      call.finish(SdkCoreAnswer.error('not_setup', reason));
    }
    _inFlight.clear();
  }

  void _failWaiting(String reason) {
    for (final call in _waiting) {
      call.finish(SdkCoreAnswer.error('not_setup', reason));
    }
    _waiting.clear();
  }

  // Refuses a `setup` on another origin. A copy started after a remount still
  // gets this run's last setup, so it is set up all the same.
  Future<SdkCoreAnswer> _refuseOtherOrigin() {
    Logger.error(_appUrlChanged);
    const refused = SdkCoreAnswer.error('invalid_input', _appUrlChanged);
    final setup = _lastSetup;
    if (setup == null) return Future.value(refused);
    return call('setup', setup).then((_) => refused);
  }

  /// Stops SDK Core when its widget unmounts. Waiting calls wait for the next
  /// mount; calls SDK Core took end as `not_setup`, as it can't answer them.
  void _stop() {
    _post({'type': 'stop'});
    final source = _source;
    if (source != null) loader.didStop(source);
    _keepUnanswered();
    _tearDown();
    _state = SdkCoreState.idle;
    _appUrlFromSetup = false;
    _setupSent = false;
    _failInFlight('The Formbricks widget unmounted');
  }

  void _tearDown() {
    _generation++;
    _timer?.cancel();
    engine.value?.close();
    engine.value = null;
    survey.value = null;
    _source = null;
  }

  void _send(_Call call) {
    if (call.name == 'setup') _lastSetup = call.args;
    if (call.name == 'setup' && !_setupSent) {
      _setupSent = true;
      if (call.args['appUrl'] case final String url) {
        appUrl = url;
        _runOrigin ??= originOf(url);
      }
    }
    _inFlight[call.id] = call;
    _post({
      'type': 'command',
      'id': call.id,
      'name': call.name,
      'args': call.args,
    });
  }

  void _post(Map<String, Object?> message) =>
      engine.value?.send(jsonEncode(message));

  void _handle(String json) {
    final Object? message;
    try {
      message = jsonDecode(json);
    } catch (_) {
      return;
    }
    if (message is! Map<String, Object?>) return;
    switch (message['type']) {
      case 'ready':
        _onReady(message);
      case 'storage.save':
        if (message['value'] case final String value) {
          unawaited(storage.save(value));
        }
      case 'storage.remove':
        unawaited(storage.remove());
      case 'memory.save':
        if (message['value'] case final String value) _memory = value;
      case 'http.request':
        final generation = _generation;
        unawaited(
          answerHttpRequest(
            message,
            appUrl: appUrl,
            client: httpClient,
            warn: Logger.warn,
          ).then((response) {
            if (generation == _generation) _post(response);
          }),
        );
      case 'command.result':
        _settle(message);
      case 'survey.show':
        _show(message);
      case 'survey.close':
        final id = message['id'];
        if (id is String && id == survey.value?.id) _endShow('survey.closed');
      case 'log':
        _log(message);
      // `survey.update` needs nothing: the shell resolves the appearance itself
      // (`system` follows the app's theme). `event`: Flutter has no host events.
    }
  }

  void _onReady(Map<String, Object?> message) {
    if (_state != SdkCoreState.loading) return;
    _timer?.cancel();
    final version = message['coreVersion'] is String
        ? message['coreVersion']
        : 'unknown';
    final source = _source;
    final kind = source?.kind.name ?? 'unknown';
    if (message['protocol'] != sdkCoreProtocol) {
      _post({'type': 'stop'});
      return _copyFailed(
        'Refused SDK Core $version ($kind): protocol '
        '${message['protocol']}, this shell speaks $sdkCoreProtocol',
      );
    }
    _state = SdkCoreState.ready;
    Logger.info('SDK Core $version ($kind), protocol $sdkCoreProtocol');
    if (source != null) loader.didStart(source);
    final setUp = _setUpAgain && !_waiting.any((call) => call.name == 'setup');
    _setUpAgain = false;
    final replay = [
      if (_lastSetup case final setup? when setUp) ('setup', setup),
      ..._resend,
      ...?onReady?.call(),
    ];
    _resend = [];
    for (final (name, args) in replay) {
      _send(_Call('call-${++_nextId}', name, args));
    }
    // SDK Core answers `not_setup` to anything sent before its setup, and
    // calls made while no widget was mounted wait ahead of the next mount's.
    final waiting = [..._waiting];
    _waiting.clear();
    waiting.where((call) => call.name == 'setup').forEach(_send);
    waiting.where((call) => call.name != 'setup').forEach(_send);
  }

  /// 1.3.x ran without UI, so an app may await a call where no widget is
  /// mounted. The call completes now and stays queued for the next mount; a
  /// `logout` clears the saved string now too, so the user is logged out even
  /// if the app stops before then.
  void _answerWithoutWidget(_Call call) {
    if (call.answeredEarly) return;
    if (call.name == 'logout') _forgetSavedState();
    call.finish(const SdkCoreAnswer.ok());
    call.answeredEarly = true;
  }

  void _settle(Map<String, Object?> message) {
    final call = _inFlight.remove(message['id']);
    if (call == null) return;
    if (message['ok'] == true) return call.finish(const SdkCoreAnswer.ok());
    final error = message['error'];
    final code = error is Map ? error['code'] : null;
    final text = error is Map ? error['message'] : null;
    call.finish(
      SdkCoreAnswer.error(
        code is String ? code : 'unknown',
        text is String ? text : 'SDK Core sent no message',
      ),
    );
  }

  void _show(Map<String, Object?> message) {
    final id = message['id'];
    if (id is! String) return;
    final props = message['props'];
    final showUrl = props is Map ? props['appUrl'] : null;
    final origin = originOf(showUrl is String ? showUrl : null);
    String? failure;
    if (survey.value != null) {
      failure = 'busy';
    } else if (props is! Map<String, Object?>) {
      failure = 'survey.show carried no props';
    } else if (origin == null || origin != originOf(appUrl)) {
      // The page loads the renderer from this appUrl, so SDK Core must not be
      // able to point it at another server.
      failure = "the survey's appUrl is not on the app URL's origin";
    }
    if (failure != null) {
      _post({'type': 'survey.failed', 'id': id, 'reason': failure});
      return;
    }
    survey.value = SdkCoreSurveyShow._(
      id,
      props as Map<String, Object?>,
      _generation,
    );
  }

  void _endShow(String type, {String? reason}) {
    final id = survey.value!.id;
    survey.value = null;
    _post({'type': type, 'id': id, 'reason': ?reason});
  }

  void _log(Map<String, Object?> message) {
    final text = message['message'];
    if (text is! String) return;
    switch (message['level']) {
      case 'error':
        Logger.error(text);
      case 'warn':
        Logger.warn(text);
      case 'info':
        Logger.info(text);
      default:
        Logger.debug(text);
    }
  }
}
