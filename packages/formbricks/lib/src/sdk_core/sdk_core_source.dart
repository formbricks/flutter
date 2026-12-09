import 'dart:convert';

import 'package:flutter/services.dart';

/// The protocol this shell speaks: SDK Core's major version. It runs only
/// copies of its own protocol.
const int sdkCoreProtocol = 1;

/// Where a copy of SDK Core came from.
enum SdkCoreSourceKind {
  /// Shipped inside the SDK.
  bundled,

  /// Downloaded from the app URL's server by the Loader, and checked against
  /// the manifest's hash.
  downloaded,

  /// For tests: the conformance script and other fakes.
  test,
}

/// A copy of SDK Core the shell can run, and where it came from, for the
/// `SDK Core 0.0.1 (bundled), protocol 1` line.
class SdkCoreSource {
  /// Creates a source.
  const SdkCoreSource({
    required this.code,
    required this.version,
    required this.sha256,
    required this.kind,
  });

  /// The UMD file, which defines `formbricksSdkCore.createSdkCore`.
  final String code;

  /// The version it was published as.
  final String version;

  /// The SHA-256 it was published with, in lower-case hex.
  final String sha256;

  /// Where it came from.
  final SdkCoreSourceKind kind;
}

/// The copy shipped inside the SDK, `assets/sdk_core/mobile.umd.cjs`, with the
/// `{version, sha256}` it was published with in `mobile-build.json`. CI checks
/// the file against that hash and the recorded source `commit`
/// (`tool/sdk_core/update_bundled_sdk_core.sh`); the shell reads only the
/// first two.
///
/// Support window: it exists for servers before 6.3, which serve no SDK Core
/// to download. It also covers a first start without network and a downloaded
/// copy that fails. Refresh it at SDK releases, not after every SDK Core
/// change. Planned removal: Formbricks 7.0, when servers before 6.3 are no
/// longer supported.
Future<SdkCoreSource?> loadBundledSdkCore([AssetBundle? bundle]) async {
  const folder = 'packages/formbricks/assets/sdk_core';
  final assets = bundle ?? rootBundle;
  try {
    final build = jsonDecode(
      await assets.loadString('$folder/mobile-build.json', cache: false),
    );
    if (build case {
      'version': final String version,
      'sha256': final String sha256,
    }) {
      return SdkCoreSource(
        code: await assets.loadString('$folder/mobile.umd.cjs', cache: false),
        version: version,
        sha256: sha256,
        kind: SdkCoreSourceKind.bundled,
      );
    }
    return null;
  } catch (_) {
    return null;
  }
}
