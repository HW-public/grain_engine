// Spike s8: do the three doc imports (`grain_doc_open` / `grain_doc_extract` /
// `grain_doc_close`) actually link through CapabilityRegistry and answer with
// envelopes rather than "unknown import"?
//
// No shipped plugin declares the doc imports, so this builds a minimal module
// from WAT at runtime (grain_wasm's `parseWatFormat`, i.e. the `wat` crate).
// The guest-side probe functions call each import and then `grain_event_wait`
// to pull the host response back into linear memory, so every assertion is on
// the real host envelope.
//
// Run from example/spikes:
//   /d/Flutter/flutter_windows_3.50.1-stable/bin/dart run bin/s8_doc_caps.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:grain_engine/grain_engine.dart';
// ignore: implementation_imports
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart'
    show parseWatFormat;
// ignore: implementation_imports
import 'package:grain_engine/src/native_bootstrap.dart'
    show ensureBundledGrainWasmNative;

/// Minimal guest: imports the three doc capabilities plus event_wait, exports
/// the four ABI exports the loader demands, and exposes probe functions that
/// run one import + event_wait per call.
const _wat = '''
(module
  (import "grain" "grain_doc_open" (func \$doc_open (param i32 i32) (result i32)))
  (import "grain" "grain_doc_extract" (func \$doc_extract (param i32 i32 i32) (result i32)))
  (import "grain" "grain_doc_close" (func \$doc_close (param i32) (result i32)))
  (import "grain" "grain_event_wait" (func \$event_wait (param i32 i32 i32) (result i32)))
  (memory (export "memory") 1)
  (func (export "alloc") (param i32) (result i32) i32.const 16)
  (func (export "dealloc") (param i32 i32))
  (func (export "take_result") (param i32) (result i32) i32.const 0)
  (func (export "free_result") (param i32))
  (func (export "probe_open") (param \$ptr i32) (param \$len i32) (result i32)
    local.get \$ptr
    local.get \$len
    call \$doc_open)
  (func (export "probe_extract")
    (param \$doc i32) (param \$ptr i32) (param \$len i32)
    (param \$buf i32) (param \$cap i32) (result i32)
    local.get \$doc
    local.get \$ptr
    local.get \$len
    call \$doc_extract
    local.get \$buf
    local.get \$cap
    call \$event_wait)
  (func (export "probe_close") (param \$buf i32) (param \$cap i32) (result i32)
    (local \$h i32)
    i32.const 999
    call \$doc_close
    local.set \$h
    local.get \$h
    local.get \$buf
    local.get \$cap
    call \$event_wait)
)
''';

const _bufPtr = 2048;
const _bufCap = 1024;
const _reqPtr = 1024;

void _fail(String message) {
  stderr.writeln('[s8] FAIL: $message');
  exit(1);
}

/// event_wait 返回的是实际写入字节数，按它截取（缓冲区里可能残留上次的响应）。
String _readN(Uint8List view, int ptr, int len) =>
    utf8.decode(view.sublist(ptr, ptr + len));

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('grain_s8_');
  final wasmPath = '${tmp.path}/doc_caps_probe.wasm';
  try {
    await run(wasmPath);
  } finally {
    tmp.deleteSync(recursive: true);
  }
}

Future<void> run(String wasmPath) async {
  // Bootstrap is async and needed before parseWatFormat; instantiate repeats it
  // internally (idempotent).
  await ensureBundledGrainWasmNative();
  final bytes = await parseWatFormat(wat: _wat);
  File(wasmPath).writeAsBytesSync(bytes);
  stdout.writeln('[s8] built ${bytes.length}-byte module from WAT');

  final plugin = await GrainPlugin.instantiate(wasmPath);
  try {
    for (final fn in ['probe_open', 'probe_extract', 'probe_close']) {
      if (plugin.instance.getFunction(fn) == null) {
        _fail('missing probe export $fn');
      }
    }

    // 1) doc_extract on a docId this plugin never opened: the host answers
    //    synchronously with an `abi` envelope. Link + host path both proven.
    final extract = plugin.instance.getFunction('probe_extract')!;
    final req = utf8.encode('{}');
    plugin.memory.view.setRange(_reqPtr, _reqPtr + req.length, req);
    final nExtract =
        (extract([12345, _reqPtr, req.length, _bufPtr, _bufCap]).first as num)
            .toInt();
    if (nExtract <= 0) _fail('doc_extract wrote $nExtract bytes (expected >0)');
    final extractJson = _readN(plugin.memory.view, _bufPtr, nExtract);
    // 按实际写入长度截取，避免读到缓冲区残留。
    stdout.writeln('[s8] doc_extract -> $extractJson');
    if (!extractJson.contains('docId 12345 not opened')) {
      _fail('doc_extract returned unexpected envelope');
    }

    // 2) doc_close on an unowned docId: same synchronous `abi` envelope.
    final close = plugin.instance.getFunction('probe_close')!;
    final nClose = (close([_bufPtr, _bufCap]).first as num).toInt();
    if (nClose <= 0) _fail('doc_close wrote $nClose bytes (expected >0)');
    final closeJson = _readN(plugin.memory.view, _bufPtr, nClose);
    stdout.writeln('[s8] doc_close -> $closeJson');
    if (!closeJson.contains('docId 999 not opened')) {
      _fail('doc_close returned unexpected envelope');
    }

    // 3) doc_open is async (DocWorker). Its handle proves the import linked
    //    and the host registered a pending result; the response lands later.
    final open = plugin.instance.getFunction('probe_open')!;
    final html = utf8.encode('<html><body><p>hi</p></body></html>');
    plugin.memory.view.setRange(_reqPtr, _reqPtr + html.length, html);
    final handle = (open([_reqPtr, html.length]).first as num).toInt();
    if (handle <= 0) _fail('doc_open returned handle $handle (expected >0)');
    stdout.writeln(
      '[s8] doc_open -> host handle 0x${handle.toRadixString(16)}',
    );
  } finally {
    plugin.dispose();
  }
  stdout.writeln('[s8] PASS: all three doc imports linked and responded');
  // The DocWorker isolate is a process-wide singleton and keeps the VM alive;
  // this is a one-shot spike, so exit explicitly once the assertions passed.
  exit(0);
}
