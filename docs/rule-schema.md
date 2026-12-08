# 规则源 schema 1（当前实现：Step 4a + 4b）

> 实现：`lib/src/rules/rule_source.dart`（`RuleSource`）。
> 设计背景见 `docs/rule-source-design.md`；本文只列**当前真正支持**的语法。
> 示例：`example/harness/rules/360zy.json`、`example/harness/rules/vdm8.json`。

## 顶层字段

```jsonc
{
  "schema": 1,                 // 必填，必须为 1
  "id": "360zy.com",           // 必填，源唯一标识
  "name": "360资源",
  "version": "v0.0.2",
  "type": "bangumi",
  "package": "360zy.com",      // 缺省取 id
  "lang": "zh-cn",
  "nsfw": false,
  "base": "https://360zy.net", // 必填，相对 URL 的解析基准 + 默认白名单 host
  "headers": { "User-Agent": "..." },
  "permissions": {
    "net": ["https://360zy.net:443", "*.cdn-example.com"] // 可选；额外放行的 host
  },
  "acceptStatus": [200, 850],  // 可选；哪些状态码算「取到了数据」，缺省 2xx/3xx
  "list":   { ... },
  "search": { ... },
  "detail": { ... },
  "watch":  { ... }
}
```

`headers` 会合并到每个请求；操作内的 `headers` 覆盖同名顶层键。
头部值中的 `{base}` / `{keyword}` / `{id}` / `{url}` 按**原文**替换（不做 URL 编码）。

### acceptStatus：站点自己的「正常响应」约定

不写 = 默认 **2xx/3xx** 算成功，其余抛 `CapabilityError(httpStatus)`。

有的站点不用 2xx 表达正常：反爬挑战页常用 **850**，也有站点在 5xx 里回正常
数据。这类约定写在规则里，引擎只执行约定、不认识任何具体数字。写法：

| 写法 | 含义 |
| --- | --- |
| `[200, 850]` | 这两个码都算成功 |
| `850` | 单个码的简写 |
| `["8xx"]` | 整段（800–899）；也可写 `"2xx"`、`"5xx"` |
| `true` | 任何状态码都算成功（连证书/传输错误除外） |

不在约定内的状态码仍抛 `CapabilityError`，`httpStatus` 带上实际码——上层据此
区分风控、限流与维护页。

## 操作：list / search

两种形态二选一：

### 1. MacCMS JSON

```json
"list": {
  "url": "/api.php/provide/vod?ac=detail&pg={page}",
  "parser": "maccms:list"
}
```
`search` 同理，用 `{keyword}`；`maccms:list` 输出统一条目数组
`{"title","url","cover","update"}`。

### 2. HTML 行提取

```jsonc
"list": {
  "url": "/vod/show/id/23/page/{page}.html",
  "items": "div.module-item",          // 行选择器
  "fields": {
    "title": {"sel": ".v-item-title", "text": true},
    "link":  {"sel": "a", "attr": "href", "absolute": true},
    "cover": {"sel": "img", "attr": "data-original", "absolute": true},
    "update": {"sel": ".v-item-bottom", "text": true}
  },
  "limit": 100,                        // 可选，默认 100，上限 500
  "skip": 0
}
```

字段规则与 `docs/m1-contract.md` §2 相同：
`sel`（相对行，空 = 行自身）、`text` / `attr` / `html` 三选一、
`trim`、`absolute`（用请求最终 URL 解析）。取不到的字段不出现在结果对象中。

字段值可以是**数组**（`||` 回退）：按序尝试，取第一个非空值。

```jsonc
"fields": {
  "cover": [
    {"sel": "img", "attr": "data-original", "absolute": true},
    {"sel": "img", "attr": "src", "absolute": true}
  ]
}
```

## 操作：detail

### MacCMS JSON

```json
"detail": {
  "url": "/api.php/provide/vod?ac=detail&ids={id}",
  "parser": "maccms:detail"
}
```

输出 `{"title","cover","description","episodes"}`，
`episodes` 为 `{"title","url"}`。

### HTML 详情

```jsonc
"detail": {
  "url": "{url}",                      // 原样打开 list/search 产出的 URL
  "container": "html",                 // 可选，单字段提取的行选择器
  "title": {"sel": "h1 a", "attr": "title"},
  "cover": {"sel": "img", "attr": "data-original", "absolute": true},
  "description": {"sel": ".desc", "text": true},
  "episodes": {
    "items": "a[href*='/vod/play/id/']",
    "fields": {
      "title": {"text": true},
      "url": {"attr": "href", "absolute": true}
    },
    "firstOfField": "sid",   // 可选：只保留该字段首个值的行（如首个线路）
    "dedupeBy": "url"        // 可选：按该字段去重，保序
  }
}
```

## 操作：watch

两种形态二选一。

### 1. 直链透传

```json
"watch": { "direct": true }
```

`callWatch(url)` 返回 `{"url": "<原 url>"}`；可加 `headers`：

```json
"watch": {
  "direct": true,
  "headers": { "Referer": "{base}/" }
}
```

### 2. 提取管线（Step 4b）

请求播放页 → 逐级提取 → 校验 → 组装结果：

```jsonc
"watch": {
  "url": "{url}",                       // {url} 原样替换，不做 URL 编码
  "extract": [                          // 管线：上一步的输出是下一步的输入
    {"type": "balancedJson", "marker": "player_aaaa="},
    {"type": "json", "path": "$.url"}   // 受限路径：$.a.b[0].c
  ],
  "acceptIf": {"pattern": "\\.m3u8|\\.mp4", "ignoreCase": true},  // 可选
  "fallback": {                         // 可选；多线路重试
    "mutate": "url",                    // 目前只支持 "url"
    "replace": [
      {"pattern": "/sid/(\\d+)/", "with": "/sid/{n}/"}
    ],
    "range": [1, 8]                     // {n} 的取值区间，最多 33 个候选
  },
  "result": {                           // 可选；"$" = 管线产出
    "url": "$",
    "headers": { "Referer": "{base}/" }
  }
}
```

语义：

- **extract 步骤**：`regex`（`pattern` 必填，`group` 缺省 1，`ignoreCase`
  可选缺省 false，无匹配即本候选失败）；`balancedJson`（从 `marker`
  首次出现位置起，做**字符串感知**的括号配平扫描，取以 `open`（缺省 `{`）
  开始、到配对 `close`（缺省 `}`）为止的完整片段——字符串值内的花括号、
  `\` 转义都不会打乱配平，嵌套对象也不会像非贪婪正则那样被内层 `}` 截断；
  `marker` 必填非空字符串，`open`/`close` 必须是单字符，片段上限 256 KB，
  配平失败即本候选失败）；`json`（`path` 必须 `$` 开头，
  走不通即失败；非字符串值 JSON 编码后继续）。
  所有正则匹配/替换与配平扫描都在 DocWorker isolate 执行（5 s 硬超时），
  不在主 isolate。
  注意 Dart `RegExp` **不支持 `(?i)` 内联旗标**，大小写不敏感请用 `ignoreCase`。
- **fallback**：先试**原始 URL**，再对每个 `n ∈ range` 把 `replace` 逐条应用到
  原 URL 生成线路候选（`with` 里 `{n}` 先替换、`$1` 分组引用照常生效）；
  候选去重保序后按序尝试，单候选的网络/解析失败不终止后续候选。
- **acceptIf**：两种形态——字符串 `"url =~ <regex>"`，或对象
  `{"pattern": "<regex>", "ignoreCase": true|false}`；`url` 指管线产出。
- **result**：省略时返回 `{"url": <管线产出>}`；字符串值里 `{url}` 展开为
  当前候选、`{base}` 展开为 base。
- 全部候选都被拒绝/失败 → `PluginLogicError`。

## 模板变量

| 变量 | 用于 | 编码 |
|---|---|---|
| `{page}` | list | URL 编码（数字无变化） |
| `{keyword}` | search | URL 编码 |
| `{id}` | detail / search 等路径片段 | URL 编码 |
| `{url}` | detail / watch（完整 URL 或站内路径） | **原样替换，永不编码** |
| `{base}` | 任意 URL/头部 | 原样替换 |

`{url}` 永远不编码，这样 list/search 产出的绝对 URL 可以直接喂给
`callDetail` / `callWatch`（detail 写 `"url": "{url}"` 即可原样打开）。

## 暂不支持

无。本文所列语法均已实现；使用未知字段/形态会在装载期或调用期报
`AbiError`，不会静默忽略。

> 规则文件热更新由 `RuleSource.reload()`（按 `load` 记住的路径重新装载，
> 校验通过后原子替换）提供，不属于 schema 语法。

## 安全与隔离

- 每次请求的初始 URL 与每个重定向跳转都经过权限校验，条目来自
  `base` 的 host + `permissions.net`：
  - 裸 host（如 `"a.com"`）：该 host 的**任意 scheme/port** 放行；
  - 三元组（如 `"https://a.com:443"`）：必须 **scheme + host + port** 全匹配，
    省略 port 时按 scheme 默认端口（80/443）钉死，`https://a.com` 不放行
    `https://a.com:8443`；
  - 通配符（如 `"*.a.com"`）：按**标签边界**锚定，匹配任意层级子域
    （`x.a.com`、`x.y.a.com` 均放行），但**不匹配** apex `a.com` 本身，
    也拒配拼接域名（`evila.com`、`a.com.evil.net` 不放行）。
- HTML 解析与字段提取在 `DocWorker` isolate 中执行，页面上限 2 MB、
  同时打开文档数与 5 s 超时沿用 M1 契约。
- 规则解释/网络编排目前在主 isolate；重 CPU 的 DOM 工作已全部移出。
