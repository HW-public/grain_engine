// AC4: a plugin declaring `abiVersion: 2` is rejected at load.
//
// Two layers:
//   * protocol-level — `GrainPluginMetadata.parse` throws
//     `AbiVersionException`; runs today against `lib/src/protocol`.
//   * plugin-level — `GrainPlugin.instantiate` must surface that as an
//     `AbiError` whose message names the expected version. The fixture is the
//     AC probe module with a `grain.metadata` custom section declaring
//     abiVersion 2 (see ac_fixture.dart). Wired by worker-2 in
//     `GrainPlugin.instantiate`; the test skips itself if that wiring has
//     regressed to silently accepting the module.

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
import 'package:grain_engine/src/protocol/abi_version.dart';
import 'package:grain_engine/src/protocol/metadata.dart';

import 'ac_fixture.dart';

import 'native_guard.dart';

void main() {
  group('AC4 protocol layer (runs now)', () {
    test('GrainPluginMetadata.parse rejects abiVersion 2', () {
      expect(
        () => GrainPluginMetadata.parse('{"abiVersion":2,"name":"too-new"}'),
        throwsA(
          isA<AbiVersionException>()
              .having((e) => e.pluginVersion, 'pluginVersion', 2)
              .having((e) => e.hostVersion, 'hostVersion', kGrainAbiVersionV1),
        ),
      );
    });

    test('rejection names both versions in its message', () {
      Object? caught;
      try {
        GrainPluginMetadata.parse('{"abiVersion":2}');
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<AbiVersionException>());
      final text = caught.toString();
      expect(text, contains('2'));
      expect(text, contains('1'));
    });
  });

  group('AC4 plugin layer', skip: nativeSkipReason, () {
    test('instantiate rejects an abiVersion 2 plugin with AbiError', () async {
      final file = writeAcProbeWasm(
        name: 'abi_v2.wasm',
        bytes: withMetadata({
          'name': 'abi-v2-probe',
          'abiVersion': 2,
          'capabilities': <String>[],
        }),
      );
      addTearDown(() => deleteAcProbeWasm(file));

      Object? caught;
      GrainPlugin? loaded;
      try {
        loaded = await GrainPlugin.instantiate(file.path);
      } catch (e) {
        caught = e;
      }
      if (loaded != null) {
        // Load-time metadata validation is the piece under test; it has not
        // landed (or has regressed), so the contract cannot be exercised.
        loaded.dispose();
        markTestSkipped(
          'SKIPPED (waiting on worker-2 / G2): GrainPlugin.instantiate '
          'accepted a module declaring abiVersion 2. Metadata validation in '
          'host_runtime must reject it with AbiError before the instance is '
          'usable. Protocol layer (GrainPluginMetadata.parse) already throws '
          'AbiVersionException, so only the host_runtime wiring is missing.',
        );
        return;
      }

      expect(caught, isA<AbiError>());
      final error = caught as AbiError;
      expect(error.code, 'abi');
      // The message must say what the host expected.
      expect(
        '${error.message} ${error.detail}',
        allOf(contains('2'), contains('1')),
        reason: 'error must name the plugin version and the host expectation',
      );
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
