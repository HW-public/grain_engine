# 声明式规则源设计（探索结论 · 草案）

> **实现状态（2026-12-07）**：规则引擎 Step 4a+4b 已落地（含 `fallback` 多线路、
> 字段 `||` 回退、`acceptIf`、`extract` 正则/配平 JSON/JSON 管线、
> `episodes.firstOfField`/`dedupeBy`、通配符权限、`RuleSource.reload`），
> 当前支持的语法以
> [`rule-schema.md`](rule-schema.md) 为准；本文其余部分保留探索时的设计推演。


> 目标：让「所有网站都能加入」——绝大多数站点用规则描述，复杂的再用 WASM 插件。

---

## 1. 为什么需要规则，而不只是 WASM 插件

现状：每个站点都要写一个 `.wasm` 插件（Rust 或 AssemblyScript）。代价：

| 对比 | WASM 插件 | 声明式规则 |
|---|---|---|
| 谁会写 | 会 Rust/TS 的开发者 | 会写 JSON 的人 |
| 写一个站点的耗时 | 半天 ~ 几天 | 10 ~ 30 分钟 |
| 能否热更新 | 要重新编译签名 | 改 JSON 即可 |
| 沙箱隔离 | ✅ VM 级 | ❌ 宿主 Dart 内执行 |

影视站生态中 MacCMS 系占比可能很高（**待站点抽样统计验证**）；若该占比成立，
这个取舍就值得做——MacCMS 系结构高度同质，用代码写纯属重复劳动。

---

## 2. 站点难度分层（2026-12 实测结论）

用两个真实站点验证后，把站点分成四档：

| 档 | 特征 | 典型站点 | 覆盖手段 |
|---|---|---|---|
| L1 | MacCMS JSON API | 360zy（`api.php/provide/vod`） | **规则，10 行 JSON** |
| L2 | MacCMS HTML 主题 | vdm8（`/vod/show/id/...`） | **规则，CSS 选择器** |
| L3 | 多线路 / 分享页 | vdm8 的 `player_aaaa.url` 返回 `/share/xxx` | **规则 + `fallback` 段** |
| L4 | 加密 / 签名 / 反爬 / JS 动态 | B 站 WBI、dushe3（cdndefend PoW） | **只能 WASM 插件** |

**覆盖比例**：目前仅在 **2 个站点**（360zy、vdm8）上**验证了可规则化**；
生态整体的「规则 : WASM」占比**尚无统计来源，需做站点抽样统计**，不由此 2 站外推。

---

## 3. 实测证据

### 3.1 360zy —— L1，完全可规则化

```http
GET https://360zy.net/api.php/provide/vod?ac=detail&pg=1
```

响应（节选，已实测）：

```json
{
  "code": 1, "page": "1", "pagecount": 3829, "limit": "20", "total": 76565,
  "list": [{
    "vod_id": 111337,
    "vod_name": "...",
    "vod_pic": "https://www.imgzy360.com:7788/upload/vod/20261205-1/xxx.jpg",
    "vod_remarks": "更新至02集",
    "vod_content": "<p>...</p>",
    "vod_blurb": "...",
    "vod_play_url": "第01集$https://vod1.maowushi.com/20261205/hlVGZslR/index.m3u8#第02集$https://..."
  }]
}
```

所有字段都是固定 JSON 路径。`vod_play_url` 的 `$` / `#` / `$$$` 分隔是
**MacCMS 行业标准格式**，应当做成引擎内置解析器 `maccms:vod_play_url`，
规则里只写引用。

### 3.2 vdm8 —— L2，HTML 抓取也能规则化

**列表页** `/vod/show/id/23/page/1.html`：

```html
<li>
  <div class="show_play">
    <a href="/vod/detail/id/<slug>.html" class="tcl-img" title="标题">
      <div class="tc_img img_wrapper lazyload" data-original="封面URL"></div>
      ...
    </a>
  </div>
</li>
```

**详情页** `/vod/detail/id/<slug>.html`：

```html
<h1><a href="..." title="标题"><span>标题</span></a></h1>
<!-- 剧集：29 个 /vod/play/id/<slug>/sid/<S>/nid/<N>.html -->
```

**播放页**：

```html
<script>
player_aaaa={"flag":"play","encrypt":0,"url":"https://vip.ffzy-plays.com/share/f1b6...",
  "from":"feifan","sid":2,"nid":1,"vod_data":{...}}
</script>
```

**关键验证**：`player_aaaa` 是**合法 JSON**（引号与转义均合规），可直接
`正则截取 + JSON 解析`，不需要 JS 求值器。

### 3.3 L3 边界案例：规则能表达的极限

vdm8 的 `player_aaaa.url` 实测返回：

```
https://vip.ffzy-plays.com/share/f1b6f153dc4b424cced46506abffd2b1
```

**不是 m3u8 直链，是分享页。** 现有 TS 插件
（`grain_plugins/plugins/vdm8/ts/index.ts`，manifest `vdm8.com v1.0.1`）的对策是
「换 sid 1..8 依次重试，取第一个 `.m3u8`/`.mp4`」。这是**控制流**，规则默认表达不了。

> 注意：该站**已有可用的 TS 插件**。规则版若要与插件达到同等效果，必须具备
> `fallback` 段（见 §5.3）；没有 `fallback` 的规则版只能覆盖到「直链站」，
> 对该站**不具备替代能力**。这也是判断规则引擎是否「够用」的实测基准。

要覆盖它，规则 schema 必须加 `fallback` 段（见 §5.3）。**加上之后就是规则引擎的上限**——
再多逻辑就该写插件了。

---

## 4. 架构：规则源 = 预编译的插件

规则不单独造一套调用链，而是在装载时**编译成一个实现了同一接口的对象**，
上层（App）完全不需要知道是哪种。

```
                  App / SourceManager
                          │
                 SourceProvider 接口
                latest / search / detail / watch
                          │
        ┌─────────────────┴──────────────────┐
   WasmSourceProvider                  RuleSourceProvider
   包现有 GrainPlugin                  解释 JSON 规则
        │                                    │
   wasmtime 沙箱                     宿主 Dart（html + xpath 依赖）
   能力白名单 + fuel                 需自建 SSRF / 正则 / 体积限制
```

**为什么这样设计**：`grain_video` 的 `plugin_manager` 只需要改装载那一处，
`callLatest/callSearch/callDetail/callWatch` 的调用方零改动。

### 4.1 执行位置：规则解释与 HTML 解析一律在 Engine Worker Isolate

这是本设计最关键的架构决策，且已由 `docs/architecture.md` **D2** 拍板：

- **Engine Worker Isolate**：`RuleSourceProvider` 的全部工作——DSL 解释、请求结果
  的 HTML 解析、`querySelectorAll`、正则、JSONPath、`fallback` 循环——都在此执行。
- **主 isolate**：只负责协调与收发结果，**不执行规则解释，也不做 HTML 解析**。
- **原因**：Dart 的 `RegExp` 无法从内部中断，而「杀 isolate」可以硬超时；
  HTML 解析与大页面处理同理。规则源没有 WASM 沙箱，Worker 隔离就是它唯一的
  硬熔断手段（S2 实测：`Isolate.kill(immediate)` 可实现 200 ms 级硬超时）。

**推论**：§4 架构图中的「宿主 Dart（html + xpath 依赖）」指的就是 Worker isolate，
而非主 isolate；§6 的资源闸（体积上限、正则约束）由 Worker 侧执行并在超时时被整体 kill。
交叉引用：`docs/architecture.md` D2「所有 CPU 重活进专门的 Engine Worker Isolate」。

---

## 5. 规则 schema 草案（schema: 1）

### 5.1 完整示例（L2/L3 站点）

```jsonc
{
  "schema": 1,
  "id": "vdm8.com",
  "name": "V动漫",
  "type": "bangumi",
  "base": "https://www.vdm8.com",
  "lang": "zh-cn",
  "nsfw": false,

  "permissions": {
    // 与引擎 v1 规划的三元组权限同一套语义（当前未实现，见 §6）
    "net": ["https://www.vdm8.com:443", "https://*.ffzy-plays.com:443"]
  },

  "headers": {
    "User-Agent": "Mozilla/5.0 ...",
    "Referer": "{base}/"
  },

  "list": {
    "url": "/vod/show/id/23/page/{page}.html",
    "items": "li",
    "title": "a.tcl-img@title",
    "link":  "a.tcl-img@href",
    "cover": "div.tc_img@data-original",
    "update": "p.tc_wz || .update"
  },

  "search": {
    "url": "/vod/search.html?wd={keyword}",
    "items": "div.result_list",
    "title": "div.result_title a",
    "link":  "a@href",
    "cover": "img@data-original"
  },

  "detail": {
    "title": "h1 a@title || h1 span",
    "cover": "img@data-original",
    "description": "meta[name=description]@content",
    "episodes": {
      "items": "a[href*='/vod/play/id/']",
      "title": "self",
      "link":  "self@href",
      "dedupeBy": "link"
    }
  },

  "watch": {
    "url": "{url}",
    "extract": [
      { "type": "regex", "pattern": "player_aaaa=(\\{.*?\\})\\s*<" },
      { "type": "json",  "path": "$.url" }
    ],
    "acceptIf": "url =~ \\.m3u8|\\.mp4",
    "fallback": {
      "mutate": "url",
      "replace": [{ "pattern": "/sid/(\\d+)/", "with": "/sid/{n}/" }],
      "range": [1, 8]
    },
    "result": {
      "url": "$",
      "headers": { "Referer": "{base}/", "User-Agent": "..." }
    }
  }
}
```

### 5.2 选择器语法

```
selector            CSS 选择器（由 package:html 的 Element.querySelectorAll 执行）
selector@attr       取属性
selector@text       取文本（默认行为）
self                当前节点本身（用于 episodes 内的相对引用）
self@href
a || b              fallback：a 取不到非空值时试 b
```

**取第一个**：不是 CSS 语法。「取第一个」是**字段层选项**（如 `first: true` 或
「取第 N 项」用数组索引 / `limit/skip`），由 DSL 解析层对结果数组取下标，
**不要写 `:first` / `:first-child`**（理由见下方禁用表）。

**执行链路**：CSS 匹配本身**直接调用 `package:html` 的 `Element.querySelectorAll`**。
不存在任何「CSS→XPath 转换」——`xpath_selector_html_parser` 是纯 XPath 库
（`lib/src/ext.dart` 仅暴露 `query`），在规则引擎里**不参与选择器解析**。

上表中 `@attr`、`||`、`self`、`{n}` 模板这些**扩展语法，`package:html` 并不认识**，
需要一个**自研的 DSL 解析层**：把形如 `a.tcl-img@title || h1 span` 的字符串拆成
「选择器 + 取值动作 + 回退链 + 属性/文本模式」，再逐个调用 `querySelectorAll`。
这部分**约 200~400 行代码 + 单元测试**，是 M2/M3 排期中必须计入的实打实工作量，
不能当作「库自带能力」省略。

**不支持 / 禁用（装载时静态拒绝，给明确错误）**：

校验机制：装载期在探针文档上**试跑选择器**，库抛 `UnimplementedError`/
`FormatException` 即拒（转 `abi` 信封）。因此任何库未实现的伪类/伪元素
都会被拒，不是维护一份会漂移的黑名单。

| 语法 | 状态 | 原因 |
|---|---|---|
| 库未实现的任何伪类/伪元素 | ❌ 禁用 | 试跑抛错即拒（`:has` / `:nth-of-type` / `:first-of-type` / `:hover` / `::selection`……） |
| `:nth-child(...)` | ⚠️ 不暴露 | 不抛异常但**算错**（`(1)` 命中第 2 个；`(odd)` 静默返回 0），试跑发现不了，按语法静态拦 |
| `:first-child` / `:last-child` | ⚠️ 谨慎 | 可用但语义脆弱；「取第一个」请用显式字段选项 |

需要「第 N 项」时，**不要依赖 CSS 序号**，改用字段层的数组索引或 `limit/skip`。
以上约束的实测依据见 `docs/architecture.md` §7 S3。

### 5.3 `fallback` 段（L3 覆盖）

```jsonc
"fallback": {
  "mutate": "url",                                    // 对哪个字段做变换
  "replace": [{ "pattern": "...", "with": "...{n}..." }],  // {n} 是当前尝试序号
  "range": [1, 8]                                     // 依次尝试 n = 1..8
}
```

语义：当 `extract` 的结果不满足 `acceptIf` 时，按 `replace` 变换出下一个候选 URL，
重新走一遍「请求 → extract」，最多 `range` 次。

**这是有限的形式化**，不是任意脚本。刻意为之——再复杂就该写插件。

### 5.4 引擎内置解析器

某些格式过于常见，不值得每个规则都重写：

| 名称 | 用途 |
|---|---|
| `maccms:vod_play_url` | MacCMS 的 `$$$` / `#` / `$` 三段分隔 |
| `maccms:list` | 标准 MacCMS JSON 列表（`list[].vod_*` → 统一条目） |
| `maccms:detail` | 标准 MacCMS JSON 详情 |

> 已实现：`maccms:list` / `maccms:detail` / `maccms:vod_play_url` 的纯 Dart 解析器
> 位于 `lib/src/stdlib/maccms.dart`（`Maccms.listFromBody` / `detailFromBody` /
> `parsePlayUrl`），真实 360zy API 上 20/20 条目与原始 JSON 逐字段一致。

L1 站点的规则可以短到：

```jsonc
{
  "schema": 1, "id": "360zy.com", "name": "360资源", "type": "bangumi",
  "base": "https://360zy.net",
  "endpoint": "/api.php/provide/vod?ac=detail",
  "list":   { "parser": "maccms:list",   "url": "{endpoint}&pg={page}" },
  "search": { "parser": "maccms:list",   "url": "{endpoint}&wd={keyword}&pg=1" },
  "detail": { "parser": "maccms:detail", "url": "{endpoint}&ids={keyword}" },
  "watch":  { "direct": true }
}
```

---

## 6. 权限与安全（规则在宿主执行，不受 WASM 沙箱保护）

用户已定：**仅可信来源（官方签名）**。但「可信」不等于「写对了」，机制上仍必须加限制：

| 风险 | 防护 |
|---|---|
| SSRF：请求任意地址 | 与引擎 v1 规划的 `permissions` 三元组权限（scheme+host+port）**同一套语义**；**当前尚未实现**，见 `docs/design/engine-v1-redesign.md` 决策 E。落地前只有 `allowedHosts`（`lib/src/host_runtime.dart:72`）：null 不限制、**仅匹配 host**、不校验 scheme/port、**不拒私有网段** |
| 正则灾难性回溯（`(.*)*`） | ① 装载时静态检查嵌套量词；② 匹配输入长度上限 |
| 超大页面解析吃内存 | 页面体积上限（建议 2 MB），超出直接报错 |
| 无限跳转 | `fallback.range` 上限硬编码 |

**正则超时问题**：Dart 的 `RegExp` 没有超时机制，无法中途中断。
只能在输入长度和正则复杂度上做静态约束。这是一处**已知的不完备**，
必须在文档里明示。

---

## 7. 分发：并入现有 manifest

规则与 WASM 插件走同一条管道，增量最小：

```
grain_plugins/
├── plugins/<slug>/{rust,ts}/     # WASM 插件
├── rules/<slug>.json             # 规则源（新增）
└── scripts/build_dist.sh         # 两者都进同一份 manifest、同一份 Ed25519 签名
```

manifest 条目加一个字段区分类型：

```jsonc
{
  "kind": "rule",                 // 或 "wasm"
  "package": "vdm8.com",
  "version": "v1.0.1",
  "file": "rule_vdm8.json",
  "sha256": "...",
  "signature": "..."
}
```

App 侧 `SourceProvider` 工厂按 `kind` 分派。

---

## 8. 未解决 / 待验证

| # | 问题 | 影响 |
|---|---|---|
| U1 | **1 MB HTML 用 CSS 选择器解析的耗时未测** | 决定页面体积上限设多少；若太慢（> 500ms）可能要改解析策略 |
| U2 | 正则静态检查的判定规则未设计 | `(a+)+` 这类可静态识别，但 `(a|a)*` 等需要更多规则 |
| U3 | 规则版本兼容策略：schema 演进时旧规则怎么办 | 建议与 ABI 一样加 `schema` 字段 + 主版本校验 |
| U4 | 规则的热更新：App 已装载时如何替换 | 需要 `SourceProvider.reload()` 语义 |
| U5 | 与引擎 v1 的交叉点：`permissions` 校验应共用同一实现 | 引擎 v1 计划（`docs/design/engine-v1-redesign.md`） |

---

## 9. 建议的实施顺序

1. **测 U1**（1 MB HTML 解析耗时）——半小时，决定后续所有性能假设
2. **写规则解释器最小实现** + 把 360zy 从 Rust 插件改写成规则 —— 验证 L1 假设
3. **加 CSS 选择器支持** + 把 vdm8 改写 —— 验证 L2
4. **加 `fallback` 段** —— 验证 L3
5. 接入 `build_dist.sh` 与 manifest

前两步做完，即可在**已验证的 2 个站点**上确认 L1 假设成立；
「规则能覆盖多大比例」仍需**站点抽样统计**，不以此 2 站外推。
