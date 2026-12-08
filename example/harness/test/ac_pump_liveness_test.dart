// Async pump liveness (v1 stage 1.4b follow-up).
//
// The pump's "no host work registered" guard only counted *unsettled* host
// futures. A real plugin state machine can leave a host result completed but
// unconsumed between polls — it issues the call in one `take_result` poll and
// reads the response in the next, or its `event_wait` buffer was momentarily
// too small. In that window `_hostResults` holds a completed entry, the
// pending set is empty, and the old guard misfired as a deadlock:
//
//   PluginException: guest handle 1 pending but no host work registered
//
// This is a generic mechanism bug, not site-specific: ANY async host call
// whose completion lands while the guest is still computing tripped it.
//
// The fixtures below exercise both shapes through the async path
// (offMainIsolate default on):
//   1. host call issued from `take_result` (not `search`) — the real shape;
//   2. a completed-but-unconsumed result (event_wait cap too small).

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart' as api;
import 'package:grain_engine/src/native_bootstrap.dart'
    show ensureBundledGrainWasmNative;

import 'native_guard.dart';

const _guarded = 'no host work registered';

/// `search` returns pending; the FIRST `take_result` poll issues the HTTP
/// request, later polls drain it via event_wait. Mirrors a real async state
/// machine where the host call happens inside the poll, not the entry export.
const _issueInPollWat = r'''
(module
  (import "grain" "grain_http_request" (func $req (param i32 i32) (result i32)))
  (import "grain" "grain_event_wait" (func $wait (param i32 i32 i32) (result i32)))
  (memory (export "memory") 2)
  (global $h (mut i32) (i32.const 0))
  (global $issued (mut i32) (i32.const 0))
  (data (i32.const 256) "{\"url\":\"URLHERE\",\"method\":\"GET\"}")
  (data (i32.const 64) "{}")
  (func $len (result i32) (local $i i32)
    (block $done (loop $l
      (br_if $done (i32.eqz (i32.load8_u (i32.add (i32.const 256) (local.get $i)))))
      (local.set $i (i32.add (local.get $i) (i32.const 1)))
      (br $l)))
    (local.get $i))
  (func (export "search") (param i32) (result i32) (i32.const 1))
  (func (export "take_result") (param $hh i32) (result i32)
    (local $hs i32)
    (if (i32.eqz (global.get $issued))
      (then
        (global.set $h (call $req (i32.const 256) (call $len)))
        (global.set $issued (i32.const 1))))
    (local.set $hs (call $wait (global.get $h) (i32.const 64) (i32.const 4000)))
    (if (i32.gt_s (local.get $hs) (i32.const 0)) (then (return (i32.const 64))))
    (i32.const 0))
  (func (export "last_error") (result i32) (i32.const 0))
  (func (export "alloc") (param i32) (result i32) (i32.const 512))
  (func (export "dealloc") (param i32 i32))
  (func (export "free_result") (param i32)))
''';

/// Malformed request → host completes an abi envelope synchronously, but the
/// event_wait buffer (cap 8) is too small, so the guest never consumes it.
/// `_hostResults` then holds a completed entry with zero pending futures.
const _unconsumedWat = r'''
(module
  (import "grain" "grain_http_request" (func $req (param i32 i32) (result i32)))
  (import "grain" "grain_event_wait" (func $wait (param i32 i32 i32) (result i32)))
  (memory (export "memory") 2)
  (global $h (mut i32) (i32.const 0))
  (data (i32.const 256) "{\"url\":\"x\"")
  (func (export "search") (param i32) (result i32)
    (global.set $h (call $req (i32.const 256) (i32.const 11)))
    (i32.const 1))
  (func (export "take_result") (param $hh i32) (result i32)
    (local $hs i32)
    (local.set $hs (call $wait (global.get $h) (i32.const 64) (i32.const 8)))
    (if (i32.gt_s (local.get $hs) (i32.const 0)) (then (return (i32.const 64))))
    (i32.const 0))
  (func (export "last_error") (result i32) (i32.const 0))
  (func (export "alloc") (param i32) (result i32) (i32.const 512))
  (func (export "dealloc") (param i32 i32))
  (func (export "free_result") (param i32)))
''';

Future<void> _serve(HttpRequest r) async {
  r.response.write('{"status":200,"body":"ok","headers":{}}');
  await r.response.close();
}

Future<File> _writeWasm(String wat, String tag) async {
  final bytes = await api.parseWatFormat(wat: wat);
  final file = File('${Directory.systemTemp.path}/grain_pump_${tag}_$pid.wasm')
    ..writeAsBytesSync(bytes);
  addTearDown(() {
    if (file.existsSync()) file.deleteSync();
  });
  return file;
}

void main() {
  setUpAll(ensureBundledGrainWasmNative);

  test(
    'a host call issued inside take_result completes on the async pump',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen(_serve);
      addTearDown(() => server.close(force: true));

      final file = await _writeWasm(
        _issueInPollWat.replaceAll(
          'URLHERE',
          'http://127.0.0.1:${server.port}/',
        ),
        'issue',
      );
      final plugin = await GrainPlugin.instantiate(
        file.path,
        allowPrivateNetwork: true,
      );
      addTearDown(plugin.dispose);

      final raw = await plugin.callSearch(
        'http://127.0.0.1:${server.port}/',
        timeout: const Duration(seconds: 20),
      );
      expect((jsonDecode(raw) as Map)['status'], 200);
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );

  test(
    'a completed-but-unconsumed host result is not read as a deadlock',
    () async {
      final file = await _writeWasm(_unconsumedWat, 'unconsumed');
      final plugin = await GrainPlugin.instantiate(file.path);
      addTearDown(plugin.dispose);

      // The guest never consumes, so the pump should TIME OUT — a healthy
      // outcome — never fail immediately with the false deadlock guard.
      Object? caught;
      try {
        await plugin.callSearch('x', timeout: const Duration(seconds: 2));
      } catch (e) {
        caught = e;
      }
      expect(
        caught?.toString() ?? '',
        isNot(contains(_guarded)),
        reason: 'a completed-but-unconsumed result must not read as a deadlock',
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
    skip: nativeSkipReason,
  );
}
