# 声明式规则源设计（探索结论 · 草案）

> 状态：**设计草案，未实现**。本文只记录探索结论，不含代码。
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

影视站的现实分布决定了这个取舍值得做——**绝大多数是 MacCMS 系**，结构高度同质，
用代码写纯属重复劳动。

---

## 2. 站点难度分层（2026-12 实测结论）

用两个真实站点验证后，把站点分成四档：

| 档 | 特征 | 典型站点 | 覆盖手段 |
|---|---|---|---|
| L1 | MacCMS JSON API | 360zy（`api.php/provide/vod`） | **规则，10 行 JSON** |
| L2 | MacCMS HTML 主题 | vdm8（`/vod/show/id/...`） | **规则，CSS 选择器** |
| L3 | 多线路 / 分享页 | vdm8 的 `player_aaaa.url` 返回 `/share/xxx` | **规则 + `fallback` 段** |
| L4 | 加密 / 签名 / 反爬 / JS 动态 | B 站 WBI、dushe3（cdndefend PoW） | **只能 WASM 插件** |

**覆盖比例估算：约 8 : 2（规则 : WASM）**，比最初估的 7:3 更乐观。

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

**不是 m3u8 直链，是分享页。** 现有 TS 插件的对策是「换 sid 1..8 依次重试，
取第一个 `.m3u8`/`.mp4`」。这是**控制流**，规则默认表达不了。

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
    // scheme://host:port 三元组（与 WASM 插件同一套权限模型）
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
selector            CSS 选择器（复用 xpath_selector_html_parser 的转换能力）
selector@attr       取属性
selector@text       取文本（默认行为）
self                当前节点本身（用于 episodes 内的相对引用）
self@href
a || b              fallback：a 取不到非空值时试 b
selector:first     取第一个（缺省即第一个）
```

**为什么不直接暴露 XPath**：CSS 选择器对非程序员友好得多，
而 `xpath_selector_html_parser` 已经能做 CSS→XPath 的转换。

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
| SSRF：请求任意地址 | 沿用 WASM 插件的 `permissions.net` 三元组（scheme+host+port），默认拒绝私有网段与 `localhost` |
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
| U5 | 与引擎 v1 的交叉点：`permissions` 校验应共用同一实现 | 引擎 v1 计划见 `.omc/plans/engine-v1-redesign.md` |

---

## 9. 建议的实施顺序

1. **测 U1**（1 MB HTML 解析耗时）——半小时，决定后续所有性能假设
2. **写规则解释器最小实现** + 把 360zy 从 Rust 插件改写成规则 —— 验证 L1 假设
3. **加 CSS 选择器支持** + 把 vdm8 改写 —— 验证 L2
4. **加 `fallback` 段** —— 验证 L3
5. 接入 `build_dist.sh` 与 manifest

前两步做完就能确认「规则能覆盖 80%」这个判断是否成立。
