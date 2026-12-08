// Fuel refill across calls (v1 stage 1.4b follow-up).
//
// `perCallFuel` means "budget for one guest call", but the async branch of
// `_callWithCString` (search/detail/watch with `offMainIsolate` on, the
// default) never refilled it — a metered plugin got one call's budget for its
// whole lifetime and trapped on the second call.
//
// The test calibrates itself: a first run measures what one full
// search -> take_result round trip costs, then a fresh instance is given
// roughly that much and must survive two calls.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart' as api;
import 'package:grain_engine/src/native_bootstrap.dart'
    show ensureBundledGrainWasmNative;

import 'native_guard.dart';

/// ABI-conformant module whose `search` burns a fixed amount of fuel and
/// returns a completed `{}` result on the first poll.
const _burnWat = r'''
(module
  (memory (export "memory") 2)
  (data (i32.const 64) "{}")
  (func (export "search") (param i32) (result i32)
    (local $i i32)
    (block $done
      (loop $loop
        (br_if $done (i32.ge_u (local.get $i) (i32.const 40000)))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $loop)))
    (i32.const 1))
  (func (export "take_result") (param i32) (result i32) (i32.const 64))
  (func (export "last_error") (result i32) (i32.const 0))
  (func (export "alloc") (param i32) (result i32) (i32.const 1024))
  (func (export "dealloc") (param i32 i32))
  (func (export "free_result") (param i32)))
''';

void main() {
  late String wasmPath;

  setUpAll(() async {
    // Every test below is skipped without a native library, but a test-level
    // skip does not stop setUpAll — parseWatFormat needs grain_wasm loaded.
    if (nativeSkipReason != null) return;
    await ensureBundledGrainWasmNative();
    final bytes = await api.parseWatFormat(wat: _burnWat);
    final file = File('${Directory.systemTemp.path}/grain_refuel_$pid.wasm')
      ..writeAsBytesSync(bytes);
    wasmPath = file.path;
  });

  tearDownAll(() {
    if (nativeSkipReason != null) return;
    final file = File(wasmPath);
    if (file.existsSync()) file.deleteSync();
  });

  test(
    'one call costs about one perCallFuel budget',
    () async {
      final plugin = await GrainPlugin.instantiate(
        wasmPath,
        consumeFuel: true,
        perCallFuel: 50000000,
      );
      addTearDown(plugin.dispose);

      final fuel = plugin.instance.fuel()!;
      final before = fuel.fuelConsumed();
      expect(await plugin.callSearch('https://example.com/'), '{}');
      final delta = fuel.fuelConsumed() - before;

      expect(delta, greaterThan(0), reason: 'search must burn metered fuel');
      expect(
        delta,
        lessThan(50000000),
        reason: 'calibration assumed one call fits well under the probe budget',
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );

  test(
    'a second search call still has fuel',
    () async {
      // Calibrate the exact per-call cost with a generous budget first.
      final probe = await GrainPlugin.instantiate(
        wasmPath,
        consumeFuel: true,
        perCallFuel: 50000000,
      );
      final probeFuel = probe.instance.fuel()!;
      final before = probeFuel.fuelConsumed();
      expect(await probe.callSearch('https://example.com/'), '{}');
      final perCall = probeFuel.fuelConsumed() - before;
      probe.dispose();

      // One call's budget plus 10%: enough for one call, far too little for two.
      final plugin = await GrainPlugin.instantiate(
        wasmPath,
        consumeFuel: true,
        perCallFuel: perCall + perCall ~/ 10,
      );
      addTearDown(plugin.dispose);

      expect(await plugin.callSearch('https://a.test/'), '{}');
      expect(
        await plugin.callSearch('https://b.test/'),
        '{}',
        reason: 'perCallFuel must be refilled before each guest call',
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );
}
