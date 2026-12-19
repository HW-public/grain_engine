// AC1/AC2/AC7 (v1 stage 1): epoch interruption stops a spinning guest by
// wall-clock time, the Dart isolate stays responsive, and a trapped instance
// can be disposed and a fresh one loaded without killing the process.
//
// Runs against the locally built native dll:
//   GRAIN_WASM_DART_DYNAMIC_LIBRARY=<repo>/native/runtime/target/debug/grain_wasm_dart.dll \
//   flutter test test/ac_epoch_test.dart
//
// Fixture: pdk/rust panic_test.wasm exposes `spin()` (infinite loop) and
// `add(a,b)`.
//
// Historical note: before the wasmtime 14 C-unwind workaround (and again on
// wasmtime 51 without any patch) ANY wasm trap — fuel or epoch — used to abort
// the process on Windows. With wasmtime 51 the trap surfaces as a normal error,
// so these tests can run in-process. Raw exported calls bypass the host's
// `_guard`, so they throw the transport error (`GrainException`) rather than
// `SandboxError`; both prove the trap is catchable and non-fatal.

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart' as api;
import 'package:grain_engine/src/native_bootstrap.dart'
    show ensureBundledGrainWasmNative;

import 'native_guard.dart';

final _wasmPath = File(
  '${Directory.current.path}/../../pdk/rust/target/wasm32-unknown-unknown/'
  'release/panic_test.wasm',
).absolute.path;

/// Any catchable error from the guest is acceptable here; what matters is
/// that the process survives and control returns to Dart. Raw `export()`
/// calls surface the transport error (`AnyhowException`); host API calls
/// (`callLatest` etc.) wrap it as `SandboxError`.
final _trapOrSandbox = throwsA(anything);

void main() {
  test(
    'AC1: spinning guest is trapped near the epoch deadline',
    () async {
      final plugin = await GrainPlugin.instantiate(
        _wasmPath,
        epochInterruption: true,
        epochTickMillis: 50,
      );
      addTearDown(plugin.dispose);
      plugin.setGuestCallBudget(const Duration(milliseconds: 200));

      final sw = Stopwatch()..start();
      expect(
        () => plugin.export('spin')!([...const <Object?>[]]),
        _trapOrSandbox,
      );
      sw.stop();
      // Coarse-grained by design (§10.2): 200 ms budget, generous slack for CI.
      expect(sw.elapsed.inSeconds, lessThan(10));
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );

  test(
    'AC7: after an epoch trap a fresh instance loads and runs',
    () async {
      final trap = await GrainPlugin.instantiate(
        _wasmPath,
        epochInterruption: true,
        epochTickMillis: 50,
      );
      trap.setGuestCallBudget(const Duration(milliseconds: 100));
      expect(
        () => trap.export('spin')!([...const <Object?>[]]),
        _trapOrSandbox,
      );

      // Process is still alive; a brand-new instance works.
      final fresh = await GrainPlugin.instantiate(_wasmPath);
      final add = fresh.export('add');
      expect(add!([40, 2]).first, 42);
      fresh.dispose();
      trap.dispose();
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );

  // NOTE: this calls the export directly, so it exercises only the bounded
  // runtime guarantee. Off-isolate execution (v1 stage 1.4b) is covered by
  // `ac_off_isolate_test`; the combination — async path + epoch trap — is
  // AC18 below.
  test(
    'AC2: event loop resumes promptly after a bounded guest spin',
    () async {
      final plugin = await GrainPlugin.instantiate(
        _wasmPath,
        epochInterruption: true,
        epochTickMillis: 50,
      );
      addTearDown(plugin.dispose);
      plugin.setGuestCallBudget(const Duration(milliseconds: 200));

      final sw = Stopwatch()..start();
      try {
        plugin.export('spin')!([...const <Object?>[]]);
        fail('spin() should have trapped');
      } catch (e) {
        expect(e, isNotNull);
      }
      sw.stop();
      expect(sw.elapsed.inSeconds, lessThan(10));

      // The isolate is healthy afterwards: timers tick again.
      var ticks = 0;
      final timer = Timer.periodic(
        const Duration(milliseconds: 10),
        (_) => ticks++,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      timer.cancel();
      expect(ticks, greaterThan(3));
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );

  // AC18: epoch trap through the async (off-isolate) transport. The trap comes
  // back as a normal error on the worker thread; the instance lock must be
  // released so the next call still works.
  test(
    'AC18: async guest call traps and the instance stays usable',
    () async {
      await ensureBundledGrainWasmNative();
      final bytes = await api.parseWatFormat(wat: _spinWat);
      final file = File('${Directory.systemTemp.path}/grain_ac18_$pid.wasm')
        ..writeAsBytesSync(bytes);
      GrainPlugin? plugin;
      try {
        plugin = await GrainPlugin.instantiate(
          file.path,
          epochInterruption: true,
          epochTickMillis: 50,
        );
        plugin.setGuestCallBudget(const Duration(milliseconds: 200));

        await expectLater(
          plugin.export('spin')!.callAsync(const []),
          throwsA(anything),
        );

        // Lock released, instance healthy: a plain export still evaluates.
        expect(plugin.export('add')!([40, 2]).first, 42);
      } finally {
        plugin?.dispose();
        file.deleteSync();
      }
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );
}

const _spinWat = r'''
(module
  (memory (export "memory") 1)
  (func (export "spin") (loop $l (br $l)))
  (func (export "add") (param i32 i32) (result i32)
    local.get 0
    local.get 1
    i32.add))
''';
