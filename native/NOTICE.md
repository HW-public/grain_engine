# Bundled native binaries / 内嵌原生库声明

grain_engine 内嵌了第三方 WASM 运行时（MIT）的预编译原生库，消费方无需在
配置阶段下载。第三方许可全文见 [THIRD_PARTY_LICENSE.txt](../THIRD_PARTY_LICENSE.txt)。

## native/windows-x64/grain_wasm_dart.dll

- 源码：本仓库 `native/runtime/`（Dart 绑定在 `lib/src/grain_wasm/`）
- 构建：`cd native/runtime && cargo build --release`
  （宿主工具链 x86_64-pc-windows-msvc；无 MSVC Build Tools 时用 rust-lld 链接）
- flutter_rust_bridge 版本与 Dart 绑定一致（2.12.0），不会出现库/代码错配
- 静态链接 [wasmtime](https://github.com/bytecodealliance/wasmtime)，
  license Apache-2.0 WITH LLVM-exception
- 加载：`lib/src/native_bootstrap.dart` 把 DLL 拷到
  `{project}/.dart_tool/grain_wasm/` 并显式调用 `GrainWasmLibrary.setUp()`

macOS / Linux 暂未内嵌（可用本地 cargo 构建）：Android 原生库由插件模块的
`android/src/main/jniLibs/<abi>/libgrain_wasm_dart.so` 分发（arm64-v8a /
x86_64 用 Cranelift，armeabi-v7a 用 wasmtime 内置 Pulley 解释器，全部 16KB 页对齐）。
