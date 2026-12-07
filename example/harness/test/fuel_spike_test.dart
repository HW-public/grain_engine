// Spike: re-confirm the fuel-exhaustion verdict of
// docs/design/engine-v1-redesign.md §19 under `flutter test` on Windows with
// the bundled native/windows-x64/grain_wasm_dart.dll.
//
// VERDICT (2026-12-07, re-run): fuel exhaustion ABORTS the process.
//   `spin()` + fuel 100000 →
//     thread '<unnamed>' panicked at panicking.rs:225:
//     panic in a function that cannot unwind → "aborting." → exit 127
//   Same in a plain `dart run` process (example/spikes/bin/s5_fuel_abort.dart),
//   so this is the cdylib's forced panic=abort, not a flutter_test artifact.
//   Root cause per §19.2: crate-type = ["staticlib", "cdylib"] forbids
//   unwinding across the C ABI, so any internal panic! aborts.
//
// Therefore the verdict test CANNOT run in-process: it would kill the runner.
// It is skipped here; the reproducible evidence is s5_fuel_abort.dart.
//
// Run: cd example/harness && flutter test test/fuel_spike_test.dart
// Fixture: pdk/rust panic_test.wasm (spin/panic/add exports), prebuilt at
// pdk/rust/target/wasm32-unknown-unknown/release/panic_test.wasm.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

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
  });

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
  });

  // Deliberately skipped: this scenario aborts the process (see file header).
  // Reproduce out-of-process with example/spikes/bin/s5_fuel_abort.dart.
  test(
    'VERDICT: spin() + fuel exhaustion aborts the process',
    () async {
      fail('unreachable: skipped — see s5_fuel_abort.dart for the evidence');
    },
    skip:
        'fuel exhaustion aborts (cdylib panic=abort); '
        'run example/spikes/bin/s5_fuel_abort.dart for evidence',
  );
}
