# grain_engine 架构设计：采集底座 + 双执行面

> 状态：**已定稿方向**（2026-12-07）。本文是「让任意影视站可解析」这一目标的
> 唯一架构依据；`docs/design/engine-v1-redesign.md` 是它下游的 L0 加固计划。
> 实现进度见文末「迁移路径」。

---

## 0. 一句话结论

当前引擎是**执行层**（能安全跑任意 wasm），不是**采集层**。
影视站的通用性不来自「能跑代码」，而来自「有一套管用的采集原语」。
**把采集原语做成引擎的一等公民；规则和 WASM 插件都只是它的两个消费者。**

---

## 1. 问题：为什么现在不通用

影视站适配器的本质是四件事串起来：

| 层 | 职责 | 现状 | 缺口 |
|---|---|---|---|
| **T 传输** | HTTP + 会话 + 字符编码 | dio 裸请求，仅 UTF-8 | cookie jar、重定向策略、**GBK/GB18030** |
| **E 提取** | HTML/JSON → 结构化字段 | 一个 `xpath_query`，只回 `node.text` | **取不到属性**、无 JSONPath、无正则、无批量字段 |
| **S 标准库** | 行业通用格式 | 无 | `maccms:*`、m3u8 variants |
| **A 算法** | 签名 / PoW / 加密 | WASM 插件内手写 | ✅ 已有（bili-wbi / dushe3） |

后果：**T+E+S 全部由每个插件各自实现**。实测证据：

- `grain_plugins/plugins/dushe3/rust/src/lib.rs`（1189 行）用
  `find_bytes("<div class=\"module-item\">")` 硬编码切块、`attr()` 手抠属性；
- `grain_plugins/plugins/vdm8/ts/index.ts`（721 行）文件头注释：
  「wasm 内没有正则，所有解析都是 indexOf 线性扫描」；
- 三个真实插件**没有一个调用** `grain_xpath_query`（全仓 grep 零调用点）——
  该能力形同虚设。

**判断：T/E/S 是「数据 + 固定语义」，不应由图灵完备的代码表达；A 才需要代码。**
现在引擎把所有层都塞进了代码层，因此站点数量与代码量线性相关。

### 1.1 两处被误传的事实（本文修正）

1. `xpath_selector` 库**支持**取属性：`XPathResult.attrs`（`builder.dart:14`）。
   宿主 `host_runtime.dart:_xpathQuery` 只取了 `node.text`，把属性丢了。
   → 修复成本远低于「换一套选择器引擎」。
2. `xpath_selector_html_parser` **不支持** CSS 选择器——它是纯 XPath
   （`ext.dart` 仅 `query`）。CSS 能力来自 `package:html` 的
   `Element.querySelectorAll`。`docs/rule-source-design.md` §5.2 **已修正**
   （改为 `querySelectorAll` + 自研扩展语法 DSL，并附不支持/禁用列表）。

---

## 2. 目标架构

```
┌──────────────────────────────────────────────────────────────┐
│ App（grain_video）                                            │
│   SourceProvider: latest / search / detail / watch            │
└───────────────┬──────────────────────────┬───────────────────┘
                │                          │
     ┌──────────▼─────────┐      ┌─────────▼──────────┐
     │ RuleSource         │      │ WasmSource         │
     │ JSON 解释器（受限DSL）│      │ GrainPlugin        │
     │ 非图灵完备·可静态校验│      │ wasmtime 沙箱       │
     └──────────┬─────────┘      └─────────┬──────────┘
                │   同一能力注册表（唯一入口） │
                └───────────────┬──────────┘
                                │  异步 handle + event_wait（沿用现有桥）
┌───────────────────────────────▼───────────────────────────────┐
│ L1 采集底座（新增 · 全部在 Engine Worker Isolate 执行）         │
│  · Transport : http.request / session / redirect / encoding    │
│  · Extract   : doc.open / doc.extract / json.query / regex     │
│  · StdLib    : maccms.* / hls.variants / url.resolve           │
│  · Crypto    : md5 / base64 / sha256 / hmac                    │
│  · 资源闸    : doc ≤2MB、节点 ≤20万、LRU、硬超时、杀 isolate   │
└───────────────────────────────┬───────────────────────────────┘
                                │
┌───────────────────────────────▼───────────────────────────────┐
│ L0 运行时（现有引擎，v1 计划管辖）                              │
│  wasmtime · epoch 超时 · 每实例锁 · 权限三元组                  │
└───────────────────────────────────────────────────────────────┘
```

**核心约束：L1 是唯一的采集底座；Rule 与 WASM 都调它，任何一方不得自行实现 T/E。**

---

## 3. 决策记录（ADR）

### D1 · 提取原语粒度是「行 × 字段」，不是「跑一条 xpath」

现状 `xpath_query` 每调用一次重建 DOM、只回 text、一次一字段。抓一个 20 条 × 4 字段
的列表要 80 次解析。正确形态：**一次解析 + 一次调用返回 N 行 × M 字段**。

```jsonc
// doc.extract 请求
{
  "docId": 17,
  "items": "div.module-item",
  "fields": {
    "title":  {"sel": "div.v-item-title", "text": true},
    "link":   {"sel": "a", "attr": "href", "absolute": true},
    "cover":  {"sel": "div.v-item-cover img", "attr": "data-original", "absolute": true},
    "update": {"sel": "div.v-item-bottom", "text": true, "trim": true}
  },
  "limit": 50
}
// 响应：[{"title":"…","link":"https://…","cover":"https://…","update":"更新至12集"}, …]
```

配套文档句柄生命周期：`doc.open` 解析一次 → 可反复 `doc.extract` → `doc.close`
（或由 LRU 回收）。WASM 插件同样应使用此原语，替代手写 `find_bytes`。

### D2 · 所有 CPU 重活进专门的 Engine Worker Isolate

- 主 isolate：协调、await 能力结果。
- guest 执行：frb 线程池（v1.1 起 `offMainIsolate` 默认开启）。主 isolate 通过
  `HostCallEvent` 流服务 guest 的能力调用，经 `submit_host_result` 回填；
  `grain_event_wait` 在 worker 侧由原生应答，主 isolate 不触碰被 worker 持有的实例锁。
  `instantiate(offMainIsolate: false)` 可退回同步调用。
- Worker isolate：HTML 解析、选择器、正则、JSONPath、m3u8、编码转换。
- **一致性收益**：Dart `RegExp` 无法内部超时，但杀 isolate 可以——正则的硬超时
  只有独立 isolate 能做到。
- 风险待验证：`Isolate.kill()` 能否中断正在执行的 irregexp（见 M0 / Spike-2）。

### D3 · 能力注册表 + 单一通用 import

现在 6 个能力硬编码在 ABI、权限、PDK 三处；加能力 = 改 ABI。改为：

```c
grain_cap(name_ptr, name_len, args_ptr, args_len) -> host_handle   // 通用入口
grain_event_wait(handle, buf, cap) -> i32                          // 不变
grain_log(level, ptr, len)                                         // 不变
```

旧 5 个 import 在宿主侧登记为 cap 别名，v0.2 插件**零改动**继续跑。
新能力（`doc.*`、`json.query`、`maccms.*`）只注册 cap 名，不改 ABI。

### D4 · 规则是受限 DSL，不是脚本

表达式固定为：`selector[@attr|text]`、`a || b` 回退、`self` 相对、`{n}` 模板、
`steps/try/except`、`acceptIf`。**刻意不图灵完备**——可装载时静态校验、权限可
静态推导、卡死面可控。超出表达力即降级到 WASM（S 层与 A 层的分界）。

### D5 · 标准库是覆盖率的杠杆

`maccms:list` / `maccms:detail` / `maccms:play_url`（`$$$`/`#`/`$` 三段分隔）是
国内采集站事实标准；`hls.variants` 处理 m3u8 主列表。做成内置后，L1 站规则可短到
十几行。**把「每个站都要写」变成「每个站只写差异」。**

### D6 · 字符编码探测在传输层

链路：`Content-Type charset` → `<meta charset>` → 严格 UTF-8（失败即判非 UTF-8）
→ GB18030。解码在 Worker 完成，插件与规则只收到已解码字符串。
不修此条，大批站「装得上、解析不出」。

---

## 4. 覆盖阶梯（诚实的天花板）

| 档 | 站点类型 | 手段 | 谁写 | 成本 |
|---|---|---|---|---|
| L1 | MacCMS JSON API | 规则 ~15 行 | 会 JSON 的人 | 分钟级 |
| L2 | MacCMS HTML 主题 | 规则 + 选择器 | 同上 | 半小时 |
| L3 | 多线路 / 分享页 | 规则 + `fallback` | 同上 | 1~2 小时 |
| L4 | 签名 / PoW / 加密 | WASM + L1 底座 | Rust/TS | 天级 |
| L5 | 强 JS 渲染 / 验证码 / 浏览器指纹 | 当前无解（留 WebView 逃生舱） | — | — |

「所有影视网站」在工程上不成立；成立的是「L1–L4 覆盖采集站生态」。
MacCMS 系占比必须用**站点抽样统计**确定，不得拍脑袋——`rule-source-design.md`
的 8:2 已**修正为「仅 2 站验证可规则化，占比待抽样统计」**。

---

## 5. 与 L0 计划的关系

`engine-v1-redesign.md` 解决 **L0 的稳**（主 isolate 阻塞、fuel 崩溃、epoch 超时、
权限三元组）；本文解决 **L1 的通用**。两条线正交，但 **能力注册表必须合并为同一份**
（v1 计划 §决策D 的注册表 = 本文 D3 的 cap 注册表，不得做两套）。

---

## 6. 迁移路径与验收

| 阶段 | 内容 | 验收 |
|---|---|---|
| **M0** | 三个 spike | 有实测数字，可定参数 |
| **M1** | 底座：`doc.open/extract`、GBK、session、json/正则，挂在 event_wait 桥上。**Step 1–3 已完成**（doc.\* 提取、GBK/cookie/逐跳重定向、`maccms:*` 标准库）；**Step 4 规则引擎已完成**（`RuleSource`：4a 最小引擎 + 4b 的 watch 提取管线 / `fallback` 多线路 / `acceptIf` / 字段 `||` 回退，正则全在 DocWorker isolate 执行；schema 见 `docs/rule-schema.md`） | PDK 暴露 API；dushe3 解析改写后行数降 ≥30% 且行为不变（迁移待做，A1 已由 harness fixture 验证） |
| **M2** | 规则解释器 + `maccms.*`；360zy 规则化 | 360zy 规则版与 TS 插件输出**逐字段一致**（✅ 规则版已完成，见 `example/harness/test/rule_source_test.dart`） |
| **M3** | vdm8 规则化（含 fallback） | 与 TS 插件输出一致；watch 直链 HTTP 200（✅ 规则版 `example/harness/rules/vdm8.json` 已完成，7 项 fixture 测试通过；真实站点端到端待验） |
| **M4** | 统一 cap 注册表 + 权限；旧 import 映射 | 3 个存量插件零改动可跑 |
| **M5** | L0 加固（epoch / 锁） | v1 计划 AC1/AC2 |

**M1 是分水岭**：做完 M1，即便规则引擎未上，写插件成本也已下降；
做完 M2，即具备「分钟级加站」能力。

---

## 7. M0 Spike 与参数

> 实测环境：Windows 10 / Dart 3.14.0 (Flutter 3.50.1)。
> 代码在 `example/spikes/bin/`，可复跑。

### S1 — 解析 + 批量提取耗时（`s1_extract_cost.dart`）

| 行数 | 页面字节 | parse | 一次 20×4 式批量 extract | 合计 |
|---|---|---|---|---|
| 100 | 34 KB | 65.6 ms | 43.8 ms | 109.4 ms |
| 500 | 173 KB | 36.1 ms | 32.8 ms | 68.9 ms |
| 1000 | 346 KB | 46.9 ms | 31.8 ms | 78.7 ms |
| 2000 | 696 KB | 91.5 ms | 58.1 ms | 149.5 ms |

真实详情页拼到 **1.05 MB**：`html_parser.parse` = **166 ms**，随后查询 899 个链接 = 14 ms。

对照组：**旧形态**（每次取字段重新 parse，即现状 `xpath_query` 模式）
500 行 × 4 字段 = **45.3 秒**。

**结论**：
- `doc.extract` 批量形态在 2 MB 上限下 ≤ 300 ms，可接受；**上限设 2 MB**。
- 旧形态在列表场景**慢 3 个数量级**，必须先改为「一次解析 + 句柄复用」。
- 解析耗时与体积基本线性，`package:html` 无需替换。

### S2 — isolate 能否硬超时灾难性正则（`s2_isolate_regex.dart`）

主 isolate 上 `^(a+)+$` 的指数增长：len 16 → 9 ms，18 → 34 ms，20 → 137 ms，22 → 540 ms。

Worker 内跑 len=60（正常会跑不可估量时间），200 ms 定时器后 `Isolate.kill(immediate)`：

| len | kill 前已退出 | kill 后退出 | 观测耗时 |
|---|---|---|---|
| 30 | 否 | **是** | 228 ms |
| 60 | 否 | **是** | 217 ms |

**结论：`Isolate.kill()` 能硬超时（200 ms 定时器 + ≤30 ms 实际终止）。**
正则的兜底同时具备两层：输入长度闸 + Worker 硬 kill。
→ D2「所有重活进 Worker」由「性能优化」升级为 **安全前提**。

### S3 — CSS 选择器兼容度（`s3_selector_fidelity.dart`）

真实页面：vdm8 列表页 32 KB / 详情页 38 KB（均 UTF-8 via Content-Type）；
360zy API 34 KB JSON。`package:html` 的 `querySelectorAll` 实测：

| 选择器 | 结果 |
|---|---|
| `a.tcl-img[title]` / `a[href*="…"]` / `a[href^="…"]` / `a[href$="…"]` | ✅ |
| `div > ul > li`、`div:not(.x) a`、`meta[name=description]` | ✅ |
| `li:first-child` / `li:last-child` / `li:not(:first-child)` | ✅ |
| `:nth-child(1)` | ⚠️ **有 bug**（返回 2 个，应为 1 个）|
| `:nth-child(odd)` | ⚠️ 静默返回 0 |
| `:nth-of-type(n)` | ❌ 抛 `UnimplementedError` |
| `:has(...)` | ❌ 抛 `UnimplementedError` |

真实站点上 `li` 命中 168 个、`a.tcl-img` 命中 18 个，属性全部取到。

**结论 / 对规则 DSL 的约束**：
1. 规则 DSL **禁用库未实现的伪类**（`:has` / `:nth-of-type` / `:first-of-type` /
   `:hover` / `::selection`……）。校验**不是黑名单**，是装载期拿探针文档试跑，
   库抛错即拒——黑名单会随库版本漂移漏项，试跑永远与库行为一致。
2. **`:nth-child` 不可信，DSL 不暴露序号语义**（不抛异常但 `(1)` 命中第 2 个、
   `(2n)` 抛错、`(even)` 恒空，试跑发现不了，只能按语法静态拦）；需要「第 N 项」
   用 `fields` 的数组索引或 `limit/skip`，不依赖 CSS 序号。
3. `:first-child` 可用，但语义脆弱；推荐用「取第一个」的显式字段选项。
4. GBK 探测链路在 spike 里已实现（`common.dart: decodeHtml`）；M1 Step 2 已引入
   `enough_convert ^1.7.1`，并由响应解码与 HTTP session 测试验证 GBK 解码。
   **真实站点验证（S4，2026-12-07）**：`example/spikes/bin/s4_gbk_live.dart` 实测
   14 个站点，3 个真实 GBK 站（youth.cn / taiwan.cn / cnr.cn，均仅靠 `<meta>` 声明）
   被正确检出并 0 乱码；2 个 UTF-8 控制组无 GBK 误判。unreachable：tibet.cn。
   未覆盖 BOM / 严格 UTF-8 / GBK 兜底三步（无此类真实样本），仍由 codec 级测试覆盖。

### S5 — fuel 耗尽的进程级行为（`s5_fuel_abort.dart` / `fuel_spike_test.dart`）

**结论修正（2026-12-07）**：`spin()` + fuel 100000 是**可捕获的 trap**
（`wasm trap: all fuel consumed`），宿主进程存活、可继续装载新实例；`flutter test`
（`fuel_spike_test.dart`）实测 3/3 通过。早前「abort / exit 127」的判定根因是
wasmtime 14 在 Windows 上的 `extern "C"` libcall 帧（SEH 展开穿越 nounwind 帧），
当年由仓库内置的 `native/runtime/vendor/wasmtime-runtime`（`extern "C-unwind"`）修复；
2026-12-19 升级 wasmtime 51 后该 vendor 补丁已删除，trap 由上游原生返回普通错误
（`tests/epoch_trap.rs` 在宿主验证，armv7 随 Pulley 构建走同一路径）。
fuel 仍只作**指令预算**、不作超时（详见 `docs/plugin-development.md`「结论修正」与
`docs/design/engine-v1-redesign.md` §19 顶部注记）。
