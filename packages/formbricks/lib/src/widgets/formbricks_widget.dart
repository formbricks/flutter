/// The public `Formbricks` widget and static SDK facade.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

import '../common/appearance.dart';
import '../common/logger.dart';
import '../common/result.dart';
import '../sdk_core/sdk_core_copy_store.dart';
import '../sdk_core/sdk_core_http.dart';
import '../sdk_core/sdk_core_loader.dart';
import '../sdk_core/sdk_core_shell.dart';
import '../sdk_core/sdk_core_source.dart';
import '../sdk_core/webview_sdk_core_engine.dart';
import '../survey/embedded_data.dart';
import '../types/errors.dart';
import 'default_webview_host.dart';
import 'survey_webview.dart';
import 'webview_navigation.dart';

/// The shell every `Formbricks` method goes through. One per app; tests swap
/// in one that runs a fake engine.
@visibleForTesting
SdkCoreShell sdkCoreShell = SdkCoreShell(
  loader: SdkCoreLoader(
    store: SdkCoreCopyStore(sdkCoreCopyRoot()),
    client: http.Client(),
    loadBundled: loadBundledSdkCore,
  ),
  makeEngine: WebViewSdkCoreEngine.new,
  httpClient: http.Client(),
  onReady: replayMemoryState,
);

/// SDK Core keeps Embedded Data and the appearance in memory only, so a copy
/// started on a remount gets them back first. The shell mirrors them for that
/// alone.
@visibleForTesting
List<(String, Map<String, Object?>)> replayMemoryState() {
  final bag = EmbeddedDataStore.instance.snapshot();
  return [
    if (AppearanceState.instance.current != FormbricksAppearance.light)
      ('setAppearance', _appearanceArgs()),
    if (bag.isNotEmpty) ('setEmbeddedData', {'data': bag}),
  ];
}

// SDK Core gets the requested value, `system` included. The renderer gets the
// shell's own light/dark instead, the one prop the shell changes: only the
// shell can see the app's theme.
Map<String, Object?> _appearanceArgs() => {
  'appearance': AppearanceState.instance.current.name,
};

/// The type of the "no argument" marker for [Formbricks.clearEmbeddedData].
///
/// Library-private on purpose. A default parameter value must be a
/// compile-time constant, and Dart canonicalizes const instances — so a
/// `const Object()` marker is `identical` to *every* `const Object()` in the
/// program, and `clearEmbeddedData(const Object())` from host code would wipe
/// the whole bag instead of being refused. Naming a private type is the one
/// thing a caller outside this library cannot do, so a const instance of
/// `_ClearWholeBag` is both a valid default value and unforgeable.
class _ClearWholeBag {
  const _ClearWholeBag();
}

/// The "no argument" marker for [Formbricks.clearEmbeddedData].
const Object _clearWholeBag = _ClearWholeBag();

/// The Formbricks SDK facade and drop-in host widget.
///
/// Place `Formbricks(appUrl: ..., workspaceId: ...)` in your widget tree: it
/// runs SDK Core, the shared targeting code, in a 0×0 WebView while it is
/// mounted, sets the SDK up on mount (idempotent) and renders any survey SDK
/// Core shows in a modal WebView route. The static methods hand their calls to
/// SDK Core in order; calls made before it is running wait up to 10 s for the
/// widget to mount, then end as not set up. A `setup()` made while no widget is
/// mounted waits too, but returns `Ok` at once.
class Formbricks extends StatefulWidget {
  /// Creates the host widget for [appUrl] / [workspaceId].
  const Formbricks({
    super.key,
    required this.appUrl,
    required this.workspaceId,
    this.logLevel,
    this.appearance,
    @visibleForTesting this.webViewHostBuilder,
    @visibleForTesting this.launch,
    @visibleForTesting this.httpClient,
    @visibleForTesting this.startTicker = true,
  });

  /// The Formbricks app URL.
  final String appUrl;

  /// The workspace id.
  final String workspaceId;

  /// Optional log level (defaults from build mode in `setup`).
  final LogLevel? logLevel;

  /// How surveys render, applied before anything else. Null leaves whatever
  /// [Formbricks.setAppearance] already set.
  final FormbricksAppearance? appearance;

  /// WebView host builder override.
  final WebViewHostBuilder? webViewHostBuilder;

  /// External-URL launcher override.
  final LaunchUrlFn? launch;

  /// HTTP client override for SDK Core's requests.
  final http.Client? httpClient;

  /// No effect any more: SDK Core runs its own timers. Kept so existing calls
  /// compile.
  final bool startTicker;

  /// Initializes the SDK against [appUrl] / [workspaceId].
  ///
  /// Completes with `Ok` on success or `Err(MissingFieldError)` for invalid
  /// input. Throws [FormbricksSetupError] if setup fails on the network or is
  /// refused (a failed first setup puts the SDK in a 10-minute error state).
  ///
  /// SDK Core runs in a mounted [Formbricks] widget. With none mounted, the
  /// setup waits up to 10 s for one and this completes with `Ok` at once, so
  /// `await Formbricks.setup(...)` before `runApp` still works; a later failure
  /// is logged instead.
  static Future<Result<void, FormbricksError>> setup({
    required String appUrl,
    required String workspaceId,
    LogLevel? logLevel,
    @visibleForTesting http.Client? httpClient,
    @visibleForTesting bool startTicker = true,
  }) => _setUp(
    appUrl: appUrl,
    workspaceId: workspaceId,
    logLevel: logLevel,
    httpClient: httpClient,
    fromWidget: false,
  );

  /// The widget sets up just before it counts as mounted, and waits for SDK
  /// Core's answer: [fromWidget].
  static Future<Result<void, FormbricksError>> _setUp({
    required String appUrl,
    required String workspaceId,
    required LogLevel? logLevel,
    required http.Client? httpClient,
    required bool fromWidget,
  }) async {
    Logger.configure(
      level: logLevel ?? (kDebugMode ? LogLevel.debug : LogLevel.error),
    );
    if (workspaceId.isEmpty) {
      return Result.err(MissingFieldError('workspaceId'));
    }
    if (appUrl.isEmpty) return Result.err(MissingFieldError('appUrl'));
    if (originOf(appUrl) == null) {
      return Result.err(
        MissingFieldError(
          'appUrl',
          message: 'appUrl must be a valid http(s) URL',
        ),
      );
    }
    if (httpClient != null) sdkCoreShell.httpClient = httpClient;
    // SDK Core refuses a later setup on another origin, so the shell keeps
    // the app URL of the run's first setup.
    final normalizedAppUrl = appUrl.replaceAll(RegExp(r'/+$'), '');
    final setup = _send('setup', {
      'appUrl': normalizedAppUrl,
      'workspaceId': workspaceId,
    });
    // 1.3.x ran without UI, and its README suggested awaiting setup before
    // `runApp`. Awaiting SDK Core's answer there would hold up the very widget
    // it waits for, so with none mounted the answer only goes to the log.
    if (!fromWidget && sdkCoreShell.host == null) {
      unawaited(
        setup.then(
          (result) {
            if (result case Err(:final error)) _logSetupFailure(error);
          },
          onError: (Object error) {
            if (error is FormbricksError) return _logSetupFailure(error);
            Logger.error('Initialization failed: $error');
          },
        ),
      );
      return const Result.ok(null);
    }
    return setup;
  }

  static void _logSetupFailure(FormbricksError error) => Logger.error(
    'Initialization failed: ${error.code.wire}: ${error.message}',
  );

  /// Sets how surveys render: [FormbricksAppearance.light] (default),
  /// [FormbricksAppearance.dark], or [FormbricksAppearance.system] to follow the
  /// app's own theme (its `Theme` / `ThemeMode`), not the phone's.
  ///
  /// Synchronous, so it works before `setup` completes. An open survey switches
  /// in place and keeps its answers.
  /// Kept across [logout], forgotten when the app restarts, and never sent to the
  /// server. A string (`'dark'`) is accepted too; an unknown value is logged and
  /// falls back to light.
  ///
  /// ```dart
  /// Formbricks.setAppearance(FormbricksAppearance.dark);
  /// ```
  static void setAppearance(Object appearance) {
    AppearanceState.instance.set(appearance);
    _sendInOrder('setAppearance', _appearanceArgs());
  }

  /// Tracks a code action. Throws [NotSetupError] before setup.
  ///
  /// Returns `Ok` when the action matched (or matched nothing) or an
  /// `Err(InvalidCodeError)` for an unknown code. A matching survey is shown
  /// by the mounted [Formbricks] widget.
  static Future<Result<void, FormbricksError>> track(String name) =>
      _send('track', {'code': name});

  /// Identifies the current contact as [userId]. Throws [NotSetupError]
  /// before setup.
  ///
  /// Idempotent for the already-set value; switching to a different id resets
  /// the prior user state, Embedded Data included, first.
  static Future<Result<void, FormbricksError>> setUserId(String userId) async {
    // SDK Core clears Embedded Data when the user changes, and so must the
    // shell's copy: here, when the call is made, so Embedded Data set right
    // after it survives. Before the first read of this run the saved user
    // isn't known yet; that read starts before the command is queued, so it
    // sees the user from before this call.
    final storage = sdkCoreShell.storage;
    final bag = EmbeddedDataStore.instance;
    final known = storage.latest;
    final saved = known == null ? storage.read() : null;
    if (known != null && _isOtherUser(known.value, userId)) bag.clear();
    final held = bag.snapshot();
    final answer = sdkCoreShell.call('setUserId', {'userId': userId});
    if (saved != null && _isOtherUser(await saved, userId)) {
      bag.removeUnchanged(held);
    }
    return _result('setUserId', await answer);
  }

  static bool _isOtherUser(String? saved, String userId) {
    final current = _savedUserId(saved);
    return current != null && current != userId;
  }

  /// Sets a single contact attribute [key] = [value]. Throws
  /// [NotSetupError] before setup.
  ///
  /// [value] may be a `String`, a finite `num`, or a `DateTime` (dates
  /// serialize to ISO-8601); anything else is
  /// `Err(UnsupportedAttributeValueError)`.
  static Future<Result<void, FormbricksError>> setAttribute(
    String key,
    Object value,
  ) => setAttributes({key: value});

  /// Sets multiple contact [attributes] at once. See [setAttribute].
  static Future<Result<void, FormbricksError>> setAttributes(
    Map<String, Object> attributes,
  ) async {
    final values = <String, Object>{};
    for (final MapEntry(:key, :value) in attributes.entries) {
      if (value is DateTime) {
        values[key] = value.toUtc().toIso8601String();
      } else if (value is String || (value is num && value.isFinite)) {
        values[key] = value;
      } else {
        final error = UnsupportedAttributeValueError(
          key,
          value.runtimeType.toString(),
          message: value is num
              ? 'Attribute `$key` is $value: numbers must be finite.'
              : null,
        );
        Logger.error(error.message);
        return Result.err(error);
      }
    }
    return _send('setAttributes', {'attributes': values});
  }

  /// Sets the contact's preferred [language]. Throws [NotSetupError] before
  /// setup.
  static Future<Result<void, FormbricksError>> setLanguage(String language) =>
      _send('setLanguage', {'language': language});

  /// Attaches Embedded Data to future responses without tying it to a trigger.
  ///
  /// Merges into an in-memory bag — last write wins per key, and an explicit
  /// `null` removes a key. Values land only on the survey's declared *ingested*
  /// fields; anything else is dropped and logged by the survey renderer, never
  /// fatal. Values must be a `String`, `num`, `bool` or `DateTime`.
  ///
  /// Deliberately synchronous and callable before `setup`, unlike the methods
  /// above: a host that pushes context at launch must not have that value
  /// silently dropped because `setup` had not finished. The bag is pure
  /// memory, and calling it on every screen change is free.
  ///
  /// The bag is snapshotted when a survey is displayed and frozen for its
  /// lifetime, so a value set while a survey is on screen reaches the *next*
  /// response, not that one. It is never persisted: a cold app start begins
  /// empty and the host re-pushes.
  ///
  /// ```dart
  /// Formbricks.setEmbeddedData({'plan': 'pro', 'seats': 25});
  /// Formbricks.setEmbeddedData({'screen': null}); // removes the key
  /// ```
  static void setEmbeddedData(Map<String, Object?> data) {
    final accepted = EmbeddedDataStore.instance.set(data);
    if (accepted.isNotEmpty) {
      _sendInOrder('setEmbeddedData', {'data': accepted});
    }
  }

  /// Removes one Embedded Data key, or the whole bag when called with no
  /// argument — logout, or a hard context switch.
  ///
  /// ```dart
  /// Formbricks.clearEmbeddedData('plan'); // one key
  /// Formbricks.clearEmbeddedData();       // everything
  /// ```
  ///
  /// The [key] is typed `Object?` around a private sentinel rather than as a
  /// plain `String?`, so that "called with no argument" and "called with a key
  /// that evaluated to null" stay different things — the same distinction the
  /// JS SDK draws by argument count. A host that reads the key from its own
  /// state (`clearEmbeddedData(prefs['fieldToClear'])`) must not wipe the whole
  /// bag when that state is empty; that call is a logged no-op.
  ///
  /// The sentinel is a const instance of the private [_ClearWholeBag] rather
  /// than a `const Object()`: const instances are canonicalized, so the latter
  /// would make `clearEmbeddedData(const Object())` from host code an accidental
  /// clear-everything.
  static void clearEmbeddedData([Object? key = _clearWholeBag]) {
    if (identical(key, _clearWholeBag)) {
      EmbeddedDataStore.instance.clear();
      _sendInOrder('clearEmbeddedData', {});
      return;
    }
    if (key is! String) {
      Logger.error(
        'clearEmbeddedData: expected a field name — nothing was cleared '
        '(call with no argument to clear everything)',
      );
      return;
    }
    EmbeddedDataStore.instance.remove(key);
    _sendInOrder('clearEmbeddedData', {'key': key});
  }

  /// Logs the current user out, resetting user state to anonymous and
  /// clearing Embedded Data. Throws [NotSetupError] before setup.
  static Future<Result<void, FormbricksError>> logout() {
    EmbeddedDataStore.instance.clear();
    return _send('logout');
  }

  /// Returns the raw JSON the SDK has persisted in `SharedPreferences` (under
  /// the `formbricks-flutter` key), or `null` if nothing is stored yet.
  static Future<String?> debugStoredConfig() => sdkCoreShell.storage.read();

  /// Clears the persisted config (the `formbricks-flutter` key). Debug helper —
  /// the SDK stays "set up" for this process, so the next workspace/user sync
  /// will repopulate storage.
  static Future<void> debugClearStoredConfig() => sdkCoreShell.storage.remove();

  // Embedded Data and appearance go to a running SDK Core, and wait behind
  // calls made before them, so a `setUserId` or `logout` still waiting can't
  // clear a later value. With nothing waiting, a new SDK Core gets them on
  // `ready` instead.
  static void _sendInOrder(String name, Map<String, Object?> args) {
    final shell = sdkCoreShell;
    if (shell.state == SdkCoreState.ready || shell.hasWaitingCalls) {
      unawaited(shell.call(name, args));
    }
  }

  static Future<Result<void, FormbricksError>> _send(
    String name, [
    Map<String, Object?> args = const {},
  ]) async => _result(name, await sdkCoreShell.call(name, args));

  @override
  State<Formbricks> createState() => _FormbricksState();
}

class _FormbricksState extends State<Formbricks> {
  @override
  void initState() {
    super.initState();
    // Local state, not part of setup, and in place before the first survey renders.
    final appearance = widget.appearance;
    if (appearance != null) AppearanceState.instance.set(appearance);
    unawaited(_setup());
    sdkCoreShell.mount(this);
  }

  @override
  void dispose() {
    sdkCoreShell.unmount(this);
    super.dispose();
  }

  Future<void> _setup() async {
    try {
      final result = await Formbricks._setUp(
        appUrl: widget.appUrl,
        workspaceId: widget.workspaceId,
        logLevel: widget.logLevel,
        httpClient: widget.httpClient,
        fromWidget: true,
      );
      // Unmounted before SDK Core answered: the next mount sets up again.
      if (!mounted) return;
      if (result case Err(:final error)) Formbricks._logSetupFailure(error);
    } on FormbricksError catch (error) {
      if (!mounted) return;
      Formbricks._logSetupFailure(error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final shell = sdkCoreShell;
    return ListenableBuilder(
      listenable: Listenable.merge([shell.engine, shell.survey]),
      builder: (context, _) {
        final engine = shell.engine.value;
        final show = shell.survey.value;
        if (!identical(shell.host, this)) return const SizedBox.shrink();
        return Stack(
          children: [
            ?engine?.view,
            if (show != null)
              SurveyWebView(
                // A different show forces a fresh State and route teardown.
                key: ValueKey<String>(show.id),
                show: show,
                onEvent: (type, {responseId, reason}) => shell.reportSurvey(
                  show,
                  type,
                  responseId: responseId,
                  reason: reason,
                ),
                webViewHostBuilder: widget.webViewHostBuilder,
                launch: widget.launch,
              ),
          ],
        );
      },
    );
  }
}

/// SDK Core's answer as the result the method always returned. No new error
/// type or case: [FormbricksError] is sealed and public.
Result<void, FormbricksError> _result(String command, SdkCoreAnswer answer) {
  final message = answer.message;
  final isSetup = command == 'setup';
  switch (answer.code) {
    case null:
      return const Result.ok(null);
    // Before setup, the queue-based SDK threw rather than returned this.
    case 'not_setup' || SdkCoreAnswer.dropped:
      if (isSetup) return Result.err(NotSetupError(message));
      throw NotSetupError(message);
    case 'network_error' || 'forbidden' when isSetup:
      throw FormbricksSetupError(
        code: answer.code == 'forbidden'
            ? FormbricksErrorCode.forbidden
            : FormbricksErrorCode.networkError,
      );
    case 'invalid_input' when command == 'track':
      return Result.err(InvalidCodeError(message));
    case 'invalid_input':
      return Result.err(MissingFieldError(command, message: message));
    case 'network_error':
      return Result.err(NetworkError(message: message, status: 0));
    case 'forbidden':
      return Result.err(NetworkError(message: message, status: 403));
    // `unsupported`, or a code a newer SDK Core added.
    case final String code:
      return Result.err(
        InternalError(operation: command, cause: code, message: message),
      );
  }
}

/// The user id in SDK Core's saved string (spec section 4's storage shape).
String? _savedUserId(String? saved) {
  try {
    final user = (jsonDecode(saved ?? '{}') as Map)['user'];
    final id = user is Map && user['data'] is Map
        ? (user['data'] as Map)['userId']
        : null;
    return id is String ? id : null;
  } catch (_) {
    return null;
  }
}
