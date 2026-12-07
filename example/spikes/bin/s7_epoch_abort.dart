// Spike: does an epoch-deadline trap abort the process (like fuel) or come
// back as a typed Dart exception? Run from example/spikes:
//   /d/Flutter/.../dart run bin/s7_epoch_abort.dart
import 'dart:io';

import 'package:grain_engine/grain_engine.dart';

Future<void> main() async {
  final wasm = File(
    '${Directory.current.path}/../../pdk/rust/target/'
    'wasm32-unknown-unknown/release/panic_test.wasm',
  ).absolute.path;
  stdout.writeln('[s7] wasm: $wasm');

  final plugin = await GrainPlugin.instantiate(
    wasm,
    epochInterruption: true,
    epochTickMillis: 50,
  );
  plugin.setGuestCallBudget(const Duration(milliseconds: 200));
  final spin = plugin.export('spin');
  stdout.writeln('[s7] calling spin() with 200ms epoch budget ...');
  final sw = Stopwatch()..start();
  try {
    spin!([...const <Object?>[]]);
    stdout.writeln('[s7] UNEXPECTED: spin completed');
  } catch (e) {
    sw.stop();
    stdout.writeln('[s7] trapped after ${sw.elapsedMilliseconds} ms, ALIVE');
    stdout.writeln('[s7] type: ${e.runtimeType}');
    stdout.writeln('[s7] error: $e');
  }
  final fresh = await GrainPlugin.instantiate(wasm);
  stdout.writeln('[s7] fresh add(40,2)=${fresh.export('add')!([40, 2]).first}');
  stdout.writeln('[s7] DONE — no abort');
  plugin.dispose();
  fresh.dispose();
}
