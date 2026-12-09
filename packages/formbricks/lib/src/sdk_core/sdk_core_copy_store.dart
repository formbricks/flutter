import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../common/logger.dart';
import 'sdk_core_hash.dart';

/// What the Loader knows about the stored copy: where it came from and what
/// the manifest said about it.
typedef SdkCoreStoredCopy = ({
  String appUrl,
  int protocol,
  String version,
  String sha256,
});

/// The one hash the Loader never downloads again, and the SDK release that
/// marked it.
typedef SdkCoreBadCopy = ({String sha256, String sdkVersion});

/// The app URL without trailing slashes, so `https://x.test` and
/// `https://x.test/` share one stored copy.
String normalizedAppUrl(String appUrl) => appUrl.replaceAll(RegExp(r'/+$'), '');

/// The SDK's own folder in the app's sandbox, never the app's shared space.
/// The same place as the native SDKs: `no_backup/formbricks/sdk-core` on
/// Android, `Library/Application Support/com.formbricks.sdk/sdk-core` on iOS.
/// Without a path plugin, it is found from the temp folder, which sits right
/// inside the app's own folder on both (`code_cache` on Android, `tmp` on iOS).
Directory? sdkCoreCopyRoot({String? temp, String? os}) {
  final app = Directory(temp ?? Directory.systemTemp.path).parent.path;
  return switch (os ?? Platform.operatingSystem) {
    'android' => Directory('$app/no_backup/formbricks/sdk-core'),
    'ios' => Directory(
      '$app/Library/Application Support/com.formbricks.sdk/sdk-core',
    ),
    _ => null,
  };
}

/// The Loader's files, one folder per app URL (spec section 5): `<root>/<key>/`
/// holds the stored copy (`<sha256>.umd.cjs` and `copy.json`), the bad hash
/// (`bad.json`) and the crash-guard note (`starting`).
///
/// Synchronous: the files are small, and the crash-guard note must be on disk
/// before the copy's code runs. A file that can't be read counts as missing.
class SdkCoreCopyStore {
  /// A store in [root]; none without one, so nothing is ever stored.
  SdkCoreCopyStore(this.root);

  /// Where the folders live.
  final Directory? root;

  static const String _info = 'copy.json';
  static const String _bad = 'bad.json';
  static const String _note = 'starting';
  static const String _code = '.umd.cjs';

  /// [appUrl]'s folder. Named by a hash, so any app URL makes a safe name.
  Directory? folder(String appUrl) {
    final key = sha256Hex(utf8.encode(normalizedAppUrl(appUrl)));
    return root == null
        ? null
        : Directory('${root!.path}/${key.substring(0, 32)}');
  }

  /// The stored copy's details, if there is one.
  SdkCoreStoredCopy? copyInfo(String appUrl) {
    if (_readJson(appUrl, _info) case {
      'appUrl': final String storedAppUrl,
      'protocol': final int protocol,
      'version': final String version,
      'sha256': final String sha256,
    }) {
      return (
        appUrl: storedAppUrl,
        protocol: protocol,
        version: version,
        sha256: sha256,
      );
    }
    return null;
  }

  /// The stored copy's file.
  Uint8List? copyBytes(SdkCoreStoredCopy info) =>
      _read(info.appUrl, '${info.sha256}$_code', (f) => f.readAsBytesSync());

  /// Replaces the stored copy. The file goes first, under its own hash, and
  /// `copy.json` then points at it with one rename: an interrupted save leaves
  /// the last good copy in place. Throws a [FileSystemException] when it can't.
  void saveCopy(SdkCoreStoredCopy info, List<int> bytes) {
    final folder = _makeFolder(info.appUrl);
    final code = '${info.sha256}$_code';
    _writeAtomically(File('${folder.path}/$code'), bytes);
    final json = {
      'appUrl': info.appUrl,
      'protocol': info.protocol,
      'version': info.version,
      'sha256': info.sha256,
    };
    _writeAtomically(
      File('${folder.path}/$_info'),
      utf8.encode(jsonEncode(json)),
    );
    _removeCodeFiles(folder, except: code);
  }

  /// Deletes the stored copy.
  void deleteCopy(String appUrl) {
    final folder = this.folder(appUrl);
    if (folder == null) return;
    _remove(File('${folder.path}/$_info'));
    _removeCodeFiles(folder);
  }

  /// The hash marked bad, if any.
  SdkCoreBadCopy? badCopy(String appUrl) {
    if (_readJson(appUrl, _bad) case {
      'sha256': final String sha256,
      'sdkVersion': final String sdkVersion,
    }) {
      return (sha256: sha256, sdkVersion: sdkVersion);
    }
    return null;
  }

  /// Marks a hash bad. Not remembered when it can't be written: at worst the
  /// copy is downloaded and fails once more.
  void setBadCopy(SdkCoreBadCopy bad, String appUrl) => _tryWrite(
    appUrl,
    _bad,
    jsonEncode({'sha256': bad.sha256, 'sdkVersion': bad.sdkVersion}),
  );

  /// Forgets the bad hash.
  void clearBadCopy(String appUrl) => _removeIn(appUrl, _bad);

  /// The hash of the stored copy that was starting and has not sent `ready`
  /// since.
  String? startingNote(String appUrl) =>
      _read(appUrl, _note, (f) => f.readAsStringSync());

  /// Writes the crash-guard note. Without it a crash goes unnoticed once; the
  /// ready timeout still applies.
  void setStartingNote(String sha256, String appUrl) =>
      _tryWrite(appUrl, _note, sha256);

  /// Clears the crash-guard note.
  void clearStartingNote(String appUrl) => _removeIn(appUrl, _note);

  T? _read<T>(String appUrl, String name, T Function(File file) read) {
    final folder = this.folder(appUrl);
    if (folder == null) return null;
    final file = File('${folder.path}/$name');
    try {
      return file.existsSync() ? read(file) : null;
    } on FileSystemException {
      return null;
    }
  }

  Object? _readJson(String appUrl, String name) {
    try {
      return _read<Object?>(
        appUrl,
        name,
        (f) => jsonDecode(f.readAsStringSync()),
      );
    } on FormatException {
      return null;
    }
  }

  Directory _makeFolder(String appUrl) {
    final folder = this.folder(appUrl);
    if (folder == null) {
      throw const FileSystemException('The SDK has no folder to store in');
    }
    return folder..createSync(recursive: true);
  }

  void _tryWrite(String appUrl, String name, String text) {
    try {
      final folder = _makeFolder(appUrl);
      _writeAtomically(File('${folder.path}/$name'), utf8.encode(text));
    } on FileSystemException {
      // See the callers.
    }
  }

  void _writeAtomically(File target, List<int> bytes) {
    final temp = File('${target.path}.tmp');
    try {
      temp
        ..writeAsBytesSync(bytes, flush: true)
        ..renameSync(target.path);
    } on FileSystemException {
      // Nothing else removes a `.tmp`, and each hash leaves its own.
      _remove(temp);
      rethrow;
    }
  }

  void _removeIn(String appUrl, String name) {
    final folder = this.folder(appUrl);
    if (folder != null) _remove(File('${folder.path}/$name'));
  }

  void _removeCodeFiles(Directory folder, {String? except}) {
    try {
      for (final file in folder.listSync().whereType<File>()) {
        final name = file.uri.pathSegments.last;
        if (name.endsWith(_code) && name != except) _remove(file);
      }
    } on FileSystemException {
      // No folder, so no files.
    }
  }

  /// A file left behind is logged: a stale note or copy would be read again
  /// on the next start.
  void _remove(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      Logger.warn('Could not delete ${file.path}');
    }
  }
}
