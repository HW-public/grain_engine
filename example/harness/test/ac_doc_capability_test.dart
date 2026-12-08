// AC: the three doc capabilities (`grain_doc_open` / `grain_doc_extract` /
// `grain_doc_close`) link through CapabilityRegistry at plugin level and
// answer with typed `abi` envelopes instead of "unknown import".
//
// No shipped plugin declares the doc imports, so the module is built from WAT
// at runtime (grain_wasm's `parseWatFormat`); formalizes the s8 spike into a
// regression test. The guest-side probe functions call each import and then
// `grain_event_wait` to pull the host response back into linear memory, so
// every assertion is on the real host envelope.
//
// Run single-shot against the locally built native dll:
//   GRAIN_WASM_DART_DYNAMIC_LIBRARY=<repo>/native/windows-x64/grain_wasm_dart.dll \
//   flutter test test/ac_doc_capability_test.dart

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
// ignore: implementation_imports
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart'
    show parseWatFormat;
import 'package:grain_engine/src/native_bootstrap.dart';

import 'ac_fixture.dart';

import 'native_guard.dart';

const _bufPtr = 2048;
const _bufCap = 1024;
const _reqPtr = 1024;

void main() {
  tearDownAll(() async {
    // Give in-flight dispose releases a moment to land before the worker goes
    // down: a pending close after shutdown only logs an error (benign), but
    // the noise would obscure real failures.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    // The DocWorker isolate is a process-wide singleton; without shutdown it
    // keeps the flutter test process alive after the last test.
    await DocWorker.instance.shutdown();
  });

  test(
    'doc_* imports link and answer with typed abi envelopes',
    () async {
      await ensureBundledGrainWasmNative();
      final bytes = await parseWatFormat(wat: acDocProbeWat);
      final file = writeAcProbeWasm(name: 'ac_doc_probe.wasm', bytes: bytes);
      addTearDown(() => deleteAcProbeWasm(file));

      final plugin = await GrainPlugin.instantiate(file.path);
      addTearDown(plugin.dispose);

      for (final fn in ['probe_open', 'probe_extract', 'probe_close']) {
        expect(plugin.instance.getFunction(fn), isNotNull, reason: fn);
      }

      final view = plugin.memory.view;
      String readN(int len) =>
          utf8.decode(view.sublist(_bufPtr, _bufPtr + len));

      // 1) doc_extract on a docId this plugin never opened: the host answers
      //    with a typed `abi` envelope. Link + host path both proven.
      final extract = plugin.instance.getFunction('probe_extract')!;
      final req = utf8.encode('{}');
      view.setRange(_reqPtr, _reqPtr + req.length, req);
      final nExtract =
          (extract([12345, _reqPtr, req.length, _bufPtr, _bufCap]).first as num)
              .toInt();
      expect(nExtract, greaterThan(0));
      final extractJson = readN(nExtract);
      // ignore: avoid_print
      print('[doc] doc_extract -> $extractJson');
      final extractEnv = jsonDecode(extractJson) as Map<String, dynamic>;
      expect(extractEnv['code'], 'abi');
      expect(extractEnv['message'], contains('docId 12345 not opened'));

      // 2) doc_close on an unowned docId: same typed `abi` envelope.
      final close = plugin.instance.getFunction('probe_close')!;
      final nClose = (close([_bufPtr, _bufCap]).first as num).toInt();
      expect(nClose, greaterThan(0));
      final closeJson = readN(nClose);
      // ignore: avoid_print
      print('[doc] doc_close -> $closeJson');
      final closeEnv = jsonDecode(closeJson) as Map<String, dynamic>;
      expect(closeEnv['code'], 'abi');
      expect(closeEnv['message'], contains('docId 999 not opened'));

      // 3) doc_open is async (DocWorker): a live host handle proves the import
      //    linked and the host registered a pending result.
      final open = plugin.instance.getFunction('probe_open')!;
      final html = utf8.encode('<html><body><p>hi</p></body></html>');
      view.setRange(_reqPtr, _reqPtr + html.length, html);
      final handle = (open([_reqPtr, html.length]).first as num).toInt();
      expect(
        handle,
        greaterThan(0),
        reason: 'doc_open must return a live host handle',
      );
      // ignore: avoid_print
      print('[doc] doc_open -> host handle 0x${handle.toRadixString(16)}');
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );
}
