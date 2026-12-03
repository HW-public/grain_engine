/// A Web Assembly executor for the Dart programming language.
///
/// Currently it uses the [`wasmtime 14.0`](https://github.com/bytecodealliance/wasmtime)
/// or [`wasmi 0.31`](https://github.com/paritytech/wasmi) Rust crates
/// for parsing and executing WASM modules. Bindings are created using
/// [`package:flutter_rust_bridge`](https://github.com/fzyzcjy/flutter_rust_bridge).
///
/// Native library setup is handled by grain_engine's bootstrap
/// (`lib/src/native_bootstrap.dart`).
library grain_wasm;

export 'src/ffi.dart' show ExternalLibrary, GrainWasmLibrary;
export 'src/wasm_bindings/wasm.dart';
