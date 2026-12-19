// A Web Assembly executor for the Dart programming language.
//
// Currently it uses the [`wasmtime 51`](https://github.com/bytecodealliance/wasmtime)
// Rust crate (Cranelift on 64-bit hosts, built-in Pulley interpreter on armv7)
// for parsing and executing WASM modules. Bindings are created using
// [`package:flutter_rust_bridge`](https://github.com/fzyzcjy/flutter_rust_bridge).
//
// Native library setup is handled by grain_engine's bootstrap
// (`lib/src/native_bootstrap.dart`).
export 'src/ffi.dart' show ExternalLibrary, GrainWasmLibrary;
export 'src/wasm_bindings/wasm.dart';
