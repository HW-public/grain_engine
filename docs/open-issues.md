# 待修改清单（审计结论）

> 2026-12-07 审计，同日全部修复（提交 `202c220`）。保留本文件作为修复记录。
> 下方各条已按实际修复结果更新。

## 修复状态：23/23 已处理

| 组 | 项 | 状态 |
|---|---|---|
| P0 | #1–#6 文档结论 | ✅ 已修 |
| P1 | #7–#11 代码正确性 | ✅ 已修，含 wasm 构建回归验证 |
| P2 | #13–#15/#18–#20 一致性 | ✅ 已修 |
| P2 | #16/#17 错误码与 fuel 警示 | ✅ 已修，README 同步 |
| P3 | #21–#23 仓库卫生 | ✅ 已修；#22 前提经更正 |
| 额外 | 源码注释中 6 处陈旧 ABI 版本号 | ✅ 已清 |

验证门禁（全绿）：`dart format`、`flutter analyze`、`cargo fmt`、
`cargo clippy -D warnings`、`cargo test`、`cargo build --target wasm32-unknown-unknown --release`。

---

## P0 · 结论错误，会直接变成错的代码

### 1. `docs/rule-source-design.md` 的 CSS 论据是错的

- **现状**（`:218`、`:228`）：声称 `xpath_selector_html_parser` 能做
  「CSS→XPath 转换」，「复用其转换能力」。
- **事实**：该库是纯 XPath（`ext.dart` 只有 `query`）；CSS 能力来自
  `package:html` 的 `Element.querySelectorAll`。
- **改**：改写为「选择器用 `package:html` 的 `querySelectorAll`；
  `@attr` / `||` / `self` / `{n}` 这些扩展语法需自研 DSL 解析层（估 200~400 行 + 单测）」。
- **影响**：不承认这层工作量，M2/M3 的排期会低估一倍。

### 2. 同上文档的覆盖率数字无来源

- **现状**（`:35`、`:336`）：「8 : 2」「规则能覆盖 80%」。
- **事实**：样本只有 360zy、vdm8 两个站。
- **改**：改为「已验证 2 站可规则化；占比需抽样统计」，或补一份站点样本统计。
- **影响**：这是决定投入方向的数字，不能外推。

### 3. 同上文档引用了不存在的权限实现

- **现状**（`:277`）：「沿用 WASM 插件的 `permissions.net` 三元组」。
- **事实**：引擎只有 `allowedHosts`（`lib/src/host_runtime.dart:72`），
  null 不限制、只匹配 host、无 scheme/port、不拒私有网段。
  `permissions` 三元组是 v1 计划里的**未实现项**。
- **改**：写成「与引擎 v1 的三元组权限同一套语义（当前未实现，见
  `docs/design/engine-v1-redesign.md` 决策 E）」。

### 4. 同上文档缺少最关键的架构决策：规则无沙箱

- **现状**：§1 表格提了「沙箱隔离 ❌」，但 §4/§6 没写规则在哪个 isolate 跑。
- **改**：明确「规则解释与 HTML 解析一律在 Engine Worker Isolate；
  主 isolate 只收结果」——这条已由 `docs/architecture.md` D2 决定，
  两份文档需互相引用。

### 5. 同上文档 §3.3 案例未说明该站已有 TS 插件

- **现状**：拿 vdm8 当「规则表达极限」案例，未提 `grain_plugins/plugins/vdm8/ts`。
- **改**：注明「现有 TS 插件已覆盖；规则版需 `fallback` 达到同等效果」。

### 6. `docs/architecture.md` 需与上面的修正保持一致

- 如果 1~5 修改后措辞变化，architecture.md §1.1 的「需据此修正」要改成已完成。

---

## P1 · 正确性缺陷（代码）

### 7. `#[plugin_fn]` 丢弃 `Error.code`

- **位置**：`pdk/rust/crates/pdk-macros/src/lib.rs:98`
- **现状**：`Err(e) => Error::msg(ToString::to_string(&e))`，把所有错误压成
  `code:"plugin"`，与 `docs/abi.md`「保留 code」矛盾。
- **实测**：harness 里 bili 网络失败被报成 `plugin: nav error: …`，应为 `http`。
- **改**：`Err(e) => Err(e)`（`plugin_fn` 的返回类型已是 `Result<_, Error>`），
  或至少在 `e.code` 非空时保留。
- **验收**：让 bili search 在风控下抛 `CapabilityError` 而非 `PluginLogicError`。

### 8. trap 未转成 `SandboxError`

- **位置**：`lib/src/host_runtime.dart:344`（`_guard` 里 `rethrow`）
- **现状**：panic / fuel 耗尽抛裸 `FrbAnyhowException`，而
  `exceptions.dart:59` 声称 trap → `SandboxError`。
- **改**：`_guard` 捕获后按异常类型包成 `SandboxError`（保留原始 message 到 `detail`）。
- **验收**：harness `[3]/[4]` 捕获到 `SandboxError`。

### 9. `dispose()` 不关闭 Dio

- **位置**：`lib/src/host_runtime.dart:662`，Dio 在 `:85` 创建
- **现状**：实例销毁后连接池、`_hostResults` 未释放。
- **改**：`void dispose() { _dio.close(force: true); _hostResults.clear(); instance.dispose(); }`
- **验收**：20 实例装载/销毁循环后 RSS 回落。

### 10. `_callWithCString` 未校验 `alloc` 返回 0

- **位置**：`lib/src/host_runtime.dart:385-388`
- **现状**：guest 堆耗尽时 `alloc` 返回 0，`setRange(0, n, …)` 会写到
  wasm 内存偏移 0，静默破坏 guest 状态。
- **改**：`if (ptr <= 0) throw AbiError(name, 'guest alloc failed (heap exhausted)');`

### 11. `read_cstr` 在 future 首次 poll 时才执行（潜在 UAF）

- **位置**：`pdk/rust/crates/pdk-macros/src/lib.rs:74`
- **现状**：`spawn(async move { read_cstr(ptr) … })`，而宿主在
  `host_runtime.dart:393` 于 `fn()` 返回后立即 `dealloc(ptr)`。
  当前能跑仅因中间无 `await`；一旦插入异步日志/统计或并发调用即读悬垂内存。
- **改**：在 `spawn` 之前同步 `let arg = unsafe { read_cstr(ptr) };`，
  future 捕获 `arg` 而非 `ptr`。
- **验收**：宏生成代码快照测试；在 `grain_log` 前插一次 await 仍正确。

### 12. `build_android.sh` 用 `cp` 覆盖源码（D5）— ✅ 已修

- **位置**：`native/runtime/build_android.sh:24-39`
- **现状（已消除）**：`api.rs` 曾由 `cp api_wasmtime.rs` 生成；构建中断会留下
  「错误后端的源码」，且中断后等于静默回滚所有 api.rs 改动。
- **已修**（2026-12-07）：删除 `src/api_wasmtime.rs`、`src/api_wasmi.rs` 与
  `Cargo.wasmtime.toml`、`Cargo.wasmi.toml`；脚本不再改写源码，wasmi ABI 若不可
  编则以退出码 2 明确拒绝。新增 `native/runtime/check_source_layout.sh` 守卫
  （旧副本重新出现即失败），并在 `.github/workflows/rust.yaml` 增加 `runtime` job。
- **顺带发现**：`Cargo.wasmtime.toml` 曾缺少 `[patch.crates-io]` 的 C-unwind
  修复，因此旧 Android 构建连 trap 修复也一起丢失——这也是删除它的另一个理由。
- **剩余**：拆三 crate（runtime-core / runtime-wasmtime / runtime-wasmi）**仅当
  wasmi 立项时才需要**；wasmi / armeabi-v7a 已决策不做（2026-12-08，见
  `docs/engine-runtime.md`「决策：不实现 wasmi」）。Android `.so` 的
  arm64-v8a / x86_64 已于 2026-12-08 用 NDK r28c 重编，旧 armv7 `.so` 已删除。

---

## P2 · 文档与代码不一致

### 13. ABI 版本号散落三处不一致

| 位置 | 现在 | 应为 |
|---|---|---|
| `lib/src/host_runtime.dart:15` | ABI v0.1 | v0.2 |
| `lib/src/host_runtime.dart:417` | ABI v0.1 | v0.2 |
| `SECURITY.md:27`（中文） | ABI v0 阶段 | v0.2 |
| `SECURITY.md:57`（英文） | ABI is at v0 | v0.2 |
| `CONTRIBUTING.md:7` | ABI v0 阶段 | v0.2 |

### 14. `docs/engine-runtime.md:56` 函数名错误

- 现在：`ensureBundledWasmRunNative()`
- 实际：`ensureBundledGrainWasmNative()`

### 15. README 平台矩阵 over-claim

- **位置**：`README.md:9` 与 `README.zh-CN.md:9` 的 badge 列 macOS / Linux / Web。
- **事实**：`native_bootstrap.dart:24` 非 Windows/Android 直接 return；
  `host_runtime.dart:3` `import 'dart:io'` 使 Web 无法编译。
- **改**：badge 与 `README.zh-CN.md` 同步降级为「Android · Windows（已支持），
  macOS · Linux · Web（规划）」。

### 16. `docs/abi.md:92` 的 `fuel` 码承载 4 种语义

- **现状**：`fuel` = fuel 耗尽 / trap / 结果表打满 / 主机白名单拒绝。
- **问题**：consumer 只能全映射成一种异常；且 trap 实际不走信封（见 #8）。
- **改**：v1 落地前先加 `permission` 码（v1 计划 §20.4 C12），
  trap 走宿主侧包装（#8）。

### 17. `docs/plugin-development.md:98-99` 教用户用 fuel 掐死死循环

- **现状**：`consumeFuel: true, fuelAmount: 100000`「死循环会被 trap 掐死」。
- **事实**：v1 计划 §19（12-05 实测）称 `flutter test` 下 fuel 耗尽会
  **abort 进程**；12-03 harness 却正常 trap。矛盾未查清。
- **改**：查清前加警示；查清后若确认为构建配置差异，写进文档。

### 18. `CHANGELOG.md` 缺 `[1.0.0]` 条目

- **现状**：只有 `[Unreleased]` 和 `[0.1.0] - 2026-11-19`。
- **改**：按 `release-notes/v1.0.0.md` 补 `## [1.0.0]` 条目
  （内嵌运行时、Android 插件分发、16KB 对齐、Windows DLL）。

### 19. `CONTRIBUTING.md:24` Dart 版本要求过时

- `CONTRIBUTING.md:20,23` 写 `Dart 3.8+` / `>= 3.8.0`；`pubspec.yaml:10` 要求 `sdk: ^3.10.0`。

### 20. `docs/rule-source-design.md` 引用会被 ignore 的路径

- **位置**：`:324` 原指向 `.omc/plans/engine-v1-redesign.md`（该路径被 `.gitignore` 忽略、从未跟踪）。
- **已改**：v1 计划移入 `docs/design/engine-v1-redesign.md`，所有引用改为新路径。

---

## P3 · 仓库卫生

### 21. `dushe3_live_test.dart` 依赖外部仓库产物

- **位置**：`example/harness/test/dushe3_live_test.dart:26` 硬编码
  `E:\Flutter\FlutterProject\grain_plugins\...\plugin_dushe3.wasm`。
- **改**：改为环境变量必填（缺失即 skip），或把夹具放进本仓库 test fixtures。

### 22. `.omc/` 与 `.gitignore`（已修正前提）

- **事实更正**：`.omc/plans/` **从未被 git 跟踪**（`git ls-files .omc` 为空）；原文
  「已提交」是错误的。该计划是设计依据，已移入 `docs/design/engine-v1-redesign.md`。
- `.omc/` 继续作为本地运行状态目录（handoffs/notepads/state），保持 ignore。

### 23. `example/spikes` 未纳入 CI

- **现状**：`dart.yaml` 只 analyze 根包与 harness。
- **改**：加 `working-directory: example/spikes` 的 `dart pub get` + `dart analyze`
  （spike 代码含网络调用，不进 CI 执行）。

---

## 2026-12-07 轮次遗留（vdm8 规则化时暴露的 schema 缺口）

### 24. episodes 缺「只取首个线路」与去重能力 — ✅ 已修

- **现象**：vdm8 详情页有多条线路（sid 1/2/3…），TS 插件只保留首个出现的 sid 并去重；
  CSS 选择器无法表达「文档中首次出现的 sid」，`vdm8.json` 现在返回全部线路的剧集（含重复）。
- ~~**改**：schema 2 考虑给 `episodes` 增加 `firstOfField` 或行级 `dedupeBy`。~~
- **已修**（2026-12-07）：`episodes.firstOfField`（只保留该字段首个值的行）与
  `episodes.dedupeBy`（按字段去重、保序）均已实现并装载期校验，
  见 `docs/rule-schema.md` detail 节。

### 25. 正则提取无法做花括号配平 — ✅ 已修

- **现象**：watch 的 `regex` 步骤 `\{.*?\}` 假定 player JSON 扁平；字符串值里含未转义
  花括号会截断。TS 插件用感知字符串的配平扫描。
- ~~**改**：schema 2 增加 `{"type": "balancedJson", ...}` 步骤（在 Worker 内实现）。~~
- **已修**（2026-12-07）：`balancedJson` extract 步骤落地（DocWorker isolate 内
  字符串感知配平扫描，`marker`/`open`/`close` 可配，上限 256 KB）；
  `vdm8.json` 的 watch 已切换，修复了真实站点嵌套 `vod_data` 截断
  （840 B vs 1090 B）导致 jsonDecode 失败的缺陷；回归测试在
  `example/harness/test/vdm8_rule_test.dart`。

### 26. 控制流类能力缺口（接受）

- TS 的「title/cover/episodes 全空 → 抛插件错误」「空 keyword → 回退最新页」都是控制流，
  受限 DSL 刻意不支持。需要此类站点的用 WASM 插件，文档明示边界。

### 27. `permissions.net` 通配符 — ✅ 已修

- **现象**：vdm8 watch 的媒体 CDN 域名（`*.ppqrrs.com` 等）只能用裸 host 逐条放行。
- **已修**（2026-12-07）：`permissions.net` 支持 `*.a.com` 通配符——按标签边界锚定，
  匹配任意层级子域、不匹配 apex、拒配拼接域名。见 `docs/rule-schema.md` 安全节。

---

## 建议顺序

1. **#1–#6**（文档结论错误，半天）
2. **#7–#11**（代码正确性，半天；#10/#11 需单测）
3. **#13–#19**（一致性批量 grep 修正，2 小时）
4. **#20–#23**（仓库卫生，1 小时）
5. **#12**（构建流程重构，随 v1 一起做）
