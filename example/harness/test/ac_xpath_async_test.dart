// AC: `grain_xpath_query` now parses + queries on a background isolate
// (Isolate.run) and answers through the async bridge, while the response
// shape stays exactly `{"results":[...]}` / `{"code":"abi",...}`.
//
// The xpath import is asynchronous now, so the guest must run off the main
// isolate (worker thread) for the future to complete: the probe is a
// `search` export that issues the query and drains it from `take_result`
// via `grain_event_wait` — the same shape ac_pump_liveness_test uses.
//
// Run single-shot against the locally built native dll:
//   GRAIN_WASM_DART_DYNAMIC_LIBRARY=<repo>/native/windows-x64/grain_wasm_dart.dll \
//   flutter test test/ac_xpath_async_test.dart

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
// ignore: implementation_imports
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart'
    show parseWatFormat;
import 'package:grain_engine/src/native_bootstrap.dart';

import 'ac_fixture.dart';
import 'native_guard.dart';

// Guest memory layout (2 pages = 128 KiB).
const _htmlPtr = 64;
const _xpathPtr = 1024;
const _outPtr = 2048;
const _outCap = 1024;

/// Builds a probe module whose `search` issues one `grain_xpath_query`
/// against the given html/xpath and whose `take_result` drains it.
String _probeWat(String html, String xpath) {
  final htmlLen = utf8.encode(html).length;
  final xpathLen = utf8.encode(xpath).length;
  final escapedHtml = html.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
  final escapedXpath = xpath.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
  return '''
(module
  (import "grain" "grain_xpath_query"
    (func \$xpath (param i32 i32 i32 i32) (result i32)))
  (import "grain" "grain_event_wait"
    (func \$wait (param i32 i32 i32) (result i32)))
  (memory (export "memory") 2)
  (global \$h (mut i32) (i32.const 0))
  (data (i32.const $_htmlPtr) "$escapedHtml")
  (data (i32.const $_xpathPtr) "$escapedXpath")
  (func (export "search") (param i32) (result i32)
    (global.set \$h
      (call \$xpath (i32.const $_htmlPtr) (i32.const $htmlLen)
                    (i32.const $_xpathPtr) (i32.const $xpathLen)))
    (i32.const 1))
  (func (export "take_result") (param \$hh i32) (result i32)
    (local \$n i32) (local \$end i32)
    (local.set \$n (call \$wait (global.get \$h)
                                (i32.const $_outPtr) (i32.const $_outCap)))
    (if (i32.gt_s (local.get \$n) (i32.const 0))
      (then
        (local.set \$end (i32.add (i32.const $_outPtr) (local.get \$n)))
        (i32.store8 (local.get \$end) (i32.const 0))
        (return (i32.const $_outPtr))))
    (i32.const 0))
  (func (export "last_error") (result i32) (i32.const 0))
  (func (export "alloc") (param i32) (result i32) (i32.const 8192))
  (func (export "dealloc") (param i32 i32))
  (func (export "free_result") (param i32)))
''';
}

void main() {
  setUpAll(ensureBundledGrainWasmNative);

  Future<GrainPlugin> loadProbe(String html, String xpath, String name) async {
    final raw = await parseWatFormat(wat: _probeWat(html, xpath));
    // 声明 xpath 能力：v1 插件未声明 = import 不链接（fail-closed）。
    final file = writeAcProbeWasm(
      name: name,
      bytes: withMetadata({
        'name': 'xpath-async-probe',
        'abiVersion': 1,
        'capabilities': ['xpath'],
      }, base: raw),
    );
    final plugin = await GrainPlugin.instantiate(file.path);
    addTearDown(plugin.dispose);
    addTearDown(() => deleteAcProbeWasm(file));
    return plugin;
  }

  test(
    'xpath_query parses off-main and returns the unchanged results shape',
    () async {
      final plugin = await loadProbe(
        '<html><body><p>alpha</p><p>beta</p><p>alpha</p></body></html>',
        '//p[text()="alpha"]',
        'ac_xpath_probe.wasm',
      );
      final raw = await plugin.callSearch(
        'x',
        timeout: const Duration(seconds: 20),
      );
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded.keys, contains('results'));
      expect(decoded['results'], ['alpha', 'alpha']);
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );

  test(
    'malformed xpath answers the unchanged abi envelope',
    () async {
      final plugin = await loadProbe(
        '<html><body><p>x</p></body></html>',
        '//p[unclosed',
        'ac_xpath_bad.wasm',
      );
      final raw = await plugin.callSearch(
        'x',
        timeout: const Duration(seconds: 20),
      );
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded['code'], 'abi');
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );

  test(
    'repeated queries keep working (result table is drained, K-15)',
    () async {
      final plugin = await loadProbe(
        '<html><body><p>t</p></body></html>',
        '//p',
        'ac_xpath_many.wasm',
      );
      for (var i = 0; i < 5; i++) {
        final raw = await plugin.callSearch(
          'x',
          timeout: const Duration(seconds: 20),
        );
        expect(jsonDecode(raw), {
          'results': ['t'],
        }, reason: 'iteration $i');
      }
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );
}
