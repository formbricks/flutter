import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../common/logger.dart';
import '../sdk_version.dart' as release;
import 'sdk_core_copy_store.dart';
import 'sdk_core_hash.dart';
import 'sdk_core_http.dart';
import 'sdk_core_source.dart';

/// Picks which SDK Core copy the shell runs, and hears how it went.
abstract interface class SdkCoreLoading {
  /// The copy to start for [appUrl]; the bundled copy without one.
  Future<SdkCoreSource?> pickCopy(String? appUrl);

  /// The copy shipped in the SDK, for when a picked copy fails.
  Future<SdkCoreSource?> bundledCopy();

  /// Right before the copy's code runs: writes the crash-guard note.
  void willStart(SdkCoreSource source);

  /// The copy sent `ready` and speaks this shell's protocol.
  void didStart(SdkCoreSource source);

  /// The copy's code ran and failed: it threw, sent no `ready`, or speaks
  /// another protocol.
  void didFail(SdkCoreSource source);

  /// The shell stopped the copy because its widget unmounted: not a crash.
  void didStop(SdkCoreSource source);
}

/// One copy the manifest names. [url] is relative to the manifest
/// (`mobile-<sha12>.umd.cjs`).
typedef SdkCoreManifestCopy = ({
  int protocol,
  String version,
  String sha256,
  String url,
});

/// The Loader (spec section 5): part of the shell, never of SDK Core, because
/// SDK Core can't vouch for itself and a bug in its own update code would
/// block its own fix.
///
/// - First start (nothing stored): read `<appUrl>/js/sdk/mobile.json`,
///   download the copy for this shell's protocol, check its SHA-256, store it
///   and run it, all within [firstStartDeadline]. Any failure runs the
///   bundled copy.
/// - Later starts run the stored copy only if it came from the same app URL,
///   has this shell's protocol, passes the hash check again and isn't marked
///   bad. Otherwise the bundled copy runs.
/// - After `ready`, unless this start read it already, the manifest is read
///   in the background. A different hash is downloaded, checked and replaces
///   the stored copy for the next start; there is no "is it newer?" check, so
///   a rollback is the manifest naming an older copy. A 404 deletes the stored
///   copy; a network error or any other status deletes nothing.
/// - A copy that fails while starting is deleted and its hash marked bad. The
///   crash guard writes `starting <hash>` right before a downloaded copy's
///   code runs and clears it on `ready`; a note found on the next start marks
///   that copy bad too. The bad hash is never downloaded again; it is
///   forgotten when the manifest names another hash or the SDK release
///   changes.
/// - A hash mismatch never crashes: the file doesn't run, and an `error`
///   names both hashes and what runs instead.
///
/// Trust boundary: the file and its hash both come from the app URL's server
/// over TLS (an app URL that is not https gets the bundled copy only, except
/// on a loopback host), so the check catches cut-off downloads, stale or mixed CDN copies
/// and corrupted files, not a compromised server. Only the app URL's origin is
/// ever fetched.
class SdkCoreLoader implements SdkCoreLoading {
  /// Creates a Loader.
  SdkCoreLoader({
    required this.store,
    required this.client,
    required this.loadBundled,
    this.firstStartDeadline = const Duration(seconds: 10),
    this.requestTimeout = const Duration(seconds: 10),
    this.sdkVersion = release.sdkVersion,
  });

  /// Where the stored copy lives.
  final SdkCoreCopyStore store;

  /// Loads the copy shipped in the SDK.
  final Future<SdkCoreSource?> Function() loadBundled;

  /// Makes the manifest and file GETs.
  final http.Client client;

  /// For the manifest and the download together, on a first start.
  final Duration firstStartDeadline;

  /// For each GET.
  final Duration requestTimeout;

  /// The SDK release: a bad hash marked by another one is forgotten.
  final String sdkVersion;

  static const int _maxManifestBytes = 64 * 1024;
  static const int _maxFileBytes = 2 * 1024 * 1024;

  String? _appUrl;

  // So `ready` doesn't read the manifest a second time.
  bool _readManifestThisStart = false;

  @override
  Future<SdkCoreSource?> pickCopy(String? appUrl) async {
    final normalized = appUrl == null ? null : normalizedAppUrl(appUrl);
    if (normalized != null && !allowsSdkCoreDownload(normalized)) {
      Logger.debug(
        'The app URL is not https, so SDK Core is not downloaded; the bundled '
        'copy runs',
      );
    }
    // Without an app URL nothing is downloaded, stored or run from storage.
    _appUrl = normalized != null && allowsSdkCoreDownload(normalized)
        ? normalized
        : null;
    _readManifestThisStart = false;
    final url = _appUrl;
    if (url == null) return bundledCopy();
    final isLaterStart = store.copyInfo(url) != null;
    _forgetBadCopyFromAnotherRelease(url);
    _applyCrashGuard(url);
    if (isLaterStart) return _storedSource(url) ?? await bundledCopy();
    return _firstStart(url);
  }

  @override
  Future<SdkCoreSource?> bundledCopy() => loadBundled();

  @override
  void willStart(SdkCoreSource source) {
    final appUrl = _appUrl;
    if (source.kind == SdkCoreSourceKind.downloaded && appUrl != null) {
      store.setStartingNote(source.sha256, appUrl);
    }
  }

  @override
  void didStart(SdkCoreSource source) {
    final appUrl = _appUrl;
    if (appUrl == null) return;
    if (source.kind == SdkCoreSourceKind.downloaded) {
      store.clearStartingNote(appUrl);
    }
    if (_readManifestThisStart) return;
    _readManifestThisStart = true;
    unawaited(_update(appUrl, isFirstStart: false));
  }

  @override
  void didFail(SdkCoreSource source) {
    final appUrl = _appUrl;
    if (source.kind == SdkCoreSourceKind.downloaded && appUrl != null) {
      _markBad(source.sha256, appUrl);
    }
  }

  /// A widget can unmount before `ready`; only a note an app death leaves
  /// behind may count against the copy.
  @override
  void didStop(SdkCoreSource source) {
    final appUrl = _appUrl;
    if (source.kind == SdkCoreSourceKind.downloaded && appUrl != null) {
      store.clearStartingNote(appUrl);
    }
  }

  Future<SdkCoreSource?> _firstStart(String appUrl) {
    final pick = Completer<SdkCoreSource?>();
    void finish(SdkCoreSource? downloaded) {
      if (pick.isCompleted) return;
      if (downloaded != null) return pick.complete(downloaded);
      pick.complete(bundledCopy());
    }

    final deadline = Timer(firstStartDeadline, () {
      Logger.warn(
        'SDK Core could not be downloaded within '
        '${firstStartDeadline.inMilliseconds} ms; the bundled copy runs '
        'instead',
      );
      finish(null);
    });
    _readManifestThisStart = true;
    // A download that lands after the deadline is still stored, for the next
    // start.
    unawaited(
      _update(appUrl, isFirstStart: true).then((downloaded) {
        deadline.cancel();
        finish(downloaded);
      }),
    );
    return pick.future;
  }

  /// The stored copy, if it may run. One that may not is deleted, so the next
  /// update replaces it.
  SdkCoreSource? _storedSource(String appUrl) {
    final info = store.copyInfo(appUrl);
    if (info == null) return null;
    final problem = _problemWith(info, appUrl);
    final bytes = problem == null ? store.copyBytes(info) : null;
    final actual = bytes == null ? null : sha256Hex(bytes);
    if (problem != null) {
      Logger.warn(
        "The stored SDK Core ${info.version} doesn't run: $problem. The "
        'bundled copy runs instead.',
      );
    } else if (bytes == null) {
      Logger.warn(
        'The stored SDK Core ${info.version} could not be read. The bundled '
        'copy runs instead.',
      );
    } else if (actual != info.sha256) {
      Logger.error(
        'The stored SDK Core ${info.version} failed the hash check: expected '
        "${info.sha256}, found $actual. It doesn't run; the bundled copy runs "
        'instead.',
      );
    } else {
      return SdkCoreSource(
        code: utf8.decode(bytes, allowMalformed: true),
        version: info.version,
        sha256: info.sha256,
        kind: SdkCoreSourceKind.downloaded,
      );
    }
    store.deleteCopy(appUrl);
    return null;
  }

  String? _problemWith(SdkCoreStoredCopy info, String appUrl) {
    if (info.appUrl != appUrl) return 'it came from another app URL';
    if (info.protocol != sdkCoreProtocol) {
      return 'it speaks protocol ${info.protocol}, this shell speaks '
          '$sdkCoreProtocol';
    }
    if (store.badCopy(appUrl)?.sha256 == info.sha256) return 'it is marked bad';
    return null;
  }

  void _applyCrashGuard(String appUrl) {
    final hash = store.startingNote(appUrl);
    if (hash == null) return;
    Logger.warn(
      'SDK Core ${hash.substring(0, hash.length.clamp(0, 12))} sent no ready '
      "on the last start; it counts as bad and doesn't run again",
    );
    _markBad(hash, appUrl);
  }

  void _markBad(String hash, String appUrl) {
    if (store.copyInfo(appUrl)?.sha256 == hash) store.deleteCopy(appUrl);
    store
      ..setBadCopy((sha256: hash, sdkVersion: sdkVersion), appUrl)
      ..clearStartingNote(appUrl);
  }

  void _forgetBadCopyFromAnotherRelease(String appUrl) {
    final bad = store.badCopy(appUrl);
    if (bad != null && bad.sdkVersion != sdkVersion) store.clearBadCopy(appUrl);
  }

  /// Reads the manifest and stores the copy it names for this shell's
  /// protocol, if it is new. The stored copy, or null when nothing new was
  /// stored.
  Future<SdkCoreSource?> _update(
    String appUrl, {
    required bool isFirstStart,
  }) async {
    final manifestUrl = '$appUrl/js/sdk/mobile.json';
    final manifest = await fetchSdkCoreFile(
      client,
      manifestUrl,
      timeout: requestTimeout,
      maxBytes: _maxManifestBytes,
    );
    Logger.debug('GET $manifestUrl → ${manifest?.status ?? 'network error'}');
    // No manifest: a server from before 6.3, or one that withdrew downloads.
    if (manifest?.status == 404 && store.copyInfo(appUrl) != null) {
      Logger.info(
        'The server has no SDK Core manifest; removed the stored copy',
      );
      store.deleteCopy(appUrl);
    }
    if (manifest == null || !_isOk(manifest.status)) return null;
    final copy = _manifestCopy(manifest.body);
    final fileUrl = copy == null
        ? null
        : _downloadUrl(copy, appUrl, manifestUrl);
    if (copy == null || fileUrl == null) return null;

    final file = await fetchSdkCoreFile(
      client,
      fileUrl,
      timeout: requestTimeout,
      maxBytes: _maxFileBytes,
    );
    Logger.debug('GET $fileUrl → ${file?.status ?? 'network error'}');
    final bytes = file == null || !_isOk(file.status)
        ? null
        : _checked(file.body, copy, appUrl, isFirstStart: isFirstStart);
    if (bytes == null) return null;
    try {
      store.saveCopy((
        appUrl: appUrl,
        protocol: copy.protocol,
        version: copy.version,
        sha256: copy.sha256,
      ), bytes);
    } on FileSystemException catch (error) {
      Logger.warn('SDK Core ${copy.version} could not be stored: $error');
      return null;
    }
    Logger.debug('Stored SDK Core ${copy.version}');
    return SdkCoreSource(
      code: utf8.decode(bytes, allowMalformed: true),
      version: copy.version,
      sha256: copy.sha256,
      kind: SdkCoreSourceKind.downloaded,
    );
  }

  /// The copy for this shell's protocol, hash in lower case.
  SdkCoreManifestCopy? _manifestCopy(Uint8List body) {
    final copies = body.length > _maxManifestBytes
        ? null
        : parseSdkCoreManifest(body);
    if (copies == null) {
      Logger.warn('The SDK Core manifest could not be read');
      return null;
    }
    final copy = copies.where((c) => c.protocol == sdkCoreProtocol).firstOrNull;
    if (copy == null) {
      Logger.debug(
        'The SDK Core manifest names no copy for protocol $sdkCoreProtocol',
      );
    }
    return copy;
  }

  /// Where to download [copy] from, or null when its hash is invalid, marked
  /// bad or stored already, or it is off the app URL's origin. A manifest that
  /// names another hash than the bad one clears the mark.
  String? _downloadUrl(
    SdkCoreManifestCopy copy,
    String appUrl,
    String manifestUrl,
  ) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(copy.sha256)) {
      Logger.warn(
        'The SDK Core manifest names no valid SHA-256 for ${copy.version}',
      );
      return null;
    }
    final bad = store.badCopy(appUrl);
    if (bad?.sha256 == copy.sha256) {
      Logger.debug(
        'SDK Core ${copy.version} is marked bad; not downloading it again',
      );
      return null;
    }
    if (bad != null) store.clearBadCopy(appUrl);
    if (store.copyInfo(appUrl)?.sha256 == copy.sha256) return null;
    final reference = Uri.tryParse(copy.url);
    final base = Uri.tryParse(manifestUrl);
    final fileUrl = reference == null || base == null
        ? null
        : '${base.resolveUri(reference)}';
    if (fileUrl == null || originOf(fileUrl) != originOf(appUrl)) {
      Logger.warn(
        'Refused SDK Core ${copy.version} at ${copy.url}: only the app '
        "URL's origin is used",
      );
      return null;
    }
    return fileUrl;
  }

  Uint8List? _checked(
    Uint8List bytes,
    SdkCoreManifestCopy copy,
    String appUrl, {
    required bool isFirstStart,
  }) {
    if (bytes.length > _maxFileBytes) {
      Logger.warn(
        'SDK Core ${copy.version} is larger than $_maxFileBytes bytes; it '
        "isn't used",
      );
      return null;
    }
    final actual = sha256Hex(bytes);
    if (actual == copy.sha256) return bytes;
    final stored = store.copyInfo(appUrl);
    final String fallback;
    if (isFirstStart) {
      fallback = 'the bundled copy runs instead';
    } else if (stored == null) {
      fallback = 'the bundled copy stays in use';
    } else {
      fallback = 'the stored SDK Core ${stored.version} stays in use';
    }
    Logger.error(
      'SDK Core ${copy.version} failed the hash check: the manifest says '
      "${copy.sha256}, the download is $actual. It doesn't run; $fallback.",
    );
    return null;
  }

  static bool _isOk(int status) => status >= 200 && status < 300;
}

/// `/js/sdk/mobile.json`'s copies, or null when [body] is not a manifest.
/// Copies it can't read are skipped.
List<SdkCoreManifestCopy>? parseSdkCoreManifest(List<int> body) {
  try {
    if (jsonDecode(utf8.decode(body)) case {
      'copies': final List<Object?> copies,
    }) {
      return [
        for (final copy in copies)
          if (copy case {
            'protocol': final int protocol,
            'version': final String version,
            'sha256': final String sha256,
            'url': final String url,
          })
            (
              protocol: protocol,
              version: version,
              sha256: sha256.toLowerCase(),
              url: url,
            ),
      ];
    }
    return null;
  } on FormatException {
    return null;
  }
}
