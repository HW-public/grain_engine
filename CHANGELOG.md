# Changelog

本项目遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 格式，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [Unreleased]

## [1.4.0] - 2026-12-30

### Added

- ABI v1.x 可选导出 `category(cat_ptr, page) -> handle`：分类列表入口，
  `cat` 为宿主写入的 NUL 结尾 UTF-8 分类名，`page` 为 i32（1 起）；语义同
  `latest`/`search`，未知分类由插件返回 `plugin` 错误信封。宿主新增
  `SourceProvider.callCategory` / `supportsCategory`，`GrainPlugin` 在导出
  存在时可用（`_callWithCString` 支持追加 i32 参数），`RuleSource` 不支持并
  抛 `AbiError`；插件未实现该导出时宿主 `callCategory` 抛 `AbiError`

## [1.3.0] - 2026-12-20

### Changed

- 运行时升级到 wasmtime 51.0.2，保持单后端：arm64-v8a / x86_64 / Windows 走
  Cranelift，armeabi-v7a 走内置 Pulley 解释器；epoch 时间中断、fuel、WASI 与
  内存配额在三个平台一致
- 移除 wasmtime 14 的 `vendor/wasmtime-runtime` C-unwind 补丁（上游已修复
  Windows trap 展开，`tests/epoch_trap.rs` 验证可捕获）
- WASI 迁移至 `wasmtime-wasi` p1 接口；`preopened_files`、共享内存与宿主
  `externref` 不再支持，调用时明确报错

- 恢复 armeabi-v7a（32 位 ARM）Android 原生库

## [1.2.0] - 2026-12-13

### Added

- 熔断器半开：连续 trap 打开后，冷却期（默认 60 秒）结束放行一次探测调用；
  成功即关闭清零，失败则保持打开并重置冷却计时

### Changed

- `grain_xpath_query` 的 HTML 解码、解析、查询与 JSON 编码移入
  `Isolate.run`，主 isolate 只做字节拷贝与结果转发；响应形状不变。
  该能力现在异步应答，PDK 的 `xpath_query(..).await` 无需改动

### Fixed

- 异步泵的每次 await 都吃剩余预算：实例 dispose 或 worker 卡死时不再永久挂住
- 异步 host 回调拿不到直接内存视图（`memoryPtr == 0`）时跳过回调并回零结果，
  不再回退同步 `memory.view` 造成主 isolate 与 worker 互等死锁
- 宿主结果按 `ownedByWorker` 区分来源，主 isolate 同步路径的条目不再被提前移除
- pump 死锁快速判定新增 5 秒交付宽限（`hostSettledGrace`），避免把正常推进误判
  为死锁
- `dispose` 先复位熔断状态再从注册表移除，同名的更新实例不再继承旧的 open 状态
- XPath 后台 isolate 增加 10 秒总时限，超时按 `abi` 信封返回，避免未落定的
  结果表条目长期占位而耗尽 64 条上限

## [1.1.0] - 2026-12-08

### Added

- M1 Step 1：新增 `doc.open` / `doc.extract` / `doc.close` 文档解析与批量字段
  提取能力，文档由独立 Worker isolate 持有并按插件隔离
- HTTP 响应编码探测与解码：按 Content-Type、`<meta charset>`、严格 UTF-8、
  GBK 回退的顺序处理，支持 GBK/GB2312/GB18030、Big5 与 Latin-1
- 每个插件实例独立的内存 cookie jar，自动处理 `Set-Cookie` / `Cookie`
- 声明式规则源 `RuleSource`（schema 1）：支持 `maccms:list/detail`、
  HTML 列表/详情字段提取、`watch.direct` 与 URL 模板；与 `GrainPlugin`
  共同实现 `SourceProvider`，App 可无感切换 WASM 与规则源
- 内置 MacCMS 标准解析器 `Maccms.listFromBody` / `detailFromBody` /
  `parsePlayUrl`（`maccms:list` / `maccms:detail` / `maccms:vod_play_url`）
- HTTP 手动跟随重定向（最多 5 跳），初始 URL 与每一跳均校验
  `allowedHosts`；校验失败返回 `code:"permission"`
- ABI v0.2：新增可选 guest 导出 `detail(url)` / `watch(url)` 与宿主
  `callDetail`/`callWatch`；360zy、bili-wbi 示例插件实现，harness 追加
  [7]/[8] 两项判决

### Fixed

- wasm trap 不再 abort 宿主进程：仓库内 vendored wasmtime-runtime 把 libcall
  帧声明为 `extern "C-unwind"`，fuel 耗尽与 epoch 到期都成为可捕获的普通错误
- `perCallFuel` 在异步路径（`offMainIsolate`，默认开启）逐调用补充，此前第二次
  调用即 trap
- 异步泵不再把「宿主结果已完成但 guest 尚未消费」误判为死锁
- off-main 路径 `grain_event_wait` 先判容量、投递成功后才删除响应，修复所有
  >64 KiB 响应挂到超时的问题
- 文档选择器改为装载期探针校验：`package:html` 不支持的伪类（含
  `:first-of-type`）在装载时即以 `abi` 错误拒绝，不再等请求期抛原始异常

### Changed

- 新增 epoch 时间中断与单次调用时间预算；guest 调用移出主 isolate，长 CPU
  调用期间主 isolate 保持响应
- 每实例内存配额（`maxMemoryBytes`，默认 16 MiB）与权限 v1（`permissions.net`
  三元组、私有网段默认拒绝、`enforceMetadata`）
- 错误信封 v1 定稿五个错误码：`plugin` / `http` / `permission` / `sandbox` / `abi`
- HTTP 响应不再按状态码丢弃：4xx/5xx 与非标准状态码的正文与头一并送达 guest，
  仅传输层失败回 `code:"http"`
- 规则源 schema 1 新增可选顶层 `acceptStatus`

### Removed

- armeabi-v7a（32 位 ARM）原生库：wasmi 后端已决策不做，旧 `.so` 从仓库删除，
  构建脚本对该 ABI 显式拒绝

## [1.0.0] - 2026-12-03

### Added

- 内嵌 WASM 运行时：Dart 绑定与 Rust 引擎统一进本仓库（`lib/src/grain_wasm`、
  `native/runtime`），不再依赖外部运行时包
- 显式运行时初始化：各平台自动定位原生库，支持
  `GRAIN_WASM_DART_DYNAMIC_LIBRARY` 覆盖
- Android 原生库经 Flutter 插件模块随包分发（`android/src/main/jniLibs`），
  三个 ABI（arm64-v8a / armeabi-v7a / x86_64）全部 16KB 页对齐；
  armeabi-v7a 使用 wasmi 后端
- Windows 预编译 `grain_wasm_dart.dll`，首次装载自动放置并加载，零配置
- tag 触发的发布流水线：自动打包 `grain_engine-<version>.tar.gz` 并创建 Release
- 新增 `docs/engine-runtime.md`：目录结构、版本约束、加载机制、原生库构建与改动清单

## [0.1.0] - 2026-11-19

### Added

- 引擎宿主（`lib/`）：grain_wasm FFI → wasmtime 装载/实例化，fuel 掐死、trap 隔离、
  多实例并存
- ABI v0（`docs/abi.md` 权威）：NUL 结尾 UTF-8 字符串 ABI、guest handle slab、
  `grain_*` 能力 import 白名单（HTTP / XPath / MD5 / Base64 / log / event_wait）
- Rust PDK（`pdk/rust/`）：`#[plugin_fn]` / `plugin_meta!` 宏，async/await 编译为
  状态机经宿主泵驱动；mock 宿主工具（`tools/mock_host.mjs`）
- 示例插件与可运行 harness（`example/harness`）：六项判决端到端验证
  （真实网络实测：fetch / 异步桥 / fuel / panic 隔离 / 内存曲线 / WBI 签名）
- 中英双语 README 与开发文档（`docs/abi.md`、`docs/plugin-development.md`）

### Notes

- ABI v0 为冻结期协议，v1 前可能调整；涉及 ABI 的改动请先开 issue 讨论
- 运行时依赖：grain_wasm（MIT）→ wasmtime（Apache-2.0）
