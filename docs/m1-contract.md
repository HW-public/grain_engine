# M1 采集底座 · 接口契约（冻结）

> 2026-12-07。本文件是 M1 实现的**唯一接口依据**。实现方能改内部，不能改本契约；
> 要改契约先改本文件并通知全组。
>
> 上位依据：`docs/architecture.md` D1（行×字段）、D2（Worker isolate）、D3（M4 才统一 cap）。

---

## 0. M1 范围（本契约只覆盖 Step 1）

**做**：`doc.open` / `doc.extract` / `doc.close` 三个能力，及其 Dart/Rust 两层封装。

**不做**（后续步骤）：`grain_cap` 统一入口（M4）、GBK 解码（M1-Step2）、
cookie jar（M1-Step2）、`maccms.*` 标准库（M1-Step3）、规则引擎（M1-Step4）。

编码约定：M1-Step1 假定输入已是合法 UTF-8 字符串（宿主 HTTP 层负责解码，
那是 Step 2 的事）。提取层**不做**编码转换。

---

## 1. ABI 新增 import（module `"grain"`）

沿用现有「返回 host handle → guest 经 `event_wait` 取响应」的桥，
**不新增同步语义**。

| import | 签名 | 响应 JSON |
|---|---|---|
| `grain_doc_open` | `(html_ptr: i32, html_len: i32) -> i32 handle` | `{"docId": int, "bytes": int}` |
| `grain_doc_extract` | `(doc_id: i32, req_ptr: i32, req_len: i32) -> i32 handle` | `{"rows": [object, ...]}` |
| `grain_doc_close` | `(doc_id: i32) -> i32 handle` | `{"ok": true}` |

失败一律走现有错误信封：`{"code": ..., "message": ...}`。

错误码分工：

| 情况 | code | 说明 |
|---|---|---|
| 参数形状不对（非法 JSON、缺字段） | `abi` | 协议违例 |
| 页面超过 2 MB | `fuel` | 沙箱资源上限 |
| 本插件同时打开的 doc 超过 8 个 | `fuel` | 资源上限 |
| docId 不存在或不属于调用方插件 | `abi` | 协议违例 |
| 选择器含禁用伪类（见 §4） | `abi` | 装载期/调用期静态拒绝 |

---

## 2. `doc.extract` 请求 / 响应

### 请求

```jsonc
{
  "items": "div.module-item",       // 必填：行选择器（CSS，见 §4 约束）
  "fields": {                        // 必填：字段名 → 取值规则
    "title":  { "sel": "div.v-item-title", "text": true },
    "link":   { "sel": "a", "attr": "href", "absolute": true },
    "cover":  { "sel": "img", "attr": "data-original", "absolute": true },
    "update": { "sel": "div.v-item-bottom", "text": true, "trim": true }
  },
  "limit": 50,                       // 可选，默认 100，上限 500
  "skip": 0,                         // 可选，默认 0
  "baseUrl": "https://www.x.com/vod/show/id/23/page/1.html" // absolute 解析基准，可选
}
```

### 字段规则（`fields.<name>`）

| 键 | 类型 | 语义 |
|---|---|---|
| `sel` | string | 相对**行节点**的 CSS 选择器；`""` 或省略表示行节点自身 |
| `text` | bool | 取 `node.text`（`.trim()` 后） |
| `attr` | string | 取该属性值 |
| `html` | bool | 取 `node.innerHtml` |
| `absolute` | bool | 把结果当 URL，用 `baseUrl` 解析成绝对地址 |
| `trim` | bool | 去首尾空白（`text` 默认已 trim；`attr` 需显式开） |
| `first` | bool | 多命中时只取第一个（**默认就是第一个**，此键仅为可读性） |

`text` / `attr` / `html` 三者**恰取其一**；都不写等价于 `text: true`。
某字段在行内取不到时，该键**不出现在结果对象里**（不写空串），由调用方判空。

### 响应

```jsonc
{ "rows": [ {"title": "…", "link": "https://…/detail/1.html"}, ... ] }
```

- 只返回**至少一个字段非空**的行。
- `limit` 在过滤后生效。

---

## 3. 生命周期与归属

- `docId` 由 Worker 全局自增，**跨插件唯一**。
- 宿主（`GrainPlugin`）记录**本实例**打开过的 docId 集合；
  `dispose()` 时必须 `close` 全部，避免 Worker 侧 DOM 泄漏。
- 同一插件并行打开多个 doc 允许，**上限 8**；超出返回 `code:"fuel"`。
- `doc.close` 后再 `extract` 同一 id → `code:"abi"`。

---

## 4. 选择器约束（装载期静态校验）

**允许**：类型/类/id、属性选择器（`[a=b]`、`[a*=b]`、`[a^=b]`、`[a$=b]`）、
后代/子/兄弟组合、`:not()`、`:first-child`、`:last-child`。

**拒绝**（返回 `code:"abi"`，message 指明原因）：

选择器校验**不是黑名单**，是让 `package:html` 自己回答：在探针文档上试跑，
库抛 `UnimplementedError`/`FormatException` 就说明不支持。因此**任何**库不
实现的伪类/伪元素都会被拒（如 `:has()`、`:nth-of-type()`、`:first-of-type`、
`:hover`、`::selection`……不止下面列的几个），且随库版本自动一致。
唯一的静态特例：

| 语法 | 原因 |
|---|---|
| `:nth-child(...)` | 不抛异常但**算错**（`(1)` 命中第 2 个元素、`(2n)` 抛错、`(even)` 恒空），试跑发现不了，只能按语法拦 |

「取第 N 项」用 `skip`/`limit` 或结果数组下标，**不用 CSS 序号**。
依据：`docs/architecture.md` §7 S3。

---

## 5. Dart 层 API（`lib/src/doc_worker.dart`）

```dart
/// 单例：一个常驻 Worker isolate，持有所有已解析文档。
abstract class DocWorker {
  static DocWorker get instance;

  /// 解析 [html]，返回 docId。超过 [maxBytes] 抛 DocLimitException。
  Future<int> open(String html);

  /// 在 [docId] 上执行提取。请求/响应形状见 §2。
  Future<Map<String, dynamic>> extract(int docId, Map<String, dynamic> request);

  /// 释放文档。
  Future<void> close(int docId);

  /// 释放某插件实例持有的全部 doc（dispose 用）。
  Future<void> releasePluginDocs(Set<int> ids);

  /// 关闭 Worker（测试/退出用）。
  Future<void> shutdown();
}

class DocWorkerException implements Exception {
  DocWorkerException(this.code, this.message);
  final String code;    // 'abi' | 'timeout'
  final String message;
}
class DocLimitException implements Exception { ... } // code 固定 'fuel'
class DocTimeoutException extends DocWorkerException { ... } // code 'timeout'
```

- 内部必须用 `Isolate`（D2）。主 isolate **不得**执行 HTML 解析。
- 单次 `open`/`extract` 超过 5 s 必须 kill 该 Worker 并抛
  `DocTimeoutException`，随后按需重建（S2 已证明 kill 可靠）。
- 解析/查询异常包装成 `DocWorkerException('abi', message)`。
- `docId` 为正整数且 ≤ `i32::MAX`（guest 侧 u32→i32 边界约束）。

## 6. Rust PDK API（`pdk/rust/crates/pdk/src/doc.rs`）

```rust
pub struct Doc(u32);
impl Doc {
    pub async fn open(html: &str) -> Result<Doc>;
    pub async fn extract(&self, req: &serde_json::Value) -> Result<serde_json::Value>;
    pub async fn close(self) -> Result<()>;
}

pub async fn doc_open(html: &str) -> Result<Doc>;          // 便捷函数
pub fn extract_rows(resp: &serde_json::Value) -> Vec<&serde_json::Value>; // 取 rows
```

- 全部走 `HostOp`（现有异步桥），**不得**自旋。
- 错误信封解析复用 `parse_host_response`，保留 `code`。

## 7. 验收

| # | 验收项 | 方式 |
|---|---|---|
| A1 | dushe3 列表页 20 行 × 4 字段，与现有 Rust 插件 `parse_items` 输出逐字段一致 | harness test + fixtures |
| A2 | 2000 行合成页 extract < 300 ms | 单测基准 |
| A3 | 库未实现的伪类在请求期被拒，code=`abi`（试跑探测，非黑名单） | 单测 |
| A4 | 超过 2 MB → code=`fuel`；第 9 个 doc → code=`fuel` | 单测 |
| A5 | 主 isolate 在 1 MB 解析期间仍响应（周期 Timer 计数 > 50） | 单测 |
| A6 | `doc.close` 后 extract 同 id → code=`abi` | 单测 |
| A7 | `GrainPlugin.dispose()` 后 Worker 内该插件 docId 全部释放 | 单测（检查 Worker 状态） |
