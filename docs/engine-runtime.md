# 运行时构建与分发（Android / Windows）

> 本文说明 grain_engine 内嵌 WASM 运行时的目录结构、原生库构建、
> 引擎修改后的操作流程，以及消费方（Flutter App）的打包方式。

## 1. 目录结构

```
lib/                     # 宿主引擎（Dart）
├── src/host_runtime.dart      # 插件装载、import 注入、燃料/超时
├── src/native_bootstrap.dart  # 原生库定位与初始化（全平台）
├── src/grain_wasm/            # 内嵌 WASM 运行时（Dart 绑定 + 加载器）
└── assets/                    # web shim（feature-detect / wasi shim）

native/
├── runtime/                   # Rust 运行时（crate: grain_wasm_dart）
│   ├── Cargo.toml             # 唯一 manifest（单后端 wasmtime 51）
│   ├── src/api.rs             # 唯一 API 实现（wasmtime 51：Cranelift + 内置 Pulley）
│   ├── tests/epoch_trap.rs    # epoch 时间中断为可捕获错误（armv7 仍走同一套 epoch 检查）
│   ├── check_source_layout.sh # 守卫：旧后端副本混回来即失败
│   ├── .cargo/config.toml     # Android 16KB 页对齐链接参数
│   └── build_android.sh       # 交叉编译（arm64-v8a / x86_64 / armeabi-v7a）
└── windows-x64/
    └── grain_wasm_dart.dll    # Windows 预编译产物（随仓库提交）

android/                       # Flutter 插件模块（只负责分发原生库）
├── build.gradle               # com.android.library
└── src/main/
    ├── java/com/grain/engine/GrainEnginePlugin.java   # 空插件类
    └── jniLibs/<abi>/libgrain_wasm_dart.so            # Android 预编译产物

pdk/rust/                      # 插件 PDK（写插件用，不属于运行时）
docs/                          # 协议与开发文档
example/                       # 验证 harness
THIRD_PARTY_LICENSE.txt        # 第三方运行时许可（MIT 全文）
```

## 2. 版本约束

| 组件 | 约束 | 说明 |
|---|---|---|
| `flutter_rust_bridge` | **精确 2.12.0**（Dart 与 Rust 两端） | 必须与已生成的 `lib/src/grain_wasm/src/rust/frb_generated*.dart` 一致 |
| Dart SDK | `^3.10.0` | 运行时与生成代码要求 |
| Flutter | `>=3.10.0` | Android 插件模块使用 `flutter.compileSdkVersion` |
| NDK | r28+ | 16KB 页对齐链接 |
| Rust target | `aarch64-linux-android` / `x86_64-linux-android` / `armv7-linux-androideabi` + `cargo-ndk` | Android 交叉编译 |
| wasmtime | **51.0.2**（`cranelift` + `runtime`） | 唯一运行时；armv7 自动落内置 Pulley 解释器 |

升级 `flutter_rust_bridge` 时必须重新生成绑定（见第 6 节），并同步修改
`native/runtime/Cargo.toml` 与 `pubspec.yaml`。

## 3. 运行时加载机制

运行时**没有懒初始化**：首次使用前必须完成 `GrainWasmLibrary.setUp()`，
由 `lib/src/native_bootstrap.dart` 在 `ensureBundledGrainWasmNative()` 中统一完成。

| 平台 | 加载方式 |
|---|---|
| Android | 直接按裸名加载 `libgrain_wasm_dart.so`（系统从 APK 的 `lib/<abi>/` 解析） |
| Windows | 把 `native/windows-x64/grain_wasm_dart.dll` 拷到 `{项目}/.dart_tool/grain_wasm/`，再按默认查找路径加载 |
| 其他桌面 | 走默认查找（环境变量 / 官方落点 / PATH） |

环境变量 `GRAIN_WASM_DART_DYNAMIC_LIBRARY` 可强制指定原生库路径，
bootstrap 检测到该变量时跳过内嵌产物的拷贝。

**现状**：guest 调用默认跑在 frb 线程池（`instantiate(offMainIsolate: true)`），
原生库本身不需要为此额外配置；`offMainIsolate: false` 退回主 isolate 同步调用。
传输细节见 `docs/architecture.md` D2 与 `docs/abi.md`「异步桥（核心结论）」末段的实现注记。

## 4. Android 原生库构建与分发

### 构建

```bash
cd native/runtime
ANDROID_NDK_HOME=<NDK r28+ 路径> ./build_android.sh jniLibs
cp -r jniLibs/* ../android/src/main/jniLibs/     # 放进插件模块
```

日常重编两端并校验产物是否落后，直接用 `tool/rebuild_native.sh`（`--check` 只校验；
不设 `ANDROID_NDK_HOME` 时只重编 Windows dll），见第 4、5 节。

脚本行为（2026-12-07 起，已移除 `cp` 覆盖源码的旧流程）：

- `arm64-v8a` / `x86_64`：wasmtime 51 的 Cranelift 编译器
- `armeabi-v7a`：wasmtime 51 内置的 **Pulley 解释器**（`wasmtime` 的 build.rs 在
  没有 Cranelift 后端的宿主上自动选 Pulley，`pulley-interpreter` 编进同一份 `.so`）
- 三个 ABI 共用同一份 `src/api.rs`、同一个 `Cargo.toml`；epoch 时间中断、
  fuel、WASI、内存配额在 Pulley 上同样生效（epoch 检查是 Cranelift lowering
  出的普通指令，Pulley 逐条执行；x64 宿主无法强设 `pulley64` 运行，wasmtime
  只允许跨目标预编译，因此 armv7 的真机验证由 `epoch_trap` 交叉构建与真机复核覆盖）
- 脚本绝不改写 `src/api.rs`；`Cargo.toml` 是唯一 manifest
- 16KB 页对齐由 `.cargo/config.toml` 的 `-Wl,-z,max-page-size=16384` 保证

> **决策：单后端 wasmtime 51 + Pulley（2026-12-19）**
>
> 2026-12-08 的「不实现 wasmi / armeabi-v7a」决策已被替代：wasmtime 升到 51 后
> 自带 Pulley 解释器，armv7 不再需要第二个运行时 crate。方案：
> 1. **单后端**：`src/api.rs` 仍只有 wasmtime 一套实现，不拆类型、不拆 crate。
> 2. **arm64 / x64 / Windows**：Cranelift 编译；**armv7**：Pulley 解释器。
> 3. **按墙钟中断保留**：epoch 是编译器 lowering 出的普通指令，Pulley 照常执行
>    epoch 检查；fuel 仍只作指令预算。
> 4. wasmtime 14 时代的 `vendor/wasmtime-runtime`（Windows C-unwind 补丁）
>    已删除：wasmtime 51 原生吞掉 trap 展开，`cargo test` 的 epoch 用例通过。
>
> 已知边界：Pulley 是解释器，CPU 密集型插件的吞吐低于 Cranelift；若后续成为
> 瓶颈，可考虑对 armv7 做 AOT 预编译（wasmtime `precompile_module` + Pulley
> 目标），而不是自维护 Cranelift ARM32 后端。
>
> **Android 产物状态**：`arm64-v8a`、`x86_64`、`armeabi-v7a` 三个 `.so` 均由
> `./build_android.sh` 生成（NDK r29，wasmtime 51 + Pulley），16KB 对齐已用
> NDK llvm-readelf 验证。

### 分发

`android/` 是标准 Flutter 插件模块。消费方（如 grain_video）通过 path 依赖
grain_engine 后，Flutter 工具链自动把 `jniLibs` 合并进 APK——
**App 仓库不需要也不应维护自己的 jniLibs**。

### 校验

```bash
readelf -lW android/src/main/jniLibs/arm64-v8a/libgrain_wasm_dart.so | grep LOAD   # align = 0x4000
unzip -l <app>.apk | grep libgrain_wasm_dart                                        # APK 内 arm64-v8a / x86_64 / armeabi-v7a 齐全
```

## 5. Windows DLL 构建

```bash
cd native/runtime
cargo build --release
cp target/release/grain_wasm_dart.dll ../windows-x64/
```

无 MSVC Build Tools 时用 rust-lld 链接：

```bash
CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER="<rustup>/toolchains/stable-x86_64-pc-windows-msvc/lib/rustlib/x86_64-pc-windows-msvc/bin/rust-lld.exe" cargo build --release
```

## 6. 修改引擎后的操作清单

| 改动位置 | 需要做什么 |
|---|---|
| `lib/**`（Dart 逻辑） | 无额外步骤，App 重新构建即生效 |
| `native/runtime/src/**`（Rust 实现） | 重编 Android 三个 ABI（arm64-v8a / x86_64 / armeabi-v7a）+ Windows DLL（第 4、5 节）；清理 Gradle 原生库中间产物后重建 App |
| `native/runtime/src/api*.rs` / 对外接口（frb） | 先重新生成绑定：`flutter_rust_bridge_codegen generate`（配置见根目录 `flutter_rust_bridge.yaml`），再按上一条重编两端，并 `flutter clean` 全量重建 |

### 缓存坑（务必注意）

- **Gradle**：替换 `jniLibs` 的 `.so` 后直接构建，APK 可能仍是旧库
  （`build/app/intermediates/stripped_native_libs` 不失效）。
  删该目录或 `flutter clean` 后重建。
- **Windows**：bootstrap 只在文件大小不同时覆盖 `.dart_tool/grain_wasm/` 下的 DLL，
  内容变了但大小相同时需手动删除该目录。
- **frb 版本变化**：Dart kernel 增量缓存可能仍引用旧依赖路径，
  必须 `flutter clean` 后重建（可用 `strings kernel_blob.bin | grep flutter_rust_bridge` 复核）。

## 7. 发布与消费方

引擎不发布 pub，通过 **GitHub Release 产物**分发：

### 发布（本仓库，CI 自动化）

1. 写 `release-notes/v<version>.md`（可选，Release 正文来源）
2. 提交后打 tag 推送：

   ```bash
   git tag v<version> && git push origin v<version>   # 版本 = pubspec version
   ```

3. 推送 tag 触发 `.github/workflows/release.yml`，自动完成：
   - 校验 tag 与 `pubspec.yaml` 的 `version` 一致（不一致直接失败）
   - 运行 `tool/package_release.sh` 产出 `dist/grain_engine-<version>.tar.gz`
   - 创建 GitHub Release，上传产物；正文取自 `release-notes/<tag>.md`，
     文件不存在时回退自动生成的 release notes

> 打包基于 `git archive HEAD`，未提交的改动不会进产物。
> 本地想提前验证可手动执行 `./tool/package_release.sh`。

产物只包含消费方运行所需内容（白名单）：

```
pubspec.yaml
lib/                     # Dart 源码（含 assets）
android/                 # Flutter 插件模块（含 jniLibs）
native/windows-x64/      # Windows 预编译 DLL
native/NOTICE.md
LICENSE
THIRD_PARTY_LICENSE.txt
```

`pdk/`、`example/`、`docs/`、`tool/`、`release-notes/`、CI 配置等开发内容不进入产物。

### 消费（Flutter App）

消费方在仓库根放 `.engine-version`（内容如 `0.1.0`），依赖写成：

```yaml
grain_engine:
  path: .deps/grain_engine
```

并运行（本地与 CI 同一脚本）：

```bash
bash tool/fetch_engine.sh   # 下载 Release 产物（含 ghfast 镜像回退）并解压到 .deps/
flutter pub get
```

可用环境变量覆盖：`GRAIN_ENGINE_VERSION`、`GRAIN_ENGINE_TARBALL`（本地产物，联调用）、
`GRAIN_ENGINE_SHA256`（校验）。

CI 无需克隆引擎仓库，也**无需编译 Rust**（插件 jniLibs 与 Windows DLL 已随产物分发）。

### 测试

桌面端测试的原生库由 bootstrap 自动放置；也可用
`GRAIN_WASM_DART_DYNAMIC_LIBRARY` 显式指定。

## 8. 许可

- 本仓库代码：根目录 `LICENSE`
- 内嵌第三方运行时：`THIRD_PARTY_LICENSE.txt`（MIT 全文 + 版权声明），
  原生库声明见 `native/NOTICE.md`
