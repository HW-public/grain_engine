// AC17 (v1 stage 2.6): the host prefers the per-task error export
// `last_error_for(handle)` over the global `last_error()` slot.
//
// The fixture has no global last_error at all and fails two handles with
// different errors, so a host that only knows `last_error()` cannot report
// anything; the per-task export must be used.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart' as api;
import 'package:grain_engine/src/native_bootstrap.dart'
    show ensureBundledGrainWasmNative;

import 'native_guard.dart';

const _wat = r'''
(module
  (memory (export "memory") 1)
  (data (i32.const 64) "{\"code\":\"plugin\",\"message\":\"task one failed\"}\00")
  (data (i32.const 192) "{\"code\":\"plugin\",\"message\":\"task two failed\"}\00")
  (func (export "alloc") (param i32) (result i32) i32.const 256)
  (func (export "dealloc") (param i32 i32))
  (func (export "take_result") (param i32) (result i32) i32.const 0)
  (func (export "free_result") (param i32))
  (func (export "last_error_for") (param $h i32) (result i32)
    local.get $h
    i32.const 1
    i32.eq
    if (result i32)
      i32.const 64
    else
      local.get $h
      i32.const 2
      i32.eq
      if (result i32)
        i32.const 192
      else
        i32.const 0
      end
    end)
  (func (export "search") (param i32) (result i32) i32.const 1)
)
''';

void main() {
  test(
    'AC17: pump reports the error belonging to the polled handle',
    () async {
      await ensureBundledGrainWasmNative();
      final bytes = await api.parseWatFormat(wat: _wat);
      final file = File('${Directory.systemTemp.path}/grain_ac17_$pid.wasm')
        ..writeAsBytesSync(bytes);
      GrainPlugin? plugin;
      try {
        plugin = await GrainPlugin.instantiate(file.path);

        final first = await _errorFor(plugin, 1);
        final second = await _errorFor(plugin, 2);
        expect(first?.message, contains('task one failed'));
        expect(second?.message, contains('task two failed'));
      } finally {
        plugin?.dispose();
        file.deleteSync();
      }
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );
}

/// `take_result` never resolves, so the pump goes straight to the error slot.
Future<GrainException?> _errorFor(GrainPlugin plugin, int handle) async {
  try {
    await plugin.pump(handle, timeout: const Duration(seconds: 2));
    return null;
  } on GrainException catch (e) {
    return e;
  }
}
