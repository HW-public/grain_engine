// Spike: re-confirm the fuel-exhaustion verdict of
// docs/design/engine-v1-redesign.md §19 under `flutter test` on Windows with
// the bundled native/windows-x64/grain_wasm_dart.dll.
//
// VERDICT (corrected 2026-12-07): fuel exhaustion is a CATCHABLE trap.
//   Historical: with stock wasmtime 14 the same call aborted the process with
//   "panic in a function that cannot unwind". Root cause was NOT panic=abort
//   but wasmtime 14's `extern "C"` libcall impls on Windows: the SEH unwind
//   raised by `longjmp` crossed a nounwind frame and modern rustc aborted.
//   wasmtime 51 returns traps as normal errors without any vendor patch
//   (the old `vendor/wasmtime-runtime` patch was removed at the upgrade).
//   Repro both ways with example/spikes/bin/s5_fuel_abort.dart.
//
// Run: cd example/harness && flutter test test/fuel_spike_test.dart
// Fixture: pdk/rust panic_test.wasm (spin/panic/add exports), prebuilt at
// pdk/rust/target/wasm32-unknown-unknown/release/panic_test.wasm.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

import 'native_guard.dart';

final _wasmPath = File(
  '${Directory.current.path}/../../pdk/rust/target/wasm32-unknown-unknown/'
  'release/panic_test.wasm',
).absolute.path;

void main() {
  test('control: add(1,2) returns [3]', () async {
    final plugin = await GrainPlugin.instantiate(_wasmPath);
    addTearDown(plugin.dispose);
    final add = plugin.export('add');
    expect(add, isNotNull);
    expect(add!([1, 2]).first, 3);
  }, skip: nativeSkipReason);

  test('panic() surfaces as a catchable error, process alive', () async {
    final plugin = await GrainPlugin.instantiate(_wasmPath);
    addTearDown(plugin.dispose);
    final panic = plugin.export('panic');
    expect(panic, isNotNull);
    Object? caught;
    try {
      panic!([]);
    } catch (e) {
      caught = e;
    }
    expect(caught, isNotNull, reason: 'wasm unreachable must throw');
    // ignore: avoid_print
    print('[spike] panic() threw: $caught');
  }, skip: nativeSkipReason);

  // VERDICT (corrected 2026-12-07; stock again on wasmtime 51 since 2026-12-19):
  // fuel exhaustion is a normal catchable trap, NOT an abort. The earlier
  // "aborts the process" verdict was the wasmtime 14 `extern "C"` libcall bug
  // on Windows (SEH unwind crossing a nounwind frame); wasmtime 51 now returns
  // it as a normal error without a vendor patch.
  test(
    'VERDICT: spin() + fuel exhaustion is a catchable trap',
    () async {
      final plugin = await GrainPlugin.instantiate(
        _wasmPath,
        consumeFuel: true,
        fuelAmount: 100000,
      );
      addTearDown(plugin.dispose);
      final spin = plugin.export('spin');
      expect(spin, isNotNull);
      final sw = Stopwatch()..start();
      Object? caught;
      try {
        spin!([...const <Object?>[]]);
      } catch (e) {
        caught = e;
      }
      sw.stop();
      expect(caught, isNotNull, reason: 'fuel exhaustion must trap');
      expect(sw.elapsed.inSeconds, lessThan(10));
      // Process is alive: a fresh instance works.
      final fresh = await GrainPlugin.instantiate(_wasmPath);
      expect(fresh.export('add')!([40, 2]).first, 42);
      fresh.dispose();
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );
}
