import 'dart:typed_data';

import 'package:grain_engine/src/grain_wasm/src/rust/config.dart';
import 'package:grain_engine/src/grain_wasm/src/wasm_bindings/wasm_interface.dart';

bool isVoidReturn(dynamic value) => throw UnimplementedError();

Future<WasmModule> compileWasmModule(
  Uint8List bytes, {
  ModuleConfig? config,
}) async {
  throw UnimplementedError();
}

WasmModule compileWasmModuleSync(Uint8List bytes, {ModuleConfig? config}) {
  throw UnimplementedError();
}

Future<GrainWasmtimeFeatures> wasmRuntimeFeatures() async =>
    throw UnimplementedError();
