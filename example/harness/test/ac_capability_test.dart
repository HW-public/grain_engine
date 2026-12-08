// AC6: adding a capability is one registration line and zero core changes.
//
// Registry layer (runs now): `CapabilityRegistry.standard()` + one
// `register(...)` call yields a working `grain_now`-analogue import through
// `buildImports`; `host_runtime.dart` needs no edit for the new import.
//
// The capability below is deliberately a "new" one (`grain_host_name`) and
// not one of the six built-ins, mirroring the AC6 target: a third party adds
// a capability without touching the engine core.

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/src/capability/capability.dart';
import 'package:grain_engine/src/capability/registry.dart';
import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';
import 'package:grain_engine/src/native_bootstrap.dart';

import 'ac_echo_host.dart';
import 'ac_fixture.dart';

import 'native_guard.dart';

/// A brand-new capability; nothing in `host_runtime.dart` mentions it.
class _PluginNameCapability extends GrainCapability {
  const _PluginNameCapability();

  @override
  String get name => 'plugin_name';

  @override
  List<String> get importNames => const ['grain_host_name'];

  @override
  List<CapabilityImport> build(CapabilityHost host) => [
    CapabilityImport(
      name: 'grain_host_name',
      params: const [],
      invoke: (args) => [
        host.registerCompleted('{"value":"${host.pluginName}"}'),
      ],
    ),
  ];
}

void main() {
  test('AC6: one registration line wires a new capability', () {
    final host = AcEchoHost(pluginName: 'demo');
    final registry = CapabilityRegistry.standard()
      ..register(const _PluginNameCapability());

    expect(registry.resolve('plugin_name'), isNotNull);
    expect(registry.resolveImport('grain_host_name'), isNotNull);
    expect(registry.list(), contains('plugin_name'));

    final built = registry.buildImports({'grain.grain_host_name'}, host);
    expect(built.single.name, 'grain_host_name');
  });

  test('AC6: the new import is only linked when declared', () {
    final host = AcEchoHost();
    final registry = CapabilityRegistry.standard()
      ..register(const _PluginNameCapability());

    // A module that does not import it gets nothing.
    final built = registry.buildImports({'grain.grain_log'}, host);
    expect(built.map((b) => b.name), isNot(contains('grain_host_name')));

    // `grain_now` (the v1 target capability) is a built-in registration.
    final clockOnly = registry.buildImports({'grain.grain_now'}, host);
    expect(clockOnly.single.name, 'grain_now');
  });

  test('AC6: built-in grain_now capability is registered by standard()', () {
    expect(CapabilityRegistry.standard().resolve('clock'), isNotNull);
    expect(CapabilityRegistry.standard().resolveImport('grain_now'), isNotNull);
  });

  test(
    'AC6: a capability the guest imports but did not declare is not linked',
    () async {
      // Compile the probe (imports grain_http_request) and check its declared
      // imports; the registry can only wire what is both declared and present.
      await ensureBundledGrainWasmNative();
      final module = await compileWasmModule(acProbeWasm);
      final declared = module
          .getImports()
          .map((i) => '${i.module}.${i.name}')
          .toSet();
      expect(declared, contains('grain.grain_http_request'));

      final built = CapabilityRegistry.standard().buildImports(
        declared,
        AcEchoHost(),
      );
      expect(
        built.map((b) => b.name),
        contains('grain_http_request'),
        reason: 'declared http import must be wired by the registry',
      );
      // The event-wait bridge is core, not a capability: the registry must not
      // claim it (host_runtime links it directly).
      expect(built.map((b) => b.name), isNot(contains('grain_event_wait')));
    },
    timeout: const Timeout(Duration(seconds: 30)),
    skip: nativeSkipReason,
  );
}
