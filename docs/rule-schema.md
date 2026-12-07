# 规则源 schema 1（当前实现：Step 4a + 4b）

> 实现：`lib/src/rules/rule_source.dart`（`RuleSource`）。
> 设计背景见 `docs/rule-source-design.md`；本文只列**当前真正支持**的语法。
> 示例：`example/harness/rules/360zy.json`。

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
    "net": ["https://360zy.net:443"] // 可选；额外放行的 host（当前仅取 host 精确匹配）
  },
  "list":   { ... },
  "search": { ... },
  "detail": { ... },
  "watch":  { ... }
}
```

`headers` 会合并到每个请求；操作内的 `headers` 覆盖同名顶层键。
头部值中的 `{base}` / `{keyword}` / `{id}` / `{url}` 按**原文**替换（不做 URL 编码）。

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
  "url": "/vod/detail/id/{id}.html",
  "container": "html",                 // 可选，单字段提取的行选择器
  "title": {"sel": "h1 a", "attr": "title"},
  "cover": {"sel": "img", "attr": "data-original", "absolute": true},
  "description": {"sel": ".desc", "text": true},
  "episodes": {
    "items": "a[href*='/vod/play/id/']",
    "fields": {
      "title": {"text": true},
      "url": {"attr": "href", "absolute": true}
    }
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
    {"type": "regex", "pattern": "player_aaaa=(\\{.*?\\})\\s*<"},
    {"type": "json", "path": "$.url"}   // 受限路径：$.a.b[0].c
  ],
  "acceptIf": "url =~ \\.m3u8|\\.mp4",  // 可选；省略即接受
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

- **extract 步骤**：`regex`（`pattern` 必填，`group` 缺省 1，无匹配即本候选失败）；
  `json`（`path` 必须 `$` 开头，走不通即失败；非字符串值 JSON 编码后继续）。
  所有正则匹配/替换都在 DocWorker isolate 执行（5 s 硬超时），不在主 isolate。
- **fallback**：对每个 `n ∈ range` 把 `replace` 逐条应用到原 URL 生成候选
  （`with` 里 `{n}` 先替换、`$1` 分组引用照常生效）；候选去重后按序尝试，
  单候选的网络/解析失败不终止后续候选。
- **acceptIf**：只接受 `url =~ <regex>` 形式，`url` 指管线产出。
- **result**：省略时返回 `{"url": <管线产出>}`；字符串值里 `{url}` 展开为
  当前候选、`{base}` 展开为 base。
- 全部候选都被拒绝/失败 → `PluginLogicError`。

## 模板变量

| 变量 | 用于 | 编码 |
|---|---|---|
| `{page}` | list | URL 编码（数字无变化） |
| `{keyword}` | search | URL 编码 |
| `{id}` / `{url}` | detail | URL 编码 |
| `{base}` | 任意 URL/头部 | 原样替换 |

## 暂不支持

- `permissions.net` 的通配符与 scheme/port 三元组匹配
- 规则热更新

使用上述语法会在装载期或调用期报 `AbiError`，不会静默忽略。

## 安全与隔离

- 每次请求的初始 URL 都经过 `allowedHosts`（`base` + `permissions.net` 的 host）；
  重定向逐跳校验由 `GrainHttpClient` 完成。
- HTML 解析与字段提取在 `DocWorker` isolate 中执行，页面上限 2 MB、
  同时打开文档数与 5 s 超时沿用 M1 契约。
- 规则解释/网络编排目前在主 isolate；重 CPU 的 DOM 工作已全部移出。
