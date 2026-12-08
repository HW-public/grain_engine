// Shared fixture for the AC4/AC5/AC9 acceptance tests.
//
// `acProbeWasm` is a 963-byte Rust-authored module built once with:
//
//   rustc --target wasm32-unknown-unknown --crate-type=cdylib -O \
//         -C strip=symbols -o ac_probe.wasm ac_probe.rs
//
// Source (reproducible, also below as `acProbeSource`) exports:
//   search(url_ptr) -> i32   issues grain_http_request for the guest buffer at
//                            url_ptr, returns guest handle 0; take_result polls.
//   latest(page) -> i32      grows linear memory until the host refuses, then
//                            traps (`unreachable`) — AC9.
//   alloc/dealloc/take_result/free_result/last_error: ABI-conformant stubs.
//
// The bytes are embedded so the tests need no wasm toolchain. A module's
// custom sections are simply appended after the standard ones, so
// [withMetadata] wraps it under `grain.metadata` for the AC4 load-time test.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Rust source of the fixture; kept next to the bytes so it can be rebuilt.
const String acProbeSource = r'''
#![no_std]

#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    core::arch::wasm32::unreachable()
}

#[link(wasm_import_module = "grain")]
extern "C" {
    fn grain_http_request(req_ptr: i32, req_len: i32) -> i32;
    fn grain_event_wait(handle: i32, buf_ptr: i32, buf_cap: i32) -> i32;
}

const REQ_CAP: usize = 768;
const OUT_CAP: usize = 4096;

static mut REQ: [u8; REQ_CAP] = [0; REQ_CAP];
static mut OUT: [u8; OUT_CAP] = [0; OUT_CAP];
static mut HANDLE: i32 = 0;
static mut FILLED: i32 = 0;
static mut ALLOC_BUF: [u8; 4096] = [0; 4096];

unsafe fn req_buf() -> *mut u8 {
    core::ptr::addr_of_mut!(REQ) as *mut u8
}

unsafe fn out_buf() -> *mut u8 {
    core::ptr::addr_of_mut!(OUT) as *mut u8
}

/// Copy `src` at OUT[0..], tracking the cursor; used to assemble fixed JSON
/// fragments without pulling in formatting machinery.
unsafe fn put(out: *mut u8, at: &mut usize, src: &[u8]) {
    let mut i = 0;
    while i < src.len() && *at < OUT_CAP {
        *out.add(*at) = src[i];
        *at += 1;
        i += 1;
    }
}

unsafe fn finish(out: *mut u8, at: usize) -> i32 {
    if at < OUT_CAP {
        *out.add(at) = 0;
    }
    FILLED = 1;
    out as i32
}

unsafe fn poll() -> i32 {
    let out = out_buf();
    if FILLED != 0 {
        return out as i32;
    }
    let r = grain_event_wait(HANDLE, out as i32, (OUT_CAP - 1) as i32);
    if r > 0 {
        // Host wrote `r` bytes; terminate for the host's C-string reader.
        *out.add(r as usize) = 0;
        FILLED = 1;
        return out as i32;
    }
    if r == -2 {
        let mut at = 0usize;
        put(out, &mut at, b"{\"code\":\"abi\",\"message\":\"unknown http handle\"}");
        return finish(out, at);
    }
    0
}

#[no_mangle]
pub extern "C" fn search(url_ptr: i32) -> i32 {
    unsafe {
        let req = req_buf();
        let prefix = b"{\"url\":\"";
        let suffix = b"\",\"method\":\"GET\"}";
        let mut n = 0usize;
        let mut i = 0usize;
        while i < prefix.len() {
            req.add(n).write(prefix[i]);
            n += 1;
            i += 1;
        }
        let mut p = url_ptr as *const u8;
        while *p != 0 && n < REQ_CAP - suffix.len() - 1 {
            req.add(n).write(*p);
            n += 1;
            p = p.add(1);
        }
        let mut s = 0usize;
        while s < suffix.len() {
            req.add(n).write(suffix[s]);
            n += 1;
            s += 1;
        }
        req.add(n).write(0);
        FILLED = 0;
        HANDLE = grain_http_request(req as i32, n as i32);
        // First poll is best-effort: the request is almost always still
        // pending here, so the host pump awaits and take_result retries.
        let _ = poll();
        0
    }
}

#[no_mangle]
pub extern "C" fn latest(page: i32) -> i32 {
    let _ = page;
    loop {
        let prev = core::arch::wasm32::memory_grow(0, 1);
        if prev == usize::MAX {
            core::arch::wasm32::unreachable();
        }
    }
}

#[no_mangle]
pub extern "C" fn take_result(handle: i32) -> i32 {
    // The host always pumps the handle `search` returned (0). A different
    // handle means the host called with a stale id; report unknown.
    if handle != 0 {
        return -2;
    }
    unsafe { poll() }
}

#[no_mangle]
pub extern "C" fn alloc(len: i32) -> i32 {
    // One bump region, never freed: the host writes at most a URL plus NUL.
    let _ = len;
    unsafe { core::ptr::addr_of_mut!(ALLOC_BUF) as i32 }
}

/// Present so `pump` can distinguish "pending" from a terminal guest error;
/// this fixture never sets a guest-side error.
#[no_mangle]
pub extern "C" fn last_error() -> i32 {
    0
}

#[no_mangle]
pub extern "C" fn dealloc(ptr: i32, len: i32) {
    let _ = (ptr, len);
}

#[no_mangle]
pub extern "C" fn free_result(ptr: i32) {
    let _ = ptr;
    unsafe {
        FILLED = 0;
    }
}
''';

const String _acProbeBase64 =
    'AGFzbQEAAAABIAZgAn9/AX9gA39/fwF/YAF/AX9gAn9/AGABfwBgAAF/AjUCBWdyYWluEmdyYWluX2h0dHBf'
    'cmVxdWVzdAAABWdyYWluEGdyYWluX2V2ZW50X3dhaXQAAQMIBwIDBAUCAgIFAwEAEQdXCAZtZW1vcnkCAAVh'
    'bGxvYwACB2RlYWxsb2MAAwtmcmVlX3Jlc3VsdAAECmxhc3RfZXJyb3IABQZsYXRlc3QABgZzZWFyY2gABw'
    't0YWtlX3Jlc3VsdAAICq0FBwgAQcCmwIAACwIACw0AQQBBADoAwMbAgAALBABBAAsPAANAQQFAAEF/Rw0ACw'
    'ALlwMBA39BAEL7xNSTx82InSI3A8CgwIAAAkACQCAALQAAIgENAEEIIQIMAQtBCCEDA0AgA0HAoMCAAGogAT'
    'oAACADQQFqIQIgA0HsBUsNASAAIANqIQEgAiEDIAFBeWotAAAiAUH/AXENAAsLIAJBADoA0aDAgAAgAkEALQ'
    'C+gMCAADoA0KDAgAAgAkEAKQC2gMCAADcAyKDAgAAgAkEAKQCugMCAADcAwKDAgABBAEEAOgDAxsCAAEEAQc'
    'CgwIAAIAJBEWoQgICAgAAiAzYCxMbAgAACQEEALQDAxsCAAA0AAkACQCADQcCAwIAAQf8fEIGAgIAAIgNBAE'
    'oNACADQX5HDQJBAEEAKQCmgMCAADcA5oDAgABBAEEAKQCggMCAADcA4IDAgABBAEEAKQCYgMCAADcA2IDAgA'
    'BBAEEAKQCQgMCAADcA0IDAgABBAEEAKQCIgMCAADcAyIDAgABBAEEAKQCAgMCAADcAwIDAgABBAEEAOgDugM'
    'CAAAwBCyADQQA6AMCAwIAAC0EAQQE6AMDGwIAAC0EAC+IBAAJAIABFDQBBfg8LAkBBAC0AwMbAgAANAAJAAk'
    'ACQEEAKALExsCAAEHAgMCAAEH/HxCBgICAACIAQQBKDQAgAEF+Rg0BQQAPCyAAQQA6AMCAwIAADAELQQBBAC'
    'kApoDAgAA3AOaAwIAAQQBBACkAoIDAgAA3AOCAwIAAQQBBACkAmIDAgAA3ANiAwIAAQQBBACkAkIDAgAA3AN'
    'CAwIAAQQBBACkAiIDAgAA3AMiAwIAAQQBBACkAgIDAgAA3AMCAwIAAQQBBADoA7oDAgAALQQBBAToAwMbAgA'
    'ALQcCAwIAACwtIAQBBgIDAAAs/eyJjb2RlIjoiYWJpIiwibWVzc2FnZSI6InVua25vd24gaHR0cCBoYW5kbG'
    'UifSIsIm1ldGhvZCI6IkdFVCJ9';

/// Fixture module bytes.
Uint8List get acProbeWasm => Uint8List.fromList(base64Decode(_acProbeBase64));

/// Writes the fixture bytes to a temp file and returns its path plus a cleanup
/// callback. Uses the OS temp dir so nothing is left in the repo.
File writeAcProbeWasm({String name = 'ac_probe.wasm', Uint8List? bytes}) {
  final dir = Directory.systemTemp.createTempSync('grain_ac_');
  final file = File('${dir.path}/$name')
    ..writeAsBytesSync(bytes ?? acProbeWasm);
  return file;
}

/// Appends a `grain.metadata` custom section carrying [metadata] JSON.
///
/// Custom sections are unattached (id 0) and legal anywhere after the header,
/// so appending one leaves the module's semantics untouched.
Uint8List withMetadata(Map<String, dynamic> metadata, {Uint8List? base}) {
  final module = base ?? acProbeWasm;
  final name = utf8.encode('grain.metadata');
  final payload = utf8.encode(jsonEncode(metadata));
  final content = <int>[..._unsignedLeb128(name.length), ...name, ...payload];
  return Uint8List.fromList([
    ...module,
    0x00, // custom section id
    ..._unsignedLeb128(content.length),
    ...content,
  ]);
}

List<int> _unsignedLeb128(int value) {
  final out = <int>[];
  var remaining = value;
  do {
    var byte = remaining & 0x7f;
    remaining >>= 7;
    if (remaining != 0) byte |= 0x80;
    out.add(byte);
  } while (remaining != 0);
  return out;
}

/// Deletes the temp dir that [writeAcProbeWasm] created for [file].
void deleteAcProbeWasm(File file) {
  final dir = file.parent;
  if (dir.existsSync()) dir.deleteSync(recursive: true);
}

/// WAT source of the doc-capability probe module (ac_doc_capability_test).
///
/// No shipped plugin declares the doc imports, so the test builds this module
/// from WAT at runtime via grain_wasm's `parseWatFormat`. The guest-side probe
/// functions call one doc import each and then `grain_event_wait` to pull the
/// host response back into linear memory, so assertions run on the real host
/// envelope. Mirrors example/spikes/bin/s8_doc_caps.dart.
const String acDocProbeWat = r'''
(module
  (import "grain" "grain_doc_open" (func $doc_open (param i32 i32) (result i32)))
  (import "grain" "grain_doc_extract" (func $doc_extract (param i32 i32 i32) (result i32)))
  (import "grain" "grain_doc_close" (func $doc_close (param i32) (result i32)))
  (import "grain" "grain_event_wait" (func $event_wait (param i32 i32 i32) (result i32)))
  (memory (export "memory") 1)
  (func (export "alloc") (param i32) (result i32) i32.const 16)
  (func (export "dealloc") (param i32 i32))
  (func (export "take_result") (param i32) (result i32) i32.const 0)
  (func (export "free_result") (param i32))
  (func (export "probe_open") (param $ptr i32) (param $len i32) (result i32)
    local.get $ptr
    local.get $len
    call $doc_open)
  (func (export "probe_extract")
    (param $doc i32) (param $ptr i32) (param $len i32)
    (param $buf i32) (param $cap i32) (result i32)
    local.get $doc
    local.get $ptr
    local.get $len
    call $doc_extract
    local.get $buf
    local.get $cap
    call $event_wait)
  (func (export "probe_close") (param $buf i32) (param $cap i32) (result i32)
    (local $h i32)
    i32.const 999
    call $doc_close
    local.set $h
    local.get $h
    local.get $buf
    local.get $cap
    call $event_wait)
)
''';
