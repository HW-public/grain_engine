// AC15/AC16 (v1 stage 1.4b): guest CPU work runs off the Dart isolate.
//
// A finite busy-loop export (`work`) is invoked through the async path while
// a 10 ms Dart timer ticks. If the guest blocked the isolate, ticks would
// stall until the call returned; with the frb thread-pool transport they keep
// firing. Also verifies a second call works afterwards (no lock/deadlock).
//
//   GRAIN_WASM_DART_DYNAMIC_LIBRARY=<repo>/native/windows-x64/grain_wasm_dart.dll \
//   flutter test test/ac_off_isolate_test.dart

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
import 'package:grain_engine/src/native_bootstrap.dart'
    show ensureBundledGrainWasmNative;
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart' as api;

import 'native_guard.dart';

const _wat = r'''
(module
  (memory (export "memory") 1)
  (func (export "work") (local $i i32)
    (local.set $i (i32.const 2000000000))
    (loop $l
      (local.set $i (i32.sub (local.get $i) (i32.const 1)))
      (br_if $l (local.get $i)))))
''';

void main() {
  test(
    'AC15: isolate stays responsive during guest CPU work',
    () async {
      await ensureBundledGrainWasmNative();
      final bytes = await api.parseWatFormat(wat: _wat);
      final file = File('${Directory.systemTemp.path}/grain_ac15_$pid.wasm')
        ..writeAsBytesSync(bytes);
      GrainPlugin? plugin;
      try {
        plugin = await GrainPlugin.instantiate(file.path);
        final work = plugin.export('work');
        expect(work, isNotNull);

        var ticks = 0;
        var maxGapUs = 0;
        var lastTick = DateTime.now().microsecondsSinceEpoch;
        final timer = Timer.periodic(const Duration(milliseconds: 10), (_) {
          final now = DateTime.now().microsecondsSinceEpoch;
          final gap = now - lastTick;
          if (gap > maxGapUs) maxGapUs = gap;
          lastTick = now;
          ticks++;
        });
        final sw = Stopwatch()..start();
        try {
          await work!.callAsync(const []);
        } finally {
          sw.stop();
          timer.cancel();
        }

        // ignore: avoid_print
        print(
          '[AC15] guest work ${sw.elapsedMilliseconds} ms, '
          'ticks=$ticks, max timer gap=${maxGapUs ~/ 1000} ms',
        );
        expect(
          sw.elapsedMilliseconds,
          greaterThan(150),
          reason: 'fixture should actually burn some CPU',
        );
        // A blocked isolate would stall the timer for roughly the whole guest
        // call (>150 ms). Off-isolate execution keeps the gap near 10-30 ms.
        expect(
          maxGapUs,
          lessThan(100000),
          reason: 'Dart event loop must not stall during guest execution',
        );

        // AC16: a second call after the first proves no lingering lock/deadlock.
        await work.callAsync(const []);
      } finally {
        plugin?.dispose();
        file.deleteSync();
      }
    },
    timeout: const Timeout(Duration(seconds: 90)),
    skip: nativeSkipReason,
  );
}
