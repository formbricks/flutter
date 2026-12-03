import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:formbricks/src/sdk_core/sdk_core_hash.dart';

void main() {
  test('matches the published SHA-256 test vectors', () {
    expect(
      sha256Hex(const []),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(
      sha256Hex(utf8.encode('abc')),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    // Two blocks: the padding spills into a second one.
    expect(
      sha256Hex(
        utf8.encode('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
      ),
      '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
    );
  });

  test('matches the hash recorded for the bundled copy', () {
    const folder = 'assets/sdk_core';
    final build =
        jsonDecode(File('$folder/mobile-build.json').readAsStringSync())
            as Map<String, Object?>;
    expect(
      sha256Hex(File('$folder/mobile.umd.cjs').readAsBytesSync()),
      build['sha256'],
    );
  });
}
