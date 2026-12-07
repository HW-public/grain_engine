// Spike: fuel-exhaustion behavior in a PLAIN Dart process (no flutter_test),
// same DLL and same call path as the harness app. Companion to
// example/harness/test/fuel_spike_test.dart, which aborts under flutter test.
//
// Run from example/spikes:
//   /d/Flutter/flutter_windows_3.50.1-stable/bin/dart run bin/s5_fuel_abort.dart
//
// If the process aborts, the shell prints the Rust panic and the exit code
// is a crash code; if fuel exhaustion is a typed trap, we print and exit 0.

import 'dart:io';

import 'package:grain_engine/grain_engine.dart';

Future<void> main() async {
  final wasm = File(
    '${Directory.current.path}/../../pdk/rust/target/'
    'wasm32-unknown-unknown/release/panic_test.wasm',
  ).absolute.path;
  stdout.writeln('[s5] wasm: $wasm');

  final plugin = await GrainPlugin.instantiate(
    wasm,
    consumeFuel: true,
    fuelAmount: 100000,
  );
  final spin = plugin.export('spin');
  if (spin == null) {
    stdout.writeln('[s5] no spin export');
    exit(2);
  }

  stdout.writeln('[s5] calling spin() with 100000 fuel ...');
  final sw = Stopwatch()..start();
  try {
    spin([]);
    stdout.writeln('[s5] UNEXPECTED: spin completed');
  } catch (e) {
    sw.stop();
    stdout.writeln(
      '[s5] trapped after ${sw.elapsedMilliseconds} ms, process ALIVE',
    );
    stdout.writeln('[s5] type: ${e.runtimeType}');
    stdout.writeln('[s5] error: $e');
  }

  final fresh = await GrainPlugin.instantiate(wasm);
  final add = fresh.export('add');
  stdout.writeln('[s5] fresh instance add(40,2)=${add!([40, 2]).first}');
  stdout.writeln('[s5] DONE — no abort');
  plugin.dispose();
  fresh.dispose();
}
