# grain_engine v1 架构重设计

> 状态：**设计已批准并实施**（2026-12-08）。本文保留评审过程原文作为决策记录；
> 与最终实现不一致处见 §5 的阶段注记。
> 依据：`docs/abi.md`、`lib/src/host_runtime.dart`、`native/runtime/` 现状调研
> + grain_video / grain_plugins 消费面调研 + 开源框架对照。
>
> **2026-12-19 更新**：运行时升级到 wasmtime 51.0.2，单后端、armv7 走内置
> Pulley 解释器，epoch 时间中断保留；文中「wasmi / armv7 不做」的结论与
> `vendor/wasmtime-runtime` 补丁均已作废，当前口径见 `docs/engine-runtime.md`。

---

## 0. 一页纸结论

现有引擎的核心机制（WASM 沙箱 + 能力白名单 + 句柄异步桥）方向是对的，
但有 **5 个结构性缺陷**会让它无法作为开源框架被第三方信任：

| # | 缺陷 | 后果 |
|---|---|---|
| D1 | 中断机制用「指令数」表达「超时」 | 合法 CPU 密集任务被误杀，死循环只能靠烧满 fuel |
| D2 | Dart 主 isolate 同步进 wasm | pump 超时在 guest 跑飞时**永不触发**，界面卡死 |
| D3 | ABI 无机器可读版本、能力表硬编码 | 任何能力扩展都是破坏性变更，第三方 PDK 无法并行存在 |
| D4 | 全局一把写锁 + `unsafe transmute` 生命周期 | 跨插件调用互斥，UB 风险集中在宿主回调区 |
| D5 | `native/api.rs` 由 `cp` 覆盖生成 | 构建中断即留下错后端的"源码"，开源后必然被踩 |

设计目标：**v1 冻结协议**，让第三方可以①写自己的 PDK ②写自己的宿主能力
③不被引擎的实现细节伤害。下面按「协议 / 运行时 / 能力 / 工程」四层给方案。

---

## 1. 需求摘要

### 必须满足（P0）

1. 超时按**时间**生效：任何插件调用在 N 秒内必须终止，且**不阻塞** Dart 事件循环。
2. 正常插件（解析 1.5 MB 页面，实测 0.78 亿 fuel）在默认预算内可完成。
3. ABI 有**机器可读版本号**与**能力声明**，宿主可拒绝不兼容插件并给出明确错误。
4. 第三方 PDK 只要遵守 `docs/abi.md` 就能工作，不依赖 Rust。
5. 打破构建期 `cp` 覆盖源码的流程。

### 应当满足（P1）

6. 能力可扩展：新增一种能力不需要改宿主核心（注册表模式）。
7. 资源上限可按插件配置，而非全局常量。
8. 单插件卸载、失效熔断（连续 trap 后不再调用）。
9. `last_error` 按任务区分，并发调用不串错误。

### 明确不做（Out of scope）

- 插件分发 / 签名 / 下载（保留在 grain_plugins + App 侧，见 §6 决策 3）。
- WASM Component Model 迁移（见 §3 决策 A 的替代方案与被否理由）。
- 插件市场 UI。

---

## 2. 验收标准（全部可测）

| # | 标准 | 验证方式 |
|---|---|---|
| AC1 | 死循环插件在 `timeout + 2×tick` 内被终止（epoch 为软实时，见 §10.2） | harness 用 `spin()`，设 2s、ticker 100ms，断言 2.2s 内抛 `SandboxError` |
| AC2 | 死循环期间 Dart 事件循环仍响应 | 同一次调用并发跑一个 `Timer.periodic(16ms)`，断言 tick 数 > 50 |
| AC3 | 解析 1.55 MB 播放页（实测 0.78 亿 fuel）在默认预算内完成 | harness 用真实形态大页面夹具，断言不 trap（PoW 已从 P0 移除，见 §12.1） |
| AC4 | 声明 `abiVersion: 2` 的插件被 v1 宿主拒绝，错误码为 `abi` 且 message 含期望版本 | 构造一个假 metadata 的 wasm，`instantiate` 断言抛 `AbiError` |
| AC5 | 插件声明 `permissions.net: ["https://a.com:443"]` 后请求 `http://a.com`（scheme 不符）与 `https://b.com` 均被拒 | 探针发两种请求，断言错误信封 `code: "permission"` 且 message 含 `host not allowed`（2026-12-07 更正：旧文写 `fuel`，与冻结的 v1 五码表及实现不符） |
| AC6 | 新增一个能力（`grain_now`）不改 `host_runtime.dart` 核心逻辑 | 仅注册表新增一行 + 测试通过 |
| AC7 | `kill -9` 等价：中断后实例可 `dispose` 且进程不崩 | 中断后在 harness 里再装载一个新实例并调用成功 |
| AC8 | 构建不再有 `cp`，且 feature/target 切换不改变绑定 | `grep -r "cp " native/runtime/*.sh` 无输出 **且** 两种后端生成的 `frb_generated.rs` 逐字节一致（grep 单条可被绕过，§16.6 A6） |
| AC9 | 插件申请超过 `maxMemoryBytes`（默认 16 MiB）的内存时被拒并 trap | 构造一个循环 `memory.grow` 的插件，断言抛 `SandboxError` 且 message 含 `oom`/`memory limit` |
| AC10 | 私有网段被默认拒绝 | 声明 `net: ["https://127.0.0.1:8080"]` 时不写显式放行标记则拒载 |

---

## 3. 关键决策（ADR）

### 决策 A：ABI 演进 —— 加固自定义 ABI，冻结为 v1

> ⚠️ **本节已被 §16.5 部分推翻**：v1 只冻结核心协议，宿主调用约定延后到 v1.1。

**Decision**：保留 `alloc/free + NUL 字符串 + handle 轮询` 这套 ABI，
在其上加三个东西后冻结为 **v1**（**仅冻结核心协议层**，见 §16.5）：

1. **机器可读版本**：metadata 增加 `"abiVersion": 1`（必填，宿主校验 major）。
2. **能力声明**：metadata 增加 `"capabilities": ["http", "log", "md5"]`，
   宿主只注册其声明且宿主支持的交集；未声明的 import 直接拒绝装载。
3. **能力自描述导出**：新增可选导出 `abi_info() -> ptr`，返回
   `{"abiVersion":1,"capabilities":[...],"exports":["latest",...]}`，
   供宿主在装载后二次校验（比 custom section 更可信：编译期可能被篡改）。

**Drivers**：
- 现有 3 个插件的稳定运行依赖这套协议，重写成本高。
- Rust PDK 与 AssemblyScript PDK 已各自实现一遍，证明协议本身可跨语言实现。
- Component Model 在 Flutter 侧的绑定成熟度不足（2026 年仍无稳定 Dart 支持）。

**Alternatives considered**：
- *迁到 Component Model + WIT*：类型化接口、生态标准，但需要重写两套 PDK 与全部插件。
  **否决理由**（2026-12 官方文档核实）：Dart 的 Component Model 工具链仍标记
  **experimental**，需 Dart 3.14+ 与 Wasmtime 47+，且依赖第三方 `simolus3/wasm.dart`；
  在当前阶段投入产出比为负。
- *双轨（v1 冻结 + CM 适配层）*：维护两套 ABI 的测试矩阵，小团队不现实。

**Consequences**：
- ⚠️ **不是零改动**：现有插件需补 `abiVersion`/`capabilities`/`permissions` 后重发，或显式开启 `compatV02()` 过渡模式（见 §12.5 兼容矩阵）。
- ✅ 第三方 PDK 有明确契约可循。
- ⚠️ 永久放弃 Component Model 的生态红利；未来若迁移仍是全量重写。
- ⚠️ JSON 字符串 ABI 的序列化开销无法消除（已有窗口化缓解）。

**Follow-ups**：在 `docs/abi.md` 标注「v1 冻结，破坏性变更需 v2 + 双版本共存期」。

---

### 决策 B：中断机制 —— epoch 为主，fuel 为兜底

**Decision**：

数值全部引自 §12.4 权威预算表（唯一事实来源）：

```
wasmtime 后端（Android arm64/x86_64 + 全部桌面）
  ├─ Config::epoch_interruption(true)
  ├─ 全局 EpochTicker 线程：每 100ms 调 engine.increment_epoch()
  ├─ 每次调用前 Store::set_epoch_deadline(150)   // 15s / 100ms（pump 默认 30s，留重试窗口）
  └─ fuel 不启用（有 epoch 时 fuel 只会抢在前面误杀）

wasmi 后端（Android armeabi-v7a，无 epoch）
  └─ fuel: 待真机实测（不能从 wasmtime 折算，见 §20.3）
```

**Drivers**：
- 时间语义才是「超时」的正确表达；指令数无法区分「慢」与「失控」。
- wasmtime 14 已支持 epoch，`config.rs:181` 已有预留注释位。
- 实测：解析 1.55 MB 播放页需 0.78 亿 fuel / 约 100ms；15s 的 epoch 预算远大于它，
  正常业务不会被误杀（PoW 需求已移出 P0，见 §12.1）。
- 数值一律引自 §12.4 权威预算表。

**Alternatives considered**：
- *只提高 fuel 上限*：改一行，但 §19 实测证明 **fuel 耗尽会 abort 进程**（cdylib 强制 panic=abort），
  且完全不解决 D2（同步调用阻塞 Dart 主 isolate）。
- *独立线程 + 超时丢弃实例*：能根治阻塞，但 wasmtime 无法 kill 线程，
  超时后实例只能等自然结束。**作为 B 的补充而非替代**（见决策 C）。

**Consequences**：
- ✅ AC1/AC2/AC3 可同时满足。
- ⚠️ 引入一个常驻 ticker 线程（每 100ms 一次原子自增，开销可忽略）。
- ⚠️ armv7 用户享受不到时间语义，需在文档明示差异。

**Follow-ups**：为 wasmi 跟踪上游 epoch 支持 issue。

---

### 决策 C：执行隔离 —— guest 调用移出 Dart 主 isolate

**Decision**：三阶段推进，**v1 只做阶段 1**。

| 阶段 | 内容 | 解决 |
|---|---|---|
| 1（v1） | 复用已有 frb **异步**调用路径 `callFunctionHandle`（`api.rs:506`），把 guest 执行放到 frb 线程池；宿主回调经既有 `FunctionChannels` 回主 isolate | D2：Dart 不再阻塞，pump 超时真正生效 |
| 2（v1.1） | 每插件一个专用线程（非 rayon 池），支持「中断后标记 poisoned 并丢弃」 | 超时后不再占用线程池 |
| 3（v2 评估） | 每插件独立 Dart Isolate | 彻底隔离 GC/内存 |

**Drivers**：
- `_wasm_interop_native.dart:171` 用的是 `callFunctionHandleSync`，这是阻塞根因。
- 异步版 API 已存在且已生成 frb 绑定（`frb_generated.rs:561-587`），只是没人调用。
- 多线程模式的 callback 通道（`api.rs:242-267`）已实现并测试过（parallel exec）。

**Alternatives considered**：
- *直接上 Isolate*：真正的障碍是 **Dart FFI 回调的线程亲和性**（`Pointer.fromFunction`
  注册的回调只能在其所属 isolate 执行，`_wasm_interop_native.dart:307`），
  而非「frb 是否支持多 isolate」（该点未验证，不作为论据）。**推迟到 v2**。

**Consequences**：
- ✅ AC2 达成；长任务不再卡 UI。
- ⚠️ 每次 guest 调用多一次跨线程往返（实测 parallel 路径的微基准需补测）。
- ⚠️ `num_threads` 当前要求 >1 且 wasmi 不支持——需要为「单 worker 异步」
  增加独立模式，不能复用 rayon 池。

**Follow-ups**：阶段 1 必须先补一个微基准（单次调用跨线程开销 < 1ms）。

---

### 决策 D：能力层 —— 声明式注册表替代硬编码

**Decision**：

```dart
// 宿主侧
abstract class GrainCapability {
  String get name;                       // "http"
  List<ValueTy> get params;              // import 签名
  List<ValueTy> get results;
  WasmFunction build(GrainPlugin plugin); // 实际处理
  PermissionScope get permission;        // 权限模型
}

class CapabilityRegistry {
  void register(GrainCapability cap);
  List<GrainCapability> resolve(Set<String> declared);
}
```

装载流程：读 metadata.capabilities → 与 registry 求交集 → 只注册交集内且
模块实际 import 的能力 → 缺任何一个都拒绝装载（fail-closed）。

**Drivers**：
- 当前 6 个 import 硬编码在 `host_runtime.dart:148-196`，加一个要改核心。
- `set_cookie` 这种插件私有导出完全进不了白名单，用户被迫走
  `instance.getFunction()` 绕过（见 `dushe3_live_test.dart:37`）。
- 开源后第三方会想加能力（`now`、`websocket`、`kv`）。

**Alternatives considered**：
- *保留硬编码，只加新能力*：每次都是 breaking change，与「开源框架」定位冲突。

**Consequences**：
- ✅ AC6 达成。
- ⚠️ 能力注册表需要定义「权限模型」的通用形态（见决策 E）。

---

### 决策 E：权限模型 —— 默认拒绝 + 插件自声明 + 宿主可收紧

**Decision**（按 §11 调研修订为三元组）：

```jsonc
// 插件 metadata
{
  "permissions": {
    // scheme://host:port 三元组，* 通配但锚定整段 host
    "net": ["https://www.dushe3.app:443", "https://*.dushe3.app:443"],
    "log": true,
    "crypto": ["md5", "base64", "sha1"]
  }
}
```

宿主侧：
- `GrainHostPolicy`：embedder 提供的全局策略（可进一步收紧，不能放宽）。
- **v1 语义（按 §16.5 修订）**：`permissions` 为空 = **继承宿主策略 + 警告**，
  不默认拒绝。默认拒绝推迟到 **v2**，避免 v1 上线即让所有旧插件失效。
- 生效集合 = 插件声明 ∩ 宿主策略（插件声明非空时）。
- **capabilities 与 permissions 的分工**：capabilities 决定**能否链接 import**，
  permissions 决定**能否调用该能力**；两者都满足才放行（§16.6 A5）。
- 匹配规则（照抄 Spin，优于 Extism 的「只匹配 host」）：
  1. URL 必须 `Uri.parse` 后匹配，禁止字符串 `startsWith`；
  2. scheme、host、port 三者都要对上（port 缺省按 scheme 推导）；
  3. `*` 只允许出现在 host 最左一段，且**锚定整段**（`*.a.com` 不匹配 `a.com`）；
  4. 默认拒绝私有网段（10/8、172.16/12、192.168/16、169.254/16、fc00::/7、
     `localhost`、`127.0.0.0/8`、`::1`），除非规则里显式写了该 IP；
  5. 不跟随跨 host 重定向；跟随则对最终 URL 二次校验。

**Drivers**：
- 当前 `allowedHosts` 默认 null = 不限制，grain_video 从未使用 →
  白名单分支永不生效（已核实）。
- 开源框架里「默认全开」是不可接受的（Deno/SECURITY.md 都指向默认拒绝）。

**Consequences**：
- ⚠️ **破坏性**：现有插件未声明 permissions，v1 宿主会拒绝 —— 提供
  `GrainHostPolicy.compatV02()` 作为过渡开关（同时覆盖 capabilities 与 permissions），并在 v1 发布说明中标注。
- ✅ SSRF 白名单从「可选」变成「默认生效」。

---

### 决策 G：实例锁 —— 每实例独立锁替代全局写锁

**Decision**：`ARRAY: RwLock<GlobalState>`（`api.rs:21`）改为
`REGISTRY: RwLock<HashMap<u32, Arc<RwLock<Instance>>>>`，调用只锁目标实例。
`with_module_mut` 的 `unsafe transmute`（`api.rs:670-676`）在 per-instance 锁下
重新评估：能否用 `&'a mut` 泛型替代 `'static` 泄漏。

**Drivers**：
- 当前一把全局写锁让**所有插件**的普通调用互斥（跨插件串行化）。
- `unsafe transmute` 是主要 UB 风险区；epoch trap 走 unwind 时可能留下悬垂引用（§10.4）。

**Alternatives considered**：
- *保持全局锁*：简单，但开源后多插件场景会成为明确瓶颈。
- *完全移除 CallStack*：会破坏「宿主回调里再调 wasm」的能力（`grain_http_request`
  的同步语义依赖它）。

**Consequences**：
- ✅ 跨插件调用可并行；UB 面收窄。
- ⚠️ `CallStack` 的语义需要重写（重入路径不再复用全局锁）。
- ⚠️ 这是**安全前置条件**，必须在阶段 1 的异步化之前或同批完成（§10.4）。

### 决策 F：构建流程 —— 用 cargo feature 替代 `cp` 覆盖

> ⚠️ **本节已被 §16.1 / §16.2 推翻并重写**。原 `include!` 与 `--no-default-features`
> 方案均不成立（缺少 major 版本冲突分析、frb pseudo 不展开 include）。采用 §16.1 的拆 crate 方案。

**Decision**：拆成三个 crate，`build_android.sh` 只切 target、不切源码：

```
native/runtime-core/      # types / external / config 基类 / frb 骨架（共享）
native/runtime-wasmtime/  # wasi-common 14.0.4 + cap-std 2.0.2
native/runtime-wasmi/     # wasi-common 2.0.2 + cap-std 0.26.1（armv7）
```

**为什么不能合并成一个 manifest**：`Cargo.toml:17-21` 与 `Cargo.wasmi.toml:19-21`
的 `wasi-common` / `cap-std` 是 **major 版本冲突**（14 vs 2、2.0 vs 0.26），
`StoreState.wasi_ctx` 只能有一个类型，同一 binary 里无法共存（§16.1）。

**为什么不能用 `include!`**：frb 的 pseudo 路径（`pseudo.rs:39` 只处理
`content.is_none()` 的 mod）**不会展开 `include!`**，会生成空绑定且**静默不报错**（§16.2）。

**Drivers**：
- `src/api.rs` 是构建产物这一事实**无法向开源贡献者解释**。
- 构建中断会留下错后端的"源码"，编译器报错指向错误的文件。

**Consequences**：
- ✅ 构建可重入；AC8 达成。
- ⚠️ 需要确认 `include!` 与 frb codegen 的兼容性（frb 扫 `mod api` 的宏展开）。
  备选：改为 `mod api;` + 在 `api.rs` 里 `#[path]` 分派。

---

## 4. 目标架构

```
┌──────────────────────────────────────────────────────────────┐
│ 消费方（App / 第三方）                                        │
│   PluginSource 抽象（引擎只定义接口，不实现分发）              │
└───────────────────────────────┬──────────────────────────────┘
                                │  wasm bytes + metadata
┌───────────────────────────────▼──────────────────────────────┐
│ 协议层  grain_engine/lib/src/protocol/                        │
│   · abi_version.dart     版本常量与校验                        │
│   · metadata.dart        schema 校验（含 capabilities/permissions）│
│   · error_envelope.dart  5 码信封编解码                        │
├──────────────────────────────────────────────────────────────┤
│ 能力层  grain_engine/lib/src/capability/                      │
│   · registry.dart        注册表                               │
│   · capabilities/{http,xpath,crypto,log,clock}.dart           │
│   · policy.dart          权限求交（插件声明 ∩ 宿主策略）       │
├──────────────────────────────────────────────────────────────┤
│ 运行时层  grain_engine/lib/src/runtime/                       │
│   · instance.dart        装载/校验/生命周期                   │
│   · pump.dart            take_result 轮询 + 真实超时          │
│   · sandbox.dart         epoch/fuel 配置下发                  │
│   · scheduler.dart       guest 调用调度（异步，不阻塞 isolate）│
├──────────────────────────────────────────────────────────────┤
│ 原生产物  native/runtime（wasmtime / wasmi，feature 分派）     │
│   · epoch ticker · 每实例锁（替代全局 ARRAY 写锁）             │
└──────────────────────────────────────────────────────────────┘
```

**职责边界**：协议层不知道能力实现；能力层不知道运行时调度；运行时层不知道
分发来源。三者用接口解耦，可单独单测（尤其协议层可脱离 WASM 跑）。

---

## 5. 实施阶段

> **实施状态（2026-12-08）**：阶段 0 / 0.9 / 1 / 2 / 3 已实现并交付（发布说明见
> `release-notes/v1.1.0.md`）；阶段 4 部分完成（4.3 已实现，4.4 已写入
> `docs/abi.md`，4.5 不做）。
> 各表保留设计原文；与最终实现不一致处按下表与各阶段下方的注记为准。

| 阶段 | 状态 | 落点 |
|---|---|---|
| 0 止血 | 已交付 | — |
| 0.9 transmute / 每实例锁 | 已交付 | `native/runtime/src/api.rs`（`REGISTRY` 按实例加锁） |
| 1 中断与隔离 | 已交付 | epoch ticker、`ResourceLimiter`、1.4b 异步传输 |
| 2 协议 v1 | 已交付 | `lib/src/protocol/`、`docs/abi.md` |
| 3 能力层与权限 | 已交付 | `lib/src/capability/` |
| 4 工程化 | 部分 | 4.3、4.4 已交付；4.5 不做 |

### 阶段 0：止血（**不独立发布**，只改不进入待重写区域的修补）

> Critic M11：阶段 0 改的 `host_runtime.dart` 正是阶段 1（pump）和阶段 3（删硬编码）
> 要重写的同一批文件，若独立发布会被后续覆盖。故它只是「开工前的确定性修补」，
> 随 v1 一起发布；**不承诺 1.0.x 独立版本**。新增 package version ↔ ABI version 映射见 §8。

| 步骤 | 文件 | 说明 |
|---|---|---|
| 0.1 | `lib/src/host_runtime.dart:238-247` | 修正 `usesGrainAbi` 漏检 `detail/watch/free_result`（文档与代码不一致） |
| 0.2 | `lib/src/host_runtime.dart:305,308` | `maxPendingHostResults`/`maxLogEntries` 改为构造参数 |
| 0.3 | `lib/src/host_runtime.dart:584-636,470` | 结果表改为**按 handle 超时回收**（不是给 xpath/md5 复制拒绝逻辑——那会把「泄漏+永久拒绝」扩大，见 Critic M4） |
| 0.4 | `lib/src/host_runtime.dart:85-90` | dio 超时改为可配置 |
| 0.5 | `docs/abi.md:1`、`host_runtime.dart:15`、`pdk/.../lib.rs:1` | 统一版本标注为 v0.2 |
| 0.6 | `.deps/` 分叉 | 改为：grain_engine 落补丁 → 发版 → bump `grain_video/.engine-version` → 重新 fetch（vendored 是 release 产物，不能直接回灌） |
| 0.7 | `pubspec.yaml:41-42` + `test/` | 新增 `flutter_test` dev_dependency 与 `test/` 骨架（当前**不存在**，§7 的单元测试落空） |
| 0.8 | `native/runtime/src/api_wasmtime.rs` + `docs/abi.md` | 补测试计数更正（pdk crate 5 项 / workspace 17 项，非计划原写的 10 项） |

### 阶段 1：中断与隔离（核心，1~2 周）

| 步骤 | 文件 | 说明 |
|---|---|---|
| 1.1 | `native/runtime/src/config.rs:181` | 实现 `epoch_interruption` 配置项 |
| 1.2 | `native/runtime/src/api.rs`（或新 `epoch.rs`） | EpochTicker 线程 + `set_epoch_deadline` |
| 1.3 | `lib/src/grain_wasm/src/...` | 暴露 epoch deadline 到 Dart |
| 1.4a | `native/runtime/src/api.rs:700-720` | `create_function` 增加可选 channel 参数（当前写死 `None`，只有 parallel 路径传 `Some`）；把 FunctionChannels 从「并行专用」提升为「任意 worker 可用」 |
| 1.4b | `lib/src/grain_wasm/src/wasm_bindings/_wasm_interop_native.dart:640-665` | Dart 主 isolate 补常驻服务循环：消费 `FunctionCall` → `executeFunction` → 回填。抄现有 parallel 实现的握手 |
| 1.4c | `lib/src/runtime/scheduler.dart` | 才把 `callFunctionHandleSync` 换成 `callFunctionHandle` |
| 1.4d | `native/runtime/src/api.rs` | `num_threads=1` 也建通道（wasmi 与单线程 wasmtime 都要能用） |
| 1.5 | `lib/src/runtime/pump.dart` | 超时改为 runtime 级 deadline（不再只保护 `await`） |
| 1.5b | `lib/src/host_runtime.dart:339` | `set_epoch_deadline` 必须在 `_guard()` 统一入口设，不能散落各调用点——`take_result`/`free_result`/`metadata_json` 全走 `callFunctionHandleSync`，漏一个就 **默认 deadline=0 立即 trap**（§16.3） |
| 1.6 | `example/harness` | 新增 AC1/AC2/AC3 三个判决项 |
| 1.9 | `native/windows-x64/*.dll` + `android/src/main/jniLibs/*/` | epoch 是**编译期插桩开关**，4 份已提交二进制必须整体重编并同步提交 |
| 1.7 | `native/runtime/` 目录重组 | **拆三个 crate**（runtime-core / runtime-wasmtime / runtime-wasmi，§16.1）；`build_android.sh` 只切 target，删掉所有 `cp`；wasmi 路径单独配 fuel |
| 1.8 | `native/runtime/src/api*.rs` | 接 `ResourceLimiter`：`memory_growing` 做增量配额；metadata 加 `maxMemoryBytes`（缺省 16 MiB）。wasmtime/wasmi 两后端 API 同名，共用一份实现（§11.2 修订 1） |

**实施注记**：

- **1.4b 的实现路径与原文不同**：最终没有走原稿的 `FunctionChannels` 提升路线，
  而是 guest 调用跑在 frb 线程池，宿主调用经 `HostCallEvent` 流回到主 isolate、
  用 `submit_host_result` 回填；`grain_event_wait` 由原生层在 worker 上直接应答。
  worker 线程执行期间仍持有**本实例**的锁（按实例分锁，不再全局），
  但主 isolate 全程不碰它，故原 §18.1 的跨线程死锁链条不存在。Dart 侧开关：
  `instantiate(offMainIsolate: true)`（默认）。
- **1.7 未按拆三 crate 落地**：wasmi 已决策不做（见 §19、`docs/engine-runtime.md`），
  双后端依赖冲突的前提随之消失，仓库保持单 manifest + 单 `src/api.rs`，
  用 `check_source_layout.sh` 防止旧后端副本混回。构建脚本已无 `cp`。
- **1.8 已落地**：`ResourceLimiter`（`MemoryLimiter`）在
  `native/runtime/src/api.rs`，默认 16 MiB（`config.rs` 的
  `DEFAULT_MAX_MEMORY_BYTES`），metadata `maxMemoryBytes` 可覆盖（AC9 有
  harness 用例）。

### 阶段 2：协议 v1（1 周）

| 步骤 | 文件 | 说明 |
|---|---|---|
| 2.1 | `docs/abi.md` | 新增 `abiVersion` / `capabilities` / `permissions`（三元组）/ `maxMemoryBytes` / `keyId` / `abi_info()` 规范 |
| 2.2 | `lib/src/protocol/metadata.dart` | metadata schema 校验（缺 abiVersion 按 v0 处理并警告） |
| 2.2b | `docs/abi.md` | **明确 v1 冻结范围**：核心协议（5 个导出 + 5 码信封 + handle 空间 + abiVersion + capabilities）冻结；宿主调用约定（import 同步/可挂起）**延后到 v1.1**，用 `capabilities[].callModel` 表达（§16.5） |
| 2.3 | `pdk/rust/crates/pdk/src/lib.rs:380-414` | `plugin_meta!` 现用 `stringify!`，塞不进嵌套对象 → 需支持 JSON 字面量语法（`permissions: { net: [...] }`）。这不是「加个字段」，是宏改造（§16.6 A4） |
| 2.4 | `grain_plugins/pdk-as/src/meta.ts` | AS PDK 同步支持 |
| 2.5 | `pdk/rust/plugins/*`（2 个）、`grain_plugins/plugins/*`（3 个） | 共 5 个插件补 `abiVersion: 1` + `capabilities` + `permissions`（注意两仓库数量不同） |
| 2.6 | `pdk/rust/crates/pdk/src/lib.rs:321-347` + `host_runtime.dart:435` | **新增** `last_error_for(handle)`（不是改 `last_error` 签名——那是破坏性变更）；`LAST_ERROR` 改 `HashMap<u32,i32>`；宿主优先新导出、回退旧（§16.6 A1） |

**实施注记**：2.1–2.3、2.5（`pdk/rust` 两个插件）与 2.6 已落地。2.6 的两条 pump
路径都支持（同步 `_errorPointer`、异步 `async_last_error`，后者在原生侧同样先试
`last_error_for` 后回退 `last_error`，AC17 覆盖）。2.4（AS PDK）与
`grain_plugins` 仓库的 3 个插件不在本仓库范围内，未随之更新。

### 阶段 3：能力层与权限（1 周）

| 步骤 | 文件 | 说明 |
|---|---|---|
| 3.1 | `lib/src/capability/registry.dart` | 注册表 |
| 3.2 | `lib/src/capability/capabilities/*.dart` | 6 个能力迁入 |
| 3.3 | `lib/src/capability/policy.dart` | 三元组匹配（scheme/host/port）+ host 最左段通配锚定 + 私有网段拒绝 + 跨 host 重定向二次校验 |
| 3.4 | `lib/src/host_runtime.dart` | 改为从注册表解析，删除硬编码数组 |
| 3.5 | `grain_video/lib/extension/plugin_manager.dart:305` | 传入 `GrainHostPolicy`（过渡期 `compatV02()`） |

**实施注记**：3.1–3.4 已落地（`CapabilityRegistry.standard()` 注册 6 个能力，
`host_runtime.dart` 改为按模块实际 import 装配，`grain_event_wait` 仍由宿主硬编码）。
3.5 在 grain_video 仓库，不在本次交付范围；`compatV02()` 也未按矩阵落地
（见 `docs/abi.md`「实现勘误」）。

### 阶段 0.9：消除 transmute + 每实例锁（**阶段 1 之前必须完成**，§10.4 / §18.4）

| 步骤 | 文件 | 说明 |
|---|---|---|
| 0.9.1 | `native/runtime/src/api.rs:723-770` | **先**：让 `_create_function` 的 import 闭包显式下传 `Caller`，删除把 `StoreContextMut` 存进 `CallStack` 的 transmute（`:784-789`）——消除 transmute 的**来源** |
| 0.9.2 | `native/runtime/src/api.rs:21,658-681` | **后**：全局 `ARRAY` 写锁改按实例分锁。顺序不可反：先换锁会因重入锁同一把非重入 Mutex 而**死锁**（§16.4） |
| 0.9.3 | harness | 两个插件并发调用的压力测试（当前全局锁下应观察到串行化） |

### 阶段 4：工程化（收尾，3~5 天）

| 步骤 | 文件 | 说明 |
|---|---|---|
| 4.1 | — | （已移入阶段 0.9，见 §18.6 B4） |
| 4.2 | — | （已移入阶段 0.9） |
| 4.3 | `lib/src/runtime/instance.dart` | 单插件卸载、连续 trap 熔断（3 次后拒绝调用） |
| 4.4 | `docs/abi.md` | 标注 v1 冻结与兼容承诺 |
| 4.5 | `.github/workflows` | 增加 native 构建矩阵（wasmtime/wasmi 双后端） |

**实施注记**：

- **4.3 已实现**，落点不是计划里的 `lib/src/runtime/instance.dart`（该文件不存在），
  而是 `lib/src/lifecycle.dart` 的 `PluginCircuitBreaker` /
  `PluginCircuitBreakerRegistry`（默认连续 3 次 trap 后 `CircuitOpenError`，
  同名插件共享状态，既有根包单测 `test/lifecycle_test.dart`）。单插件卸载仍在
  `host_runtime.dart` 的 `dispose()`。
- **4.4 已实现**：`docs/abi.md` 顶部与「ABI v1」节写明冻结范围与兼容承诺。
- **4.5 未做**：wasmi 已决策不做（§19、`docs/engine-runtime.md`），构建矩阵只剩
  wasmtime 单后端，故按原计划（双后端矩阵）没有可建的对象。`.github/workflows`
  已有 `rust.yaml`（`check_source_layout.sh` / fmt / clippy / cargo test）与
  `dart.yaml`（两套测试），`release.yml` 另有「已提交 dll/.so 是否落后于
  `native/runtime` 源码」的校验；缺的是**跨平台原生重编**（Android / Windows
  产物仍靠本地 `build_android.sh` 与 `cargo build` 后提交）。

---

## 6. 风险与缓解

| 风险 | 影响 | 缓解 |
|---|---|---|
| R1：frb 异步路径与 `include!` 宏不兼容 | 阶段 1/1.7 被卡 | 先在分支上做 1 天 spike；备选保留 `mod api;` + `#[path]` |
| R2：epoch 在 wasmtime 下与 fuel 共存有竞态 | 偶发误杀 | 只启用 epoch 时把 fuel 设为极大值；两者不同时参与判定 |
| R3：permissions 默认拒绝导致现有插件全部失效 | 用户升级后所有插件消失 | 过渡开关 `compatV02()` + v1 发布说明 + 插件先发版再升引擎 |
| R4：异步调用改变 `last_error` 时序 | 并发错误串扰 | 决策：v1 同时把 `last_error(handle)` 改为带 handle 版本 |
| R5：跨线程调用开销超预期 | 每次调用变慢 | 阶段 1 前置微基准，若 > 1ms 则退回同步 + 只做 epoch |
| R6：wasmi 无 epoch，armv7 体验割裂 | 文档需要解释 | 明示差异；跟踪上游 |

---

## 7. 验证计划

### 单元

- `test/protocol/metadata_test.dart`：schema 校验、缺字段、abiVersion 不匹配。
- `test/capability/policy_test.dart`：通配域名、端口、求交、空声明。
- `test/runtime/pump_test.dart`：超时语义（用假 guest 桩，不跑 wasm）。
- Rust：`cargo test -p grain-pdk`（现有 **5** 项；workspace 全量 **17** 项）+ 新增 epoch 配置单测。

### 集成（harness 判决项扩展）

| 新增项 | 断言 |
|---|---|
| [9] 时间超时 | `spin()` 在 2s + 2×tick（100ms）内 trap；期间 `Timer.periodic(16ms)` 的 tick 数 > 100 |
| [10] 大页面解析预算 | 1.55 MB 播放页解析成功（0.78 亿 fuel，不 trap） |
| [11] ABI 版本拒绝 | 构造 `abiVersion: 2` 的 wasm，装载抛 `AbiError` |
| [12] 能力缺失拒绝 | 声明 `capabilities: ["http"]` 但 import md5，装载失败 |
| [13] 权限白名单 | 声明 `net:["a.com"]` 请求 `b.com`，错误含 `host not allowed` |
| [14] 中断后恢复 | 超时后再装新实例，`latest` 成功 |

### 端到端

- `grain_plugins` 三个真实插件（360zy/vdm8/dushe3）在 v1 宿主全流程跑通。
- dushe3 用真实 cookie 跑 detail/watch（已有 `dushe3_live_test.dart` 可复用）。

### 可观测性

- 每次调用记录：耗时、fuel 消耗、epoch 轮次、中断原因。
- `GrainPlugin.logs` 增加结构化字段（当前只有字符串）。
- 导出指标接口 `GrainPlugin.stats`（调用次数/失败次数/平均耗时/峰值 fuel）。

---

## 8. 兼容性承诺（写进文档）

| 变更类型 | 承诺 |
|---|---|
| ABI 导出/import 增减 | 需 major 版本（v1 → v2），宿主同时支持 N 与 N-1 |
| metadata 新增可选字段 | minor，宿主忽略未知字段 |
| 能力新增 | minor，插件需在 capabilities 声明 |
| 错误码新增 | minor，未知 code 归入 `plugin` |
| `last_error` 签名变更（新增 `last_error_for(handle)`） | **major**，v1 破坏性；过渡期宿主先试新导出、失败回退旧签名 |
| 运行时内部实现 | 不承诺 |

---

## 9. 变更日志（本文）

| 轮次 | 变更 |
|---|---|
| draft-1 | 初稿：四层架构、6 条 ADR、4 阶段实施 |

---

## 10. 技术核实结果（本轮实测/读码确认）

以下 5 条是设计前逐一核实过的，其中 2 条推翻了初稿的乐观假设。

### 10.1 异步调用路径确实存在，但**不能直接切**

- `lib/src/grain_wasm/src/rust/api.dart:114` 有 `Future<List<WasmVal>> callFunctionHandle(...)`。
- frb 2.12 的 Normal 模式确实**跑在线程池**：`flutter_rust_bridge-2.12.0/src/handler/implementation/executor.rs:65` `self.thread_pool.execute(...)`。
- **但**：guest 跑在 worker 线程后，它会同步调用 `grain_http_request` 等 6 个 host import，
  而那些 import 是 `ffi.Pointer.fromFunction` 注册的 **Dart 函数指针**
  （`_wasm_interop_native.dart:307-308`）。Dart 的 FFI 回调只允许在所属 isolate 线程执行，
  跨线程直接调用是未定义行为。
- 项目里已有正确解法：`api.rs:242-267` 的 `FunctionChannels`——worker 把调用
  经 mpsc 发回主线程，主线程执行 Dart 回调后回填。
- **结论**：决策 C 的「阶段 1」必须**同时**启用 `num_threads` 通道模式，不能只把
  `callFunctionHandleSync` 换成 `callFunctionHandle`。而 `num_threads` 当前要求 `>1`
  且 wasmi 不支持（`api_wasmi.rs:102-106`）。
  → 计划需补：为「单 worker + 通道」增加模式，或接受 `num_threads=2`。

### 10.2 epoch 是**粗粒度**中断，与 fuel 语义不同

wasmtime 14 文档原文（`store.rs:955-960`）：

> This setting is intended to allow for **coarse-grained interruption, but not a
> deterministic deadline** of a fixed, finite interval. For deterministic
> interruption, see the "fuel" mechanism instead.

- epoch 只在插桩代码的**检查点**生效，不保证精确到毫秒。
- `set_epoch_deadline(n)` 的语义是「再经过 n 次 `increment_epoch()`」，
  ticker 100ms 一次 → n=150 约 15s，但**实际可能更晚**。
- 默认 deadline = 0 会**立刻 trap**（`store.rs:931-933`），所以必须显式设置。
- **结论**：AC1 的「`timeout × 1.2` 内终止」对 epoch 过严，应改为
  「≤ timeout + 2 个 tick 周期」并在文档写明「软实时」。

### 10.3 异步 frb 路径需要 `async_support`

- `out_of_fuel_async_yield`（`store.rs:905`）的文档写明：非 async config 下会 panic。
- 当前 `config.rs:177,289` 的 `async_support` 仍是注释。
- **结论**：若要用「fuel 分批注入 + async yield」做细粒度协作式让出，必须先开
  `async_support`，这会牵动 wasmtime 的 async executor。**v1 不采用此路径**，
  避免复杂度爆炸（已写入计划 R2）。

### 10.4 全局写锁与 epoch 的组合风险

- `api.rs:21` 的 `ARRAY: RwLock<GlobalState>` 是所有实例共用的一把锁。
- 若 guest 在持锁期间被 epoch trap，锁会随 panic 释放（Rust 保证），但
  `CallStack` 里 `unsafe transmute` 的 `'static` 生命周期（`api.rs:670-676`）
  可能在 unwind 路径留下悬垂引用。
- **结论**：阶段 4 的「每实例锁」不是优化项而是**安全前置条件**，
  建议从阶段 4 提前到阶段 1 之后立即做。

### 10.5 现有文档的三个版本号互不一致（已确认）

`docs/abi.md:1` = v0.2；`lib/src/host_runtime.dart:15` = v0.1；
`pdk/rust/crates/pdk/src/lib.rs:1` = v0.1。阶段 0.5 必须先修。

---

## 11. 开源框架对照与设计校准（2026-12 调研）

### 11.1 关键事实

| 事实 | 出处 | 对本项目的影响 |
|---|---|---|
| Extism 的 ABI = **bytes in / bytes out + 按名字动态 call** | extism.org/docs/concepts/plug-in | 比我们「11 个固定导出」更通用；可作为 v2 的简化方向参考，但 v1 不改 |
| Extism 用 **epoch + timer 线程**做超时，用 **fuel** 做指令预算 | github.com/extism/extism runtime/src/plugin.rs | 与我们决策 B **完全一致**，方案已被生产验证 |
| Extism 用 **自定义 ResourceLimiter** 限内存 | runtime/src/current_plugin.rs | 我们**没有**内存上限，需补（新发现） |
| Extism `allowed_hosts` **只匹配 host，不校验 scheme/port** | runtime/src/pdk.rs | 已知坑，我们要做得更好 |
| Fermyon Spin 用 **`scheme://host:port` 三元组** | spinframework.dev/manifest-reference | **应照抄**，替代我们只匹配 host 的白名单 |
| Spin 的「**依赖默认无权限**」 | 同上（`dependencies_inherit_configuration=false`） | 插件组合时的权限放大防护，v1 可推迟 |
| Deno 权限模型：默认拒绝 + **作用域化授权** + deny 覆盖 allow + 运行期 revoke | docs.deno.com/runtime/fundamentals/security/ | 我们的 permissions 设计应带作用域而非布尔 |
| **wasmi 完全没有 epoch**（Config/API 中 epoch 出现 0 次） | docs.rs/wasmi/latest/wasmi/struct.Config.html | 确认 armv7 只能靠 fuel 折算，计划 §3 决策 B 的判断正确 |
| wasmtime 文档明确 epoch 是 **coarse-grained**、fuel 才是 deterministic | docs.rs/wasmtime/.../struct.Config.html | 与 §10.2 一致，AC1 已按软实时改 |
| Extism **没有 ABI 版本协商**（只有 `extism_version()` 字符串） | 同上 | 这是它被点名的短板 —— 我们加 `abiVersion` 是**优于**它的设计 |
| Dart 的 Component Model 工具链截至 2026-12 仍标记 **experimental**（需 Dart 3.14+ / Wasmtime 47+） | component-model.bytecodealliance.org/language-support/.../dart.html | **强化了决策 A 否决 Component Model 的依据** |
| Krustlet 已停止维护 | github.com/krustlet/krustlet | 明确不作为参考 |

### 11.2 因此对计划的 4 处修订

**修订 1（新增 P0 安全项）：内存上限 + ResourceLimiter**

原计划没有「限内存」。Extism 与 wasmtime 官方都强调：**bulk memory 指令只在检查点检查一次 epoch**，
一条超大 `memory.copy` 无法被时间超时抢占，必须靠内存上限兜底。

```
新增阶段 1.8：native/runtime 接 ResourceLimiter
  · wasmtime: Store::limiter(limiter)，memory_growing 做增量配额
  · wasmi: 同名 trait，API 一致
  · metadata 增加 "maxMemoryBytes"，缺省 16 MiB
```
对应新验收标准 AC9（见 §2 追加）。

**修订 2（改写决策 E）：权限从「host 列表」升级为「三元组」**

Spin 的做法优于 Extism，方案改为：

```jsonc
"permissions": {
  "net": ["https://www.dushe3.app:443", "https://*.dushe3.app:443"]
}
```
- 三元组（scheme + host + port），支持 `*` 通配但**锚定整段 host**
- 空列表 = 全禁（与 Extism/Spin 一致，不再有 `null = 不限制`）
- URL 必须 `Uri.parse` 后匹配，禁止字符串 `startsWith`
- 拒绝私有网段（10/8、172.16/12、192.168/16、169.254/16、fc00::/7），除非显式放行
- 跨 host 重定向不跟随（或跟随后二次校验）

**修订 3（新增 P1）：插件组合时的「依赖默认无权限」**

v1 不实现多插件组合，但**在 metadata schema 里预留** `"dependenciesInheritPermissions": false`，
默认 false。避免未来加组合能力时权限被隐式放大。

**修订 4（明确不做）：不引入 cosign**

调研指出 cosign keyless 适合「公网分发 + OIDC 身份」。我们现状是 Ed25519 + 自建 Release，
且分发不在引擎内（决策 3）。**v1 保持 Ed25519，但在 manifest schema 里预留 `keyId` 字段**
便于未来做密钥轮换与吊销，不改签名算法。

### 11.3 被调研推翻/强化的判断

| 原判断 | 调研结论 |
|---|---|
| 决策 A：不迁 Component Model | **强化** —— Dart 工具链仍 experimental，需要 Dart 3.14+ / Wasmtime 47+ |
| 决策 B：epoch 为主 fuel 兜底 | **强化** —— Extism 生产环境就是这么做的 |
| 决策 E：permissions 声明式 | **需修订** —— 从 host 列表改为 scheme://host:port 三元组 |
| 无内存限制（计划未提及） | **需补** —— 这是真实漏洞，且是唯一能防 bulk memory 攻击的手段 |
| 自研 ABI vs Extism 的 bytes-in/out | **v1 不改** —— 现有 11 导出的语义更丰富（结构化 metadata、多入口），迁移成本大于收益 |

### 11.4 与 Extism 的架构差异（写进 README 便于对外解释）

| 维度 | Extism | grain_engine |
|---|---|---|
| ABI | bytes in/out，按名字动态 call | 固定 11 导出 + JSON 结果契约 |
| 异步 | 无（同步字节模型） | handle + take_result 轮询（支持多步 HTTP 状态机） |
| ABI 版本协商 | ❌ 只有版本字符串 | ✅ v1 加 `abiVersion` |
| 权限粒度 | host only | scheme://host:port 三元组 |
| 宿主语言 | 16+ | Dart（Flutter）← 这是我们的差异化价值 |
| 内存上限 | ✅ ResourceLimiter | ❌ 待补（v1） |

**结论**：我们与 Extism 的定位不同 —— 它是通用 WASM 插件运行时，我们专注 Flutter。
**差异化的关键不是 ABI 更先进，而是「异步状态机 + Flutter 原生集成」这两点**，
设计应强化这两点而非在通用能力上追平。

---

## 12. 评审结果与修订（Round 1）

> Critic 裁决 **REVISE**（3 CRITICAL / 12 MAJOR）。以下 3 条 CRITICAL 已由我逐条读码复核，**全部成立**，计划据此修订。

### 12.1 CRITICAL-1：fuel 数值自相矛盾，会重新引入 D1

**问题**：计划同时写了「PoW 需 10.25 亿 fuel / 80ms」（≈1.28e10 fuel/s）、
「fuel: 5e9 兜底」、「wasmi 1.5e9 够跑 100s」（≈1.5e7 fuel/s）。三组数值互相差 100 倍，
按 5e9 算 0.39s 就耗尽 —— 反而把「>0.4s 的合法解析」掐死，正是 D1 要消除的缺陷。

**复核**：`grain_plugins/plugins/dushe3/rust/src/lib.rs:28-31` 注释明确写
「10 亿 fuel vs 宿主 1 亿预算，**不参与发布产物**」，且 `__bench_pow` 的搜索上限只有
`2_000_000`（同文件 1082 行）—— 也就是说**PoW 从来就不是插件路径，只是可行性实验**。

**修订**：
1. **从 P0 移除 PoW 需求**。产品路线是用户填 cookie，插件不自解挑战（已在
   dushe3 README 定案）。AC3 删除，改为「1.5 MB 页面解析在默认预算内完成」——
   这个需求有真实数据支撑（实测 0.52 亿 fuel）。
2. 明确**唯一权威预算表**（新增 §12.4），所有数值必须从这张表引用，禁止散落。

### 12.2 CRITICAL-2：决策 A 的「零改动」承诺与 D/E/R4 直接矛盾

**问题**：A 说「现有插件零改动可运行」，但 E 说「未声明 permissions 会被拒」、
D 说「缺 capabilities 拒绝装载」、R4 说「last_error 改带 handle 签名」。
三者任一落地，现有 3 个插件都装不上；而过渡开关 `compatV02()` 同时覆盖 capabilities 与 permissions，
不覆盖 capabilities。

**复核**：确认。`host_runtime.dart:238-247` 的 `usesGrainAbi` 只校验导出，
不校验版本/能力；一旦按 D 的 fail-closed 实现，旧插件必失败。

**修订**：把「零改动」降级为**明确的兼容矩阵**（新增 §12.5），并要求：
- 过渡模式 `GrainHostPolicy.compatV02()`：同时放行「未声明 capabilities」
  与「未声明 permissions」，但**默认关闭**，需显式开启并在日志里 warn。
- `last_error(handle)` 列为 **v1 破坏性变更**，写进 §8 兼容承诺表。
- v1 发布说明必须写：「升级引擎后需重发插件（补 abiVersion/capabilities/permissions），
  或显式开启 compatV02 过渡模式」。

### 12.3 CRITICAL-3：异步路径会崩在第一个 host import 上

**问题**：计划写「改用异步 `callFunctionHandle` 解除阻塞」。但我复核了
`api.rs:700-720` 的 `create_function` —— 它调 `_create_function(..., None)`，
**worker_channel 传的是 None**。只有 `call_function_handle_parallel` 路径
（`api.rs:377` 附近）才传 `Some(channel)`。

后果：走 frb 线程池后，guest 触发 `grain_http_request` 时，
`_create_function` 里的 `worker_channel == None` 分支会**直接在 worker 线程执行
`execute_function`**，即跨线程调用 `ffi.Pointer.fromFunction` 注册的 Dart 回调
（`_wasm_interop_native.dart:307`）→ 未定义行为 → 崩溃。

**修订**：阶段 1 拆成三步，明确顺序：
| 新步骤 | 内容 |
|---|---|
| 1.4a | **抽象 host-call 通道**：把 `api.rs:242-267` 的 FunctionChannels 从「并行专用」提升为「任意 worker 可用」；`create_function` 增加可选参数，非并行路径也能拿到 channel |
| 1.4b | **Dart 侧补服务循环**：主 isolate 常驻消费 `FunctionCall` → 执行 `_References.executeFunction` → 回填结果（抄 `_wasm_interop_native.dart:640-665` 的 parallel 实现） |
| 1.4c | 才把 `callFunctionHandleSync` 换成 `callFunctionHandle` |
| 1.4d | 为 `num_threads=1` 也建通道（wasmi 与单线程 wasmtime 都要能用） |

并新增 **R7**：若 frb 的同步/异步混用导致 `_WasmFunction.call` 签名不兼容，
回退方案是「保持同步调用 + 仅启用 epoch」——此时 AC2（不阻塞）降级为
「单次调用 < 200ms 时无感知卡顿」，并在文档明示。

### 12.4 权威预算表（唯一事实来源）

**按后端分两张表，不要混用。**

#### A. wasmtime 后端（arm64 / x86_64 / 全部桌面）

| 项 | 设定值 | 依据 |
|---|---|---|
| 中断主控 | **epoch deadline = 150 tick** | 15s / 100ms |
| epoch ticker 周期 | 100ms | 精度/开销平衡点 |
| fuel | **不启用**（`consumeFuel: false`） | 有 epoch 时 fuel 只会抢在前面误杀；关闭即消除该风险 |

#### B. wasmi 后端（armv7，无 epoch）

| 项 | 设定值 | 依据 |
|---|---|---|
| 中断主控 | **无可用机制** | wasmi 无 epoch（fuel 曾被认为会 abort 进程，该判定后于 2026-12-07 被 vendored 补丁推翻；wasmi 后端已决策不做） |
| v1 策略 | **不做中断限制** | 只在插件可信时装载；文档明示「跑飞会崩溃」。该后端最终未实施（§19 / `docs/engine-runtime.md`） |

#### C. 与消费方对齐

- **（v1 新增，需实现）** `GrainOptions.defaultPerCallFuel` = 2e8（wasmtime 用）；wasmtime 场景传 `consumeFuel: false`。
- grain_video 的 `_perCallFuel = 100000000`（`plugin_manager.dart:59`）**必须改为引用同一常量**；
  或按插件 metadata 的 `maxMemoryBytes`/后端能力选择。
- 规则：任何 fuel/timeout 数值只能出自本表，代码里禁止出现裸数字。

### 12.5 v0.2 → v1 兼容矩阵

| 插件状态 | 默认行为 | compatV02 模式 |
|---|---|---|
| 无 abiVersion（v0.2 旧插件） | 拒绝，错误提示升级 | 按 v0.2 处理 + warn |
| 有 abiVersion: 1，无 capabilities | 拒绝（fail-closed） | 放行，按「全部已注册能力」处理 + warn |
| 有 capabilities 但无 permissions | 拒绝 | 放行，按「宿主策略」处理 + warn |
| 完整声明 | 正常 | 正常 |

**compatV02 的退出条件**：该模式必须在 v1.1 移除，
届时旧插件必须已重发；CI 增加「compatV02 使用时长」告警。

### 12.6 其余 MAJOR 修订（摘要）

| # | 问题 | 修订 |
|---|---|---|
| M1 | `cargo ndk --features wasmi` 不会关 default 的 wasmtime | 改为 `--no-default-features --features wasmi`，且两后端依赖改 optional；AC8 的 grep 从 `cp.*api_` 改为 `cp ` |
| M2 | D4 无 ADR | 补决策 G（每实例锁），从阶段 4 提到阶段 3.5，并给出 `HashMap<u32, Arc<RwLock<..>>>` 具体形态 |
| M3 | `last_error` 无 handle 维度无落地 | 阶段 2 增加 2.6：`last_error(handle)` 迁移 + 旧签名兼容期（宿主先试新后试旧） |
| M4 | 结果表「满后永久拒绝」根因未修，0.3 反而扩大 | 0.3 改为「按 handle 超时回收」，不复制拒绝逻辑 |
| M5 | AC 追溯缺口 | 补 AC11~AC14（见 §12.7），AC6/AC8 写成 CI 断言 |
| M6 | AC 未限定后端 | 全部 AC 标注「wasmtime 后端」；wasmi 的 AC1/AC2 标注 N/A 并给降级标准 |
| M7 | AS PDK 无 custom section，fail-closed 时序不成立 | 明确「无 custom section → 按 v0 处理、跳过 fail-closed」 |
| M8 | 无 Engine 注册表，epoch ticker 无从驱动 | 1.1 拆为「加 Config 字段 + 重生成 frb + 全局 Engine 注册表」；ticker 遍历注册表 |
| M9 | 无 test/ 目录、无 flutter_test、测试计数错 | 阶段 0 补 `flutter_test` + `test/` 骨架；计数更正为「pdk crate 5 项 / workspace 17 项」 |
| M10 | vendored 分叉不可直接回灌 | 0.6 改为「grain_engine 落补丁 → 发版 → bump `.engine-version` → 重新 fetch」 |
| M11 | 「一次设计到位」与「阶段 0 独立发布」冲突 | 阶段 0 降级为「不独立发布，只做不影响待重写区域的修复」；新增 package version ↔ ABI version 映射表 |
| M12 | 2.3 指错 crate | 改为 `pdk/rust/crates/pdk/src/lib.rs:380`（`macro_rules! plugin_meta`） |

### 12.7 新增验收标准

| # | 标准 | 验证方式 |
|---|---|---|
| AC11 | `last_error` 并发隔离：两个任务同时失败，各自取到自己的错误 | 单测：启动 2 个 task，交错 poll，断言错误不串 |
| AC12 | 结果表按 handle 回收：插件发 N 个请求只消费一半，表不永久满 | 单测：发 100 个只消费 50，再发新请求应成功 |
| AC13 | 熔断：连续 3 次 trap 后拒绝调用，且错误码可区分 | 单测：连调 4 次，第 4 次抛 `CircuitOpenError` |
| AC14 | wasmi 后端降级语义：无 epoch 时靠 fuel 熔断 | harness 在 armv7 模拟（或用 feature 强制 wasmi）跑 spin，断言按 fuel 熔断 |

---

## 13. Pre-mortem（假设 v1 已上线并失败）

### 失败场景 1：权限默认拒绝导致用户集体卸载

**如何发生**：v1 发布 → 用户升级 App → 三个插件全部装载失败（未声明 permissions）
→ 插件列表空白 → 用户以为 App 坏了 → 差评/卸载。
**根因**：`compatV02()` 默认关闭。我在 §12.5 写了「需显式开启」，但**没定义谁在
什么时候开启** —— App 不开启就等于默认全挂。
**预防**：
1. v1 发布时**强制**要求 grain_video 传 `compatV02: true`，并把这条写进
   `grain_video` 升级 checklist（不是可选）。
2. 增加「装载失败率」遥测：连续 3 个插件装载失败时，App 弹「插件需要更新」引导。
3. 发布顺序**必须是**：先发 5 个插件 → 等 1 周 → 再发引擎。

### 失败场景 2：异步化引入的死锁让 App 随机卡死

**如何发生**：1.4a 把 host-call 通道给普通路径后，guest 在 worker 线程阻塞等 channel，
Dart 主 isolate 的服务循环若因异常退出（比如某次 `executeFunction` throw），
worker 永远等不到回填 → 调用挂起 → pump 超时 → 但 worker 线程泄漏，几次后线程池耗尽。
**根因**：Dart 侧服务循环缺少「异常也必须回填」的保证。
**预防**：
1. 服务循环用 `try/finally` 保证任何路径都回填（成功、异常、超时）。
2. 通道加超时：worker 侧 `recv_timeout`，超时返回错误而非无限等。
3. harness 增加「连续 50 次失败调用后，仍能正常调用」的压测。

### 失败场景 3：epoch ticker 在低端设备上耗电/抖动

**如何发生**：每 100ms 一次 `increment_epoch()` 是原子操作 + 唤醒检查点。
在 Android 上若 App 后台仍保持引擎装载，ticker 线程持续运行 → 耗电告警。
**根因**：ticker 是全局常驻线程，没有「无活动时暂停」的机制。
**预防**：
1. ticker 按需启动：只有存在进行中的调用时才运行，空闲 5s 后休眠。
2. 或改为「启动调用时设定 deadline，调用返回时取消 timer」按调用生命周期的 timer
   （Extism 就是 `TimerAction::Start`/`Stop` 模式）。
3. 增加电池影响评估：后台静置 10 分钟，验证 ticker 不占 CPU。

---

## 14. 修订后自检（对照 Critic 的升级条件）

| Critic 升级条件 | 状态 | 落点 |
|---|---|---|
| C1 预算数值统一且可复现 | ✅ | §12.4 权威预算表；AC3 改为解析预算（PoW 移出 P0） |
| C2 兼容承诺改写并与 compatV02 覆盖面一致 | ✅ | §12.5 兼容矩阵 + compatV02 覆盖 capabilities 与 permissions 两侧 |
| C3 给出宿主回调握手设计 | ✅ | 1.4a~1.4d 四步，明确 `create_function` 当前传 `None` |
| 补 AC6/AC8 与 P1 三项测试 | ✅ | AC11~AC14；AC6/AC8 改为 CI 断言 |
| 修 2.3/构建命令/测试脚手架 | ✅ | 2.3 改 crate 路径；`--no-default-features`；0.7 补 test 骨架 |
| D4 无 ADR | ✅ | 新增决策 G |
| M1~M12 全部 | ✅ | §12.6 对照表 |

## 15. 仍未解决（Round 2 待评审）

1. **决策 A 的「Component Model 6 个月」已删除**（无来源），改为引用调研实测：
   Dart 工具链 experimental，需 Dart 3.14+ / Wasmtime 47+（有官方文档出处）。
2. **Isolate 备选的障碍描述**已按 Critic 修正：真正的障碍不是「frb 不支持多 isolate」
   （未验证），而是「回调线程亲和性」（有代码证据）。C 的阶段 3 推迟理由改为后者。
3. **PoW 需求是否彻底移除**：我在 §12.1 移出了 P0，但保留 `pow.rs` 作为 bench 工具。
   若后续想让插件自解 challenge：宿主侧已不再阻碍——任何状态码的响应（含正文）
   都原样交给插件（见 `docs/abi.md`「任何状态码都是成功往返」），算力预算由调用方
   的 `perCallFuel` 决定（逐调用补充，2026-12-08 修复）；站点特异的求解逻辑留在
   插件内，引擎不新增能力。
4. **可观测性缺 AC**：§7 列了指标但无断言，Round 2 需补。

### 15.5 wasmi 的 fuel 折算 —— 已作废

> **实施结论（2026-12-08）**：wasmi 后端最终**决策不做**，armv7 不随 v1 发布，
> 该分支不再需要任何折算或中断机制评估。

原写「4e9 ≈ 40s」的假设是 1e8 fuel/s，无依据（wasmtime JIT 外推）。

**§19 实测后这条彻底作废**：fuel 耗尽在 cdylib 下会 **abort 进程**，
所以 wasmi 上根本不能把 fuel 当作「熔断」手段。折算多少秒已无意义。
`§12.4 B` 已改为「v1 对 armv7 不做中断限制」。

> **后记（2026-12-07/08）**：上述 abort 判定被 vendored `C-unwind` 补丁推翻
> ——fuel 与 epoch trap 现在都可捕获。wasmi 分支结论不受影响：已决策不做。

---

## 16. 第二轮 Plan 评审：Architect 判 REJECT（**推翻两项核心设计**）

> 本条比 §12 更重要。§12 修的是「表述矛盾」，§16 修的是「设计本身不可实现」。
> 以下 5 条均已我本人读码复核。

### 16.1 【推翻决策 F】两后端**无法**用单一 Cargo manifest + feature 合并

**Architect 判断**：依赖 major 版本冲突，无法共存。
**我复核**：`Cargo.toml:17-21` 用 `wasi-common = "14.0.4"`、`cap-std = "2.0.2"`；
`Cargo.wasmi.toml:19-21` 用 `wasi-common = "2.0.2"`、`cap-std = "0.26.1"`。
Cargo 允许同一 crate 多版本共存，但**两个后端在同一 binary 里各自 `use wasi_common::...`**，
类型不同（`wasi_common 14` 的 `WasiCtx` ≠ `wasi_common 2` 的），`StoreState.wasi_ctx`
字段只能有一个类型 → **编译期直接冲突**。

**结论**：决策 F 的 `--no-default-features` 方案**不成立**。
**修订为方案 R-a（拆 crate）**：

```
native/
├── runtime-core/          # 共享：types.rs / external.rs / config 基类 / frb 骨架
├── runtime-wasmtime/      # wasmtime 后端（wasi-common 14）
└── runtime-wasmi/         # wasmi 后端（wasi-common 2）
```

- 每个 crate 一个 `Cargo.toml`，**永不 `cp`**（D5 解决）
- frb 的 `rust_input` 指向 `runtime-core`，两个后端 crate 分别生成绑定；
  或让 core 只暴露 trait，后端各自实现
- `build_android.sh` 只切 **target**（arm64→wasmtime crate，armv7→wasmi crate），不切源码

**代价**：需要重构 crate 划分（约 1 周），但这是**唯一可行**的方案。
原 `include!` 方案也要废弃（见 16.2）。

### 16.2 【否决 `include!`】frb 的 pseudo 路径**不展开 `include!`**，会静默漏扫

**我复核源码**：`flutter_rust_bridge_codegen-2.13.0/src/.../pseudo.rs:39`
```rust
if item_mod.content.is_none() {   // 只处理 `mod api;` 这种无 body 的
    modify_mod(item_mod, path)?;
}
```
`mod api { include!("api_wasmtime.rs"); }` 是 `content.is_some()` → **不会被展开** →
frb 看到 `crate::api` 里没有 `pub fn` → **生成空绑定且不报错**。

Architect 还指出：`#[path]` 备选同样坏（`modify_mod` 按 mod 名拼 `src/api.rs`，不读 `#[path]`）。

**结论**：16.1 的拆 crate 方案顺带解决此问题 —— core crate 里是**真实文件**，
不需要 include。

### 16.3 【关键】fuel 与 epoch 的插桩顺序：fuel **在前**

**我复核** `wasmtime-cranelift-14.0.4/src/func_environ.rs:2372-2383`：
```rust
fn translate_loop_header(...) {
    if self.tunables.consume_fuel { self.fuel_check(builder); }        // 先
    if self.tunables.epoch_interruption { self.epoch_check(builder); } // 后
}
```

**含义**：两者同时开启时，**fuel 先判定**。Architect 指出这抵消了 epoch 的 2-3x 性能优势
（官方 `config.rs:534-549` 明确 epoch-only 比 fuel-only 快 2-3 倍）。

**这验证了我在 §12.4 做的决定**：wasmtime 后端**关掉 fuel**。不是我保守，是必须。

**但 Architect 补充了一个我漏掉的约束**：`set_epoch_deadline` 的默认值是 **0**，
epoch 一开，任何**没设 deadline** 的调用会**立即 trap**（`store.rs:929-936`）。
而同步导出不止 4 个业务函数——`take_result` / `free_result` / `metadadata_json` /
`export` 全都走 `callFunctionHandleSync`，**每一个都要设 deadline**，否则 pump 第一轮就炸。

**修订**：阶段 1 增加 1.5b —— 在 `_guard()`（`host_runtime.dart:339`）这个统一入口里设 deadline，
而不是分散在每个 call 方法。这是唯一能保证不漏的位置。

### 16.4 【推翻阶段 4.1/4.2 的次序】per-instance 锁会**死锁**，必须先消除 transmute

**我复核** `api.rs:658-681` 的 `with_module_mut`：它先看 `CallStack` 栈顶（重入），
没有才取 `ARRAY.write()`。而 `execute_function`（`api.rs:774-817`）在调 Dart FFI 前
**又做一次 transmute**（`:784-789`）。

Architect 的判断：这个 transmute 是**承重结构**，不是全局锁的副产品：
1. **重入**：guest 在 import 里回调宿主 → 宿主 Dart 又调 `callFunctionHandleSync` →
   需要复用同一个 Store 的可变借用。
2. **跨线程转交**：parallel 路径里 worker 阻塞在 channel，主 isolate 的 servicer
   执行时靠 `CallStack` 栈顶拿到 **worker 的 store**。

如果简单把 `ARRAY.write()` 换成 per-instance `Mutex`，**重入路径会再锁一次同一把非重入锁 → 死锁**。

**修订**：阶段 3.5 的 3.5.1/3.5.2 顺序**反转**：
- 先做 3.5.1：**让 import 闭包显式下传 `Caller`**（`_create_function` 闭包本来就拿到），
  不再把 `StoreContextMut` 存进 `CallStack` → 消除 transmute 的来源
- 再做 3.5.2：per-instance 锁

原计划把两者并列是错的，会引导实现者做死。

### 16.5 【推翻决策 A 的一部分】v1 不能整体冻结 ABI

**Architect 的核心论证**：真正决定 ABI 形态的是**执行模型**。而 D2 的正确修法
（把 guest 移出主 isolate）会**重新定义「宿主 import 如何被同步调用」** ——
这正是当前 ABI 的核心假设（同步 NUL 字符串 import + 主线程 poll）。

在 C 未验证（armv7、回调线程、内存竞态）时冻结 A，会把「尚未证明能支撑异步
执行模型的同步 import ABI」钉死为 v1。

**修订（Architect 的 synthesis，我采纳）**：v1 只冻结**核心协议**，
把「宿主调用约定」显式延后：

| 层 | v1 是否冻结 | 内容 |
|---|---|---|
| 核心协议 | ✅ **冻结** | `alloc/dealloc/metadata_json/take_result/free_result`、5 码错误信封、guest handle 空间、`abiVersion`、`capabilities` |
| 宿主调用约定 | ❌ **延后到 v1.1** | import 是「同步阻塞 + 回填」还是「可挂起」；用 `capabilities[].callModel` 字段表达 |
| permissions | ⚠️ **可选，不默认拒绝** | v1 里为空 = 继承宿主策略 + 警告；默认拒绝推迟到 v2 |

这样既保留你的「一次设计到位」，又不把未验证的执行模型钉进协议。

### 16.6 其余采纳的修订

| # | 问题 | 修订 |
|---|---|---|
| A1 | `last_error(handle)` 是破坏性变更，与「冻结」矛盾 | 改为**新增** `last_error_for(handle)`，保留旧 `last_error()` |
| A2 | `abi_info()` 的价值判断反了（custom section 不可运行期篡改，它反而能说谎） | 降级为**可选诊断**，明确它不用于安全判定 |
| A3 | 内存配额缺失（我 §11 已补，Architect 再次确认是 P0） | 保留 §11.2 修订 1，升级为 P0 |
| A4 | `plugin_meta!` 用 `stringify!`，塞不进嵌套对象 | 2.3 增加「支持 JSON 字面量语法」的任务 |
| A5 | capabilities 与 permissions 冲突时谁优先未定义 | 定义：capabilities 决定**能否链接**，permissions 决定**能否调用**；两者都满足才放行 |
| A6 | AC8 可被绕过 | 改为「feature 切换前后 `frb_generated` 绑定逐字节一致」 |
| A7 | epoch 不能中断阻塞在宿主 import 里的 guest | 明确写入限制清单：epoch 只覆盖**纯计算**，HTTP 阻塞由 dio timeout 兜底 |
| A8 | 4 份已提交二进制需重编 | 阶段 1 增加 1.9：重编 `windows-x64/*.dll` 与 `jniLibs/*/` |
| A9 | 360zy 有 7 个轮换域名 | permissions 示例里明确列出 7 个，否则故障转移失效 |

---

## 17. 第二轮评审结论与下一轮前提

### 17.1 两轮评审的实质差异

| 轮次 | 评审者 | 裁决 | 核心问题性质 |
|---|---|---|---|
| 1 | Critic | REVISE | **表述矛盾**（数值、承诺、验收缺口） |
| 1 | Architect | **REJECT** | **设计不可实现**（依赖冲突、frb 不展开 include、锁会死锁、ABI 冻结时机错） |

Architect 的 REJECT **优先级高于** Critic 的 REVISE —— 前者说「这么写编译不过/会崩」，
后者说「这么写会返工」。本轮已按前者重写 §16。

### 17.2 被推翻的设计（不保留犹豫）

| 原设计 | 状态 | 替代 |
|---|---|---|
| 决策 F：单 manifest + feature 切换后端 | ❌ 不可行 | 拆三 crate（§16.1） |
| `include!` 替代 `cp` | ❌ 会静默漏扫 | 不需要（真实文件） |
| wasmtime 后端 fuel 兜底 | ❌ 抵消 epoch 2-3x 收益 | 关闭 fuel |
| per-instance 锁 + 保留 transmute | ❌ 会死锁 | 先消 transmute 再加锁（§16.4） |
| v1 整体冻结 ABI | ❌ 冻结未验证的执行模型 | 只冻结核心协议（§16.5） |
| permissions 默认拒绝 | ⚠️ 推迟到 v2 | v1 为空=继承+警告 |

### 17.3 计划里仍然成立的部分

- D1~D5 五个缺陷的诊断（全部源码可复现）
- 决策 B 的「epoch 为主」方向（Extism 生产验证）
- 决策 D 的能力注册表（解决硬编码 6 个 import）
- 决策 G 的每实例锁方向（仅次序需调整）
- §11 的内存配额（ResourceLimiter）
- §12.4 权威预算表（按后端分表）
- §13 pre-mortem 的三个场景

### 17.4 第三轮评审的前提（建议）

在进入第三轮前，**必须先做一个 spike**（不是写计划，是写代码验证）：

**Spike S1：单 worker + 通道桥可行性**
- 目标：证明 guest 在非主线程执行时，宿主 import 能通过通道回主 isolate 并正确回填
- 范围：`module_builder` 支持 `num_threads=1` + `Stream<FunctionCall>` + Dart servicer
- 验证：`spin()`（纯计算）、`grain_http_request`（宿主回调）、`take_result` 各跑通
- 平台：**桌面 + armv7 真机各一次**
- 产出：一份实测报告，决定 §16.5 的「宿主调用约定」到底选哪种

**Spike S2：拆 crate 的 frb 兼容性**
- 目标：证明 `runtime-core` 作为独立 crate 时，frb 能正确生成绑定
- 范围：建三个空 crate 骨架，跑一次 codegen
- 产出：确认 §16.1 方案可行

**Spike S3：epoch 在真实负载下的行为**
- 目标：验证 `set_epoch_deadline` 在 `_guard()` 统一设置后不漏
- 验证：故意漏设一个导出，确认会立即 trap（证明这个坑真实存在）

**这三个 spike 的结论会决定 v1 的设计，应该在第三轮评审前完成。**

> **实施结果**：S1（异步通道桥）已由 1.4b 的 `HostCallEvent` 传输取代并验证；
> S3（epoch 在统一入口设置）已落地；S2（拆三 crate）**随 wasmi 决策不做而取消**
> —— 双后端依赖冲突的前提消失，仓库保持单 manifest + 单 `src/api.rs`。

### 17.5 当前状态

- 计划文件：`docs/design/engine-v1-redesign.md`
- 状态：**已批准并实施**（2026-12-08）；S1 / S3 已完成，S2 取消（见上）；
  实测结论见 §19/§20 与 `docs/architecture.md` §7（M0 Spike 与参数）。
- 阶段完成情况见 §5 开头的状态表。

---

## 18. 第二轮 Critic：C3 修复方案本身有**死锁**（已核实并重写）

> 这是本计划最严重的一次发现。Critic 指出我 §12.3 给的 1.4a~1.4d **照抄会死锁**。
> 我读码确认成立，且比 Architect 的 §16.4 更具体。

### 18.1 死锁链条（逐行核实）

```rust
// api.rs:658-682  with_module_mut
let mut arr = ARRAY.write().unwrap();          // ① 取全局写锁
let mut ctx = value.store.as_context_mut();
...
let result = f(ctx);                            // ② 整个 guest 执行期间持有写锁
self.1.0.write().unwrap().pop();
```

```rust
// api.rs:741-751  import 闭包（worker 分支）
guard.1.send(FunctionCall { ... })?;            // ③ 通知主 isolate
let output = guard.2.recv()?;                   // ④ 阻塞等回填（仍持有 ① 的写锁）
```

```rust
// api.rs:642-644  Dart 回填入口
#[frb(sync)]
pub fn worker_execution(&self, ...) -> Result<()> {
    let m = ARRAY.read().unwrap();              // ⑤ 另一线程求读锁 → 被 ① 挡住
```

**链条**：主 isolate 调 `call_function_handle`（走 `with_module_mut` 持写锁）
→ guest 触发 import → worker `send` 后 `recv` 阻塞
→ Dart 服务循环执行完调 `worker_execution` 求读锁
→ **读锁等写锁，写锁等 recv，recv 等读锁** → 死锁，且 `worker_execution` 是
`#[frb(sync)]`，会**同时冻结 Dart 主 isolate**。

### 18.2 为什么 parallel 路径不死锁（对照）

`api.rs:530-557` 的 `call_function_handle_parallel` 先 clone 出 pool/channels 并
**释放锁**，再 `std::thread::spawn`（`:564`），worker 用 thread_local `STORE`
（`:575`）执行。**它从不在持有 `ARRAY` 写锁时跑 guest**。

我 §12.3 说「抄 parallel 的握手」，但漏了最关键的前提差异：
parallel 免锁执行，而 `call_function_handle` 持锁执行。**照抄必死锁。**

### 18.3 修复（写入 1.4a，不是留给实现者）

**规则：guest 执行期间不得持有实例/全局写锁。**

具体做法：

```rust
// 1) FunctionChannels 从实例状态中拆出
static CHANNELS: Lazy<RwLock<HashMap<u32, Arc<FunctionChannels>>>>;
//    与 ARRAY（stores）分离，回填路径只需读 CHANNELS

// 2) 执行前 clone Arc 并释放外层锁
fn call_function_handle(&self, ...) {
    let (store_guard, channels) = {
        let mut arr = ARRAY.write().unwrap();
        let inst = arr.map.get_mut(&self.0).unwrap();
        // 把 Store 从 map 里 take 出来（或换成 Arc<Mutex<Store>> 单独存放）
        (take_store(inst), CHANNELS.read().unwrap().get(&self.0).cloned())
    }; // ← 外层锁在这里释放
    let result = func.call(&mut store_guard, ...);
}

// 3) worker_execution 只碰 CHANNELS，不碰 ARRAY
#[frb(sync)]
pub fn worker_execution(&self, worker_index: u32, results: Vec<WasmVal>) -> Result<()> {
    let ch = CHANNELS.read().unwrap().get(&self.0).cloned();
    ch.as_ref().unwrap().lock().unwrap()... // 只锁 channels
}
```

**关键点**：`Store` 不能长期放在 `ARRAY` 的 `map` 里被写锁保护，否则任何执行都会持锁。
需要改成「执行期间把 `Store` 移出注册表（或每个实例一个独立 `Arc<Mutex<Store>>`）」。

### 18.4 新增验收

| # | 标准 | 验证 |
|---|---|---|
| AC15 | 异步调用期间触发 host import 不死锁 | 集成：异步入口调 `grain_http_request`，2s 内返回（不是挂起） |
| AC16 | `worker_execution` 不阻塞 Dart 主 isolate | 同 AC2 的 `Timer.periodic` 断言，在 import 回填期间也要 tick |

### 18.5 wasmi 的额外缺口（Critic Major 1）

**核实**：`grep -n "worker_channel\|FunctionChannels" native/runtime/src/api_wasmi.rs` → **无结果**。
`api_wasmi.rs:264` 的 `call_function_handle` 是 async（非 `#[frb(sync)]`），
意味着 wasmi 走异步会**在 worker 线程直接跨线程调 Dart FFI** —— 正是会崩的 UB。

**修订**：v1 的 wasmi **不做异步**。明确写入：

| 后端 | 异步执行（不阻塞 isolate） | 中断机制 |
|---|---|---|
| wasmtime | ✅ v1 实现 | epoch（15s） |
| wasmi（armv7） | **不做**，保持同步 | **无**（该后端最终决策不做，见 `docs/engine-runtime.md`） |

**代价**：armv7 用户仍会遇到「插件跑飞时界面卡顿」。这是**已知且明示**的降级，
不是遗漏。若必须支持，需单列「wasmi 通道移植」任务（工作量约 1 周）。
**AC1/AC2 在 wasmi 上标 N/A**，给降级标准：AC1-wasmi「spin 在 fuel 耗尽后 trap，
墙钟时长不保证」。

### 18.6 本轮采纳的其余修订

| # | 问题 | 修订 |
|---|---|---|
| B1 | `build_android.sh` 的 cp 行号错（我原来写的 23/29/32 是函数定义行） | 实读为 `cp Cargo` 在 **24/30/38**，`cp api` 在 **25/31/39**，各三处 |
| B2 | 「epoch 15s 与 pump 一致」错，pump 默认是 30s | 改为「epoch 15s < pump 30s，留一次重试窗口」 |
| B3 | 阶段顺序：决策 G 要求「阶段 1 前或同批」，但表里 3.5 在阶段 3 | 3.5 改编号为 **阶段 0.9**，置于阶段 1 之前 |
| B4 | 阶段 4.1 与 3.5 重复 | 删除 4.1 |
| B5 | §15 两条「已删除/已修正」与正文不符 | 见 §18.7 重写 |
| B6 | §12.4A「fuel 不启用」vs R2「fuel 设极大值」矛盾 | 统一为「**完全不注入 fuel**（`consumeFuel: false`）」；相应地 `_refuel()` 不执行 |
| B7 | `GrainOptions.defaultPerCallFuel` 是虚构 API | 标注为「v1 新增，需实现」 |
| B8 | 插件计数口径不一致（3 / 4 / 5） | 统一为「grain_plugins 3 个 + pdk/rust 2 个（其中 360zy 是同一插件的另一实现）」 |
| B9 | §10.2「n=100 约 10s」与 §12.4A 的 150 tick/15s 不一致 | 改为 150 tick |
| B10 | AC1~AC10 未标注后端 | §2 每条加「（wasmtime）」或「（wasmi: N/A）」 |

### 18.7 §15 重写（诚实清单）

| 项 | 真实状态 |
|---|---|
| Component Model 否决理由 | ✅ 已修（§18.6 B5）：正文改为引用官方文档「Dart 工具链 experimental」，「> 6 个月」已删除 |
| 决策 C 的 Isolate 备选障碍 | ✅ 已修（§18.6 B5）：正文改为「FFI 回调的线程亲和性」，并明确「frb 多 isolate 未验证，不作论据」 |
| PoW | 已从 P0 移除；`pow.rs` 保留为 bench 工具 |
| 可观测性 AC | **仍缺**，未补 |
| wasmi 异步 | **v1 不做**（§18.5） |
| `compatV02` 的 API 形态 | 未定义具体签名，只在文字里提；实现前需定 |
| `GrainOptions` 的创建与迁移次序 | 未给出步骤 |
| AS PDK 无 custom section 时 compatV02 的判定细节 | 语义模糊（「按 v0.2 处理」到底跳不跳过 capabilities 判定） |

### 18.8 本轮修正后的 §14 自检表（诚实版）

| Critic 升级条件 | 状态 |
|---|---|
| C1 预算数值统一 | 部分 ✅：AC3 已改；但 §18.6 B6 的 fuel 注入方式刚统一，需实现时验证 |
| C2 兼容承诺改写 | ✅ §12.5 + §8 补 last_error 行 |
| C3 死锁 | **本轮才修**（§18.1-18.4），之前标记的 ✅ 是错的 |
| AC11~AC14 | ✅ 已加；本轮再加 AC15/AC16 |
| 2.3/构建命令/测试脚手架 | ✅ 已改（B1 修正了行号） |
| D4 无 ADR | ✅ 决策 G |
| M1~M12 | ⚠️ **本轮又发现 B1~B10 共 10 项，已修 8 项，2 项待实现时确认** |


---

## 19. S1 Spike 实测结果：fuel 会 abort 进程（原始判定）

> 2026-12-05 在 `example/harness` 用 `flutter test` 实测。这是计划里**最重要的一次否决**。
>
> **本节结论已被推翻（2026-12-07）**：abort 的根因是 wasmtime 14 在 Windows 上的
> `extern "C"` libcall 帧（SEH 展开穿越 nounwind 帧），不是 `crate-type` 强制的
> panic=abort。仓库内置的 `native/runtime/vendor/wasmtime-runtime` 把该帧改为
> `extern "C-unwind"` 后，fuel 耗尽与 epoch 到期都是可捕获的 trap
> （`fuel_spike_test.dart` 的 VERDICT 用例改为断言 catchable trap 并通过）。
> 下文保留原始记录以说明决策路径；「fuel 只当成本上限、不当超时」的结论不变。
> 当前行为以 `docs/plugin-development.md` 的「结论修正」为准。

### 19.1 实测矩阵

| 调用 | 结果 |
|---|---|
| `add(1,2)` | ✅ 返回 `[3]` |
| `panic()`（wasm `unreachable`） | ✅ 捕获为 `AnyhowException` |
| **`spin()` + fuel 耗尽** | ❌ `panicked at panicking.rs:225: panic in a function that cannot unwind` → **进程 abort，测试文件整体不完成** |

堆栈显示 abort 发生在 `RtlUnwindEx` / `_chkstk` 附近，是 Windows 的 SEH 展开路径。

### 19.2 根因：`crate-type = ["staticlib", "cdylib"]`

`native/runtime/Cargo.toml:7`：
```toml
[lib]
crate-type = ["staticlib", "cdylib"]
```

Rust 对 `cdylib`/`staticlib` **强制 panic=abort**（不允许 unwind 穿过 C ABI 边界，否则是 UB）。
因此即使 Cargo.toml 没写 `panic = "abort"`，**这个库里的任何 `panic!` 都会 abort 进程**。

**验证**：`strings native/windows-x64/grain_wasm_dart.dll` →
`__rust_eh_personality` 不存在（无 unwind 表），`cannot unwind` 存在（有 abort 路径）。

这同时解释了为什么 frb 的双层 `catch_unwind`（`flutter_rust_bridge-2.12.0/src/handler/implementation/handler.rs:93-110`）
在这里**完全无效**：abort 不是 unwind，`catch_unwind` 抓不住。

### 19.3 为什么 `panic()` 能捕获而 `spin()` 不能

- `panic()` → wasm `unreachable` → wasmtime 在**内层**就转成 `Result::Err(Trap)`，
  以 `anyhow::Error` 正常返回，不触发 `panic!`。
- `spin()` + fuel 耗尽 → `OutOfFuel` 在 wasmtime 的某些路径上先 `panic!`
  （或跨 `extern "C"` 帧传播），落进 `cdylib` 的 abort 分支。

### 19.4 对设计的硬结论

| 原计划 | 修正 |
|---|---|
| §12.4 B：「wasmi 用 fuel 4e9 兜底，约 40s 熔断」 | ❌ **作废**：40s 不是「熔断」，是「40s 后 App 崩溃」 |
| 决策 B：「epoch 为主、fuel 兜底」 | ❌ fuel 不能当兜底，它比不限制更糟（崩溃 vs 卡顿） |
| AC14：「wasmi 靠 fuel 熔断」 | ❌ 删除 |

**新结论**：
1. **wasmtime 后端：只用 epoch，完全不启用 fuel**（§12.4 A 的决定从「优化」变成「必须」）。
2. **wasmi 后端：v1 不具备可行的时间中断机制**。三个选项：
   - (a) armv7 不随 v1 发布；
   - (b) 只在「插件可信」时装载，并在文档明示「跑飞会崩溃」；
   - (c) 给 wasmi 单独造一个 watchdog（每 N 次 `call_hook` 检查墙钟并 abort 调用）——
     `Store::call_hook` 在 wasmi 里存在，但只在函数进出边界触发，对单函数死循环无效，
     所以只能配合「把长循环拆成多次函数调用」的 PDK 约定。
3. 若必须支持 armv7 且必须有时间中断，唯一可靠做法是 **把 `crate-type` 的 unwind 问题解决**
   （改用 `dylib` 或让 wasmtime 的 trap 不 panic），属于 native 层重构。

### 19.5 待验证（S1-b）

- 把 `crate-type` 改成 `["cdylib"]` only 或加 `panic = "unwind"`（cdylib 下无效，需验证是否真的报错）能否恢复 unwind。
- 或升级 wasmtime（新版可能把 `OutOfFuel` 改成不 panic 的路径）。
- 这两条决定「fuel 是否永远不可用」，需单独 spike。

> **S1-b 复验（2026-12-07）**：同一 DLL 复跑，`spin()` + fuel 100000 →
> `panicked at panicking.rs:225: panic in a function that cannot unwind` →
> **`aborting.`，进程退出码 127**。`flutter test`（`example/harness/test/fuel_spike_test.dart`）
> 与纯 `dart run`（`example/spikes/bin/s5_fuel_abort.dart`）两条路径**结果一致**，
> 证明这是 `crate-type` 强制 panic=abort，不是测试框架假象。同次复验中
> `panic()`（wasm `unreachable`）仍是可捕获的 `AnyhowException`（内层 Trap）。
> **结论：§19 判决成立且绕不开——wasmtime 后端只用 epoch、不启用 fuel；
> wasmi/armv7 无可行时间中断。** 两个 spike 保留为可复跑证据
> （verdict 用例默认 skip：abort 会杀死整个 runner）。

---

## 20. 第二轮 Architect：给出更小的修法（采纳）

> 上一轮 Architect 判 REJECT 后，我已按 §16 改。本轮它给出一个**比我原方案小 2/3** 的修法，
> 且指出我 §12.4 有算术错误（已核实：`2e9 / 0.78e8 = 25.6`，不是 2.5）。

### 20.1 根因：我把「并行路径的隔离机制」误读成「传输机制」

`FunctionChannels` 之所以在 parallel 路径工作，是因为 rayon worker **有自己的 Store**
（thread_local `STORE`，`api.rs:304-330, 575-591`），**从不碰 `ARRAY`**。
它的正确性来自「worker 独占 Store」这个隔离属性，不是来自通道本身。

把它提升为通用后：
- 唯一的 guest Store 被 worker 独占执行
- 而「回填」必须回到需要访问该 Store/注册表的所有者手里
- **所有权和线程模型都没重写** → 必然死锁

**Architect 还指出我漏了一条更隐蔽的**：`worker_index` 是**链接期**绑定的
（`create_function` 是 `#[frb(sync)]` 且在建链期调用，`api.rs:700-720`），
而 1.4a 要求「给 create_function 加 channel 参数」——**调用发生时还没有任何一次
invocation**，无法绑定「本次调用的回复通道」。**时序上不可实现。**

### 20.2 更小的修法：per-invocation 上下文（采纳，替换 1.4a~1.4d）

> **实施偏差（2026-12-08）**：最终实现保留了「per-invocation 标识」的思路，但传输
> 不是 `Sender`/`recv_timeout` 上下文，而是 `HostCallEvent` 流 + `submit_host_result`
> 回填（`native/runtime/src/api.rs`）；结论不变：回填路径不碰实例注册表。

```rust
// api.rs:54-61 StoreState 增加字段
struct StoreState {
    // ... 现有
    current_call: Option<CallCtx>,   // 新增
}

struct CallCtx {
    call_id: u64,
    reply_tx: Sender<Vec<Val>>,
}

// call_function_handle：执行前设置，执行后清除
fn call_function_handle(&self, func, args) -> Result<Vec<WasmVal>> {
    let (call_id, rx) = register_call();          // 独立 Mutex<HashMap>，不碰 ARRAY
    // 取出 Arc<Instance> 后立刻释放 ARRAY 锁（这是 §16.4 的要求）
    let inst = take_instance_arc(&self.0)?;
    inst.store.data_mut().current_call = Some(CallCtx { call_id, reply_tx });
    let r = func.call(&mut inst.store, ...);
    inst.store.data_mut().current_call = None;
    r
}

// _create_function 闭包：从 caller.data() 取，不再需要 worker_channel 参数
move |caller, params, results| {
    if let Some(ctx) = caller.data().current_call.as_ref() {
        ctx.reply_tx.send(args)?;                  // 发给本次调用的专用通道
        let out = rx_for_this_call.recv_timeout(...)?;  // 超时保护
        ...
    }
}

// Dart 回填：一个与实例注册表无关的入口
#[frb(sync)]
pub fn submit_host_result(call_id: u64, vals: Vec<WasmVal>) -> Result<()> {
    let tx = CALLS.lock().unwrap().remove(&call_id);   // 只碰 CALLS
    tx.send(vals)
}
```

**收益**：
- 死锁面消失（`submit_host_result` 不碰 `ARRAY`）
- `create_function` 不用改签名（时序问题解决）
- `worker_execution` 从通用路径彻底消失
- 工作量约为原 1.4 的 **1/3**

### 20.3 关键契约：v1 **禁止 host→guest 重入**

**实测证据**：六个内置能力（`_log`/`_httpRequest`/`_xpathQuery`/`_cryptoMd5`/
`_cryptoBase64`/`_eventWait`）的内部 guest 调用次数**全部为 0**（我已用脚本核实）。

所以「禁止重入」在当前能力集合上**零成本**，且能消除 `api.rs:658-663` 的
CallStack 重入捷径（异步下会跨线程取 `StoreContextMut`，是 UB）。

**写入契约**：
> `GrainCapability` 的实现必须是纯函数（返回 handle/值，不回调 guest）。
> 引擎在 async 模式下对重入做 assert 失败。
> 若未来需要回调式能力（如 KV），引入 per-instance actor 线程 + mailbox，
> 而不是复用通道。

### 20.4 其余采纳项

| # | 问题 | 修订 |
|---|---|---|
| C1 | 算术错误 `2e9` 应为 `2e8` | ✅ 已修 |
| C2 | 阶段表 3.5 在阶段 3 之后，与「必须在 1 之前」矛盾 | ✅ 已改为阶段 0.9 |
| C3 | `GrainCapability` 缺 `importNames` 字段，无法做「能力→import」推导 | 补：加 `List<String> get importNames` |
| C4 | fail-closed 时序：AS PDK 无 custom section，metadata 要实例化后读 | 校验顺序改为：**实例化前**用 `module.getImports()` 做覆盖校验；metadata 只用于**收窄**，永不放大 |
| C5 | epoch 启用时 Store 默认 deadline=0，`start`/`_initialize` 装载期就 trap | `Store::new`（`api.rs:144-153`）与各线程 Store（`:163-186`）**都**要设 deadline |
| C6 | ticker 不能「无活动休眠」 | deadline 语义是「当前 epoch + N 次 increment」，ticker 睡着就永不触发。改为 Extism 式引用计数 |
| C7 | `recv_timeout` 后 main 仍会执行 `executeFunction`（副作用照发） | 加 call_id + 作废表：main 收到作废 id 直接丢弃，不执行 |
| C8 | `execute_function` 的 push/pop 跨 FFI，异常会跳过 pop | RAII drop guard + 非中毒锁（`unwrap_or_else(|e| e.into_inner())`） |
| C9 | `Engine` 不需要改 `compile_wasm` | `Module` 内部已持 `Engine`（`module.rs:107,916`），`module_builder` 用 `guard.engine()` 即可 |
| C10 | `Engine` 无 `EngineWeak`（14.0.4），注册表只能持强引用 | dispose 时用 `Engine::same`（`engine.rs:154`）判等摘除 |
| C11 | `WasmFunction.call` 是同步签名，不能改成返回 Future | 新增 `callExportAsync`（实例级），不动 `_WasmFunction.call` |
| C12 | 错误码语义：`host not allowed` 映射成 `code:"fuel"` | v1 新增 `permission` 码，写进 §8 与 5 码表（变 6 码） |

### 20.5 最强反方论证（记录，不采纳但需知悉）

Architect 的 steelman：

> 这是一个「Android 上只有 3 个插件的引擎」，却同时引入 Extism 式 epoch+fuel、
> Spin 式权限三元组、能力注册表、每实例锁、通道邮箱、带版本的自定义 ABI。
> 每加一个机制，都新增一类**异步/跨线程/FFI 场景下的不可复现缺陷**。
>
> 最省事的 v1 应该是：**epoch + ResourceLimiter + 每实例锁 + 权限（沿用现有 host
> 列表形状，不做注册表），metadata 硬切 v1（不发兼容矩阵，要求先重发 5 个插件），
> guest 留主 isolate**。
>
> 这条路满足 P0 1/3/4/5 与 P1 7/8，只牺牲 AC2 与 AC6 —— 而 AC2 的真实验证对象
> （`spin()`）是**合成用例**，产品的长任务本来就是分步的（`take_result` 步进）。

**我的判断**：这条反方论证很强。如果目标只是「让 dushe3 能用 + 修掉崩溃风险」，
它确实够了。但它牺牲的 AC2 正是用户最初抱怨的问题（界面卡住）。

**建议**：先按 §20.2 的 per-invocation 上下文做，如果实施中发现复杂度超预期，
**回退到 Architect 的省事版**（放弃 AC2）。这是明确的 Plan B。

### 20.6 与 §19（S1）的叠加结论

S1 实测 `fuel 耗尽 → abort`，加上本轮 Architect 的「v1 禁重入 + per-invocation 上下文」，
当前设计收敛为：

| 后端 | 中断 | 异步 | 重入 |
|---|---|---|---|
| wasmtime | epoch（唯一机制，15s） | per-invocation 上下文 | 禁止（assert） |
| wasmi | **无**（fuel 会崩） | 不支持 | 不适用 |

**这三条是 v1 的硬边界**，写进 README 的「支持矩阵」。
