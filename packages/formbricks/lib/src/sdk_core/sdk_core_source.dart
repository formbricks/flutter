import 'dart:convert';

import 'package:flutter/services.dart';

/// A copy of SDK Core the shell can run, and where it came from, for the
/// `SDK Core 0.0.1 (bundled), protocol 1` line.
class SdkCoreSource {
  /// Creates a source.
  const SdkCoreSource({
    required this.code,
    required this.version,
    required this.kind,
  });

  /// The UMD file, which defines `formbricksSdkCore.createSdkCore`.
  final String code;

  /// The version it was published as.
  final String version;

  /// `bundled`, or `test` for the conformance script and other fakes. The
  /// Loader (ENG-7745) adds `downloaded`.
  final String kind;
}

/// The copy shipped inside the SDK, `assets/sdk_core/mobile.umd.cjs`, with the
/// `{version, sha256}` it was published with in `mobile-build.json`. CI checks
/// the file against that hash (`tool/sdk_core/update_bundled_sdk_core.sh`).
Future<SdkCoreSource?> loadBundledSdkCore([AssetBundle? bundle]) async {
  const folder = 'packages/formbricks/assets/sdk_core';
  final assets = bundle ?? rootBundle;
  try {
    final build = jsonDecode(
      await assets.loadString('$folder/mobile-build.json', cache: false),
    );
    final version = build is Map ? build['version'] : null;
    if (version is! String) return null;
    return SdkCoreSource(
      code: await assets.loadString('$folder/mobile.umd.cjs', cache: false),
      version: version,
      kind: 'bundled',
    );
  } catch (_) {
    return null;
  }
}
