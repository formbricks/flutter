import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/sdk_core/sdk_core_hash.dart';
import 'package:formbricks/src/sdk_core/sdk_core_source.dart';

/// Serves [files] by asset key.
class _Bundle extends CachingAssetBundle {
  _Bundle(this.files);

  final Map<String, String> files;

  @override
  Future<ByteData> load(String key) async {
    final file = files[key];
    if (file == null) throw StateError('No asset $key');
    return ByteData.sublistView(Uint8List.fromList(utf8.encode(file)));
  }
}

void main() {
  const folder = 'packages/formbricks/assets/sdk_core';

  test('loads the bundled copy with the version and hash it was published '
      'with', () async {
    final code = File('assets/sdk_core/mobile.umd.cjs').readAsStringSync();
    final build = File('assets/sdk_core/mobile-build.json').readAsStringSync();
    final source = await loadBundledSdkCore(
      _Bundle({
        '$folder/mobile.umd.cjs': code,
        '$folder/mobile-build.json': build,
      }),
    );

    expect(source!.kind, SdkCoreSourceKind.bundled);
    expect(source.code, code);
    expect(source.version, (jsonDecode(build) as Map)['version']);
    expect(source.sha256, sha256Hex(utf8.encode(code)));
  });

  test('is missing without its recorded hash or its file', () async {
    expect(
      await loadBundledSdkCore(
        _Bundle({
          '$folder/mobile.umd.cjs': '//',
          '$folder/mobile-build.json': '{"version": "0.0.1"}',
        }),
      ),
      isNull,
    );
    expect(
      await loadBundledSdkCore(
        _Bundle({
          '$folder/mobile-build.json':
              '{"version": "0.0.1", "sha256": "${'a' * 64}"}',
        }),
      ),
      isNull,
    );
  });

  test('reads a mobile-build.json that also names its source commit', () async {
    const code = '// core';
    final source = await loadBundledSdkCore(
      _Bundle({
        '$folder/mobile.umd.cjs': code,
        '$folder/mobile-build.json': jsonEncode({
          'version': '0.0.1',
          'sha256': sha256Hex(utf8.encode(code)),
          'commit': 'a' * 40,
        }),
      }),
    );
    expect(source?.version, '0.0.1');
  });
}
