// AC1/AC2/AC7 (v1 stage 1): epoch interruption actually stops a spinning guest
// by wall-clock time, the Dart isolate stays responsive, and a trapped instance
// can be disposed and a fresh one loaded without killing the process.
//
// Runs against the locally built native dll:
//   GRAIN_WASM_DART_DYNAMIC_LIBRARY=<repo>/native/runtime/target/debug/grain_wasm_dart.dll \
//   flutter test test/ac_epoch_test.dart
//
// Fixture: pdk/rust panic_test.wasm exposes `spin()` (infinite loop) and
// `add(a,b)`. Unlike the fuel path (which aborts the process, see
// fuel_spike_test.dart), epoch interruption is a normal wasm trap and is safe
// to exercise in-process.

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

final _wasmPath = File(
  '${Directory.current.path}/../../pdk/rust/target/wasm32-unknown-unknown/'
  'release/panic_test.wasm',
).absolute.path;

void main() {
  test('AC1: spinning guest is trapped near the epoch deadline', () async {
    final plugin = await GrainPlugin.instantiate(
      _wasmPath,
      epochInterruption: true,
      epochTickMillis: 50,
    );
    addTearDown(plugin.dispose);
    final spin = plugin.export('spin');
    expect(spin, isNotNull, reason: 'fixture must export spin()');

    final sw = Stopwatch()..start();
    // The deadline is set inside _guard before every call; the fixture spin
    // never returns, so the trap must fire. 30 s default budget is far too
    // long for a test — tighten it to 4 ticks (200 ms) for this call.
    plugin.setGuestCallBudget(const Duration(milliseconds: 200));
    expect(() => spin!([...const <Object?>[]]), throwsA(isA<SandboxError>()));
    sw.stop();
    // Coarse-grained: allow generous slack for CI noise.
    expect(sw.elapsed.inSeconds, lessThan(5));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('AC7: after an epoch trap a fresh instance loads and runs', () async {
    final wasm = _wasmPath;
    final trap = await GrainPlugin.instantiate(
      wasm,
      epochInterruption: true,
      epochTickMillis: 50,
    );
    trap.setGuestCallBudget(const Duration(milliseconds: 100));
    expect(
      () => trap.export('spin')!([...const <Object?>[]]),
      throwsA(isA<SandboxError>()),
    );

    // Process is still alive; a brand-new instance works.
    final fresh = await GrainPlugin.instantiate(wasm);
    final add = fresh.export('add');
    expect(add!([40, 2]).first, 42);
    fresh.dispose();
    trap.dispose();
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('AC2: event loop keeps ticking while the guest spins', () async {
    final plugin = await GrainPlugin.instantiate(
      _wasmPath,
      epochInterruption: true,
      epochTickMillis: 50,
    );
    addTearDown(plugin.dispose);
    plugin.setGuestCallBudget(const Duration(milliseconds: 300));

    var ticks = 0;
    final timer = Timer.periodic(
      const Duration(milliseconds: 10),
      (_) => ticks++,
    );
    try {
      plugin.export('spin')!([...const <Object?>[]]);
      fail('spin() should have trapped');
    } on GrainException {
      // expected
    } finally {
      timer.cancel();
    }
    // ~300 ms of guest spin with 10 ms timer; anything above a handful of
    // ticks proves the event loop was not wedged by the guest.
    expect(ticks, greaterThan(5));
  }, timeout: const Timeout(Duration(seconds: 30)));
}
