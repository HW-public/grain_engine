import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/src/protocol/abi_version.dart';

void main() {
  test('missing abiVersion normalizes to 0 with a warning', () {
    final warnings = <String>[];
    expect(normalizeAbiVersion(null, onWarning: warnings.add), 0);
    expect(warnings.single, contains('abiVersion'));
  });

  test('int abiVersion passes through; non-int throws', () {
    expect(normalizeAbiVersion(1), 1);
    expect(() => normalizeAbiVersion('1'), throwsFormatException);
    expect(() => normalizeAbiVersion(true), throwsFormatException);
  });

  test('plugin version newer than host is rejected', () {
    expect(() => ensureAbiCompatible(2), throwsA(isA<AbiVersionException>()));
    expect(() => ensureAbiCompatible(1), returnsNormally);
    expect(() => ensureAbiCompatible(0), returnsNormally);
  });

  test('error message carries both versions', () {
    final e = AbiVersionException(pluginVersion: 2, hostVersion: 1);
    expect(e.toString(), contains('2'));
    expect(e.toString(), contains('1'));
  });
}
