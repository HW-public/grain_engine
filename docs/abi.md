# grain_engine ABI（唯一权威）

宿主（`lib/src/host_runtime.dart`）与 guest（Rust PDK）共同遵守的 ABI。
本文档为唯一权威；两侧实现均以本文为准。

> **版本状态**：**v1 核心协议已冻结**（见下节「ABI v1」）。v1 仅冻结核心协议层；
> 宿主调用约定（import 同步/可挂起）延后到 **v1.1** 并经 `capabilities[].callModel`
> 表达（§16.5）。下文「Guest 导出」「错误信封」「元数据」等 v0.2 章节在其未被
> v1 节显式修订的范围内仍然有效；冲突处以 v1 节为准。

## ABI v1（核心协议冻结）

### 冻结范围（§16.5）

| 层 | v1 状态 | 内容 |
| --- | --- | --- |
| 核心协议 | ✅ **冻结** | 5 个导出 `alloc`/`dealloc`/`metadata_json`/`take_result`/`free_result`；错误信封（5 错误码 + `ok`）；guest handle 空间（`0x4000_0000` 基址）；`abiVersion`；`capabilities` |
| 宿主调用约定 | ❌ 延后 v1.1 | import 是「同步阻塞 + 回填」还是「可挂起」；以 `capabilities[].callModel` 字段表达 |
| permissions | ✅ **fail-closed（2026-12-08 定稿按实现）** | v1 插件（abiVersion ≥ 1）注入策略后为空 = 全部网络请求被拒（`permission` 信封）；v0.2 插件不注入策略，保持旧行为 |

冻结承诺：v1 冻结后，上述核心协议的破坏性变更必须走 **v2 + 双版本共存期**；
v1.x 内只增不改（新增可选导出、新增 metadata 字段、新增错误码之外的信封字段）。

### metadata v1 字段

`metadata_json()` / custom section `"grain.metadata"` 中的 JSON 对象，v1 新增字段：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `abiVersion` | int | ✅ | ABI 版本号，v1 = `1`。宿主校验 **major**：插件声明版本高于宿主支持版本 → 拒绝装载，错误信封 `code:"abi"`，message 含双方版本。缺省按 `0`（v0.2）处理并 warn |
| `capabilities` | string[] | ✅（v1 插件） | 能力声明，如 `["http","log","md5"]`。宿主只注册「插件声明 ∩ 宿主支持 ∩ 模块实际 import」；v1 语义 fail-closed（未声明 → 拒绝装载），`compatV02()` 过渡模式放行 + warn |
| `permissions` | object | v1 必填（fail-closed） | 权限声明（见下）。v1 插件缺省 = 全部网络请求被拒；私有网段永远默认拒绝，显式 host 也需 `allowPrivateNetwork` 放行（AC10） |
| `maxMemoryBytes` | int | 可选 | 内存配额上限，缺省 **16 MiB**（`16777216`）。宿主 ResourceLimiter 按增量拒绝，`memory.grow` 超限 trap（`SandboxError`） |
> **状态码约定写在哪**：HTTP 传输层对所有状态码一视同仁（能拿到响应就交付
> `status`/`headers`/`body`），因此 **wasm 插件不需要声明任何状态码**——它读
> `status` 自行判断即可。只有声明式规则源（`RuleSource`）需要知道「哪个码算
> 取到了数据」，它在规则里用顶层 `acceptStatus` 声明（见
> `docs/rule-schema.md`）。
| `keyId` | string? | 可选 | 插件分发密钥标识（为 grain_plugins 签名清单预留；引擎 v1 不验证签名，仅透传保留） |

**capabilities 与 permissions 的分工（§16.6 A5）**：capabilities 决定**能否链接**
import；permissions 决定**能否调用**该能力；两者都满足才放行。

`permissions` 对象形状：

```json
{
  "net": ["https://www.example.com:443", "https://*.example.com:443"],
  "log": true,
  "crypto": ["md5", "base64"]
}
```

- `net`：`scheme://host:port` **三元组**数组，`*` 只允许出现在 host 最左一段且
  锚定整段（`*.a.com` 不匹配 `a.com`）；scheme、host、port 三者都要对上，
  port 缺省按 scheme 推导；禁止字符串 `startsWith` 匹配（必须 `Uri.parse`）。
- 私有网段默认拒绝（10/8、172.16/12、192.168/16、169.254/16、fc00::/7、
  `localhost`、`127.0.0.0/8`、`::1`），除非规则里显式写了该 IP。
- 不跟随跨 host 重定向；跟随则对最终 URL 二次校验。
- `log` / `crypto`：布尔 / 算法名数组，语义与 rule-schema 权限节一致。

### 错误信封 v1（5 错误码 + ok）

错误统一为 `{"code":string,"message":string,"detail"?:string,"httpStatus"?:int}`。
v1 信封判别码定稿为 **5 个错误码 + `ok`**：

| code | 语义 | v0.2 来源 | 宿主侧异常 |
| --- | --- | --- | --- |
| `ok` | 信封形式的成功响应（载荷型成功如 `{"status":...}` 不要求信封化） | — | — |
| `plugin` | 插件自身逻辑/业务错误（guest `Error::msg`） | `plugin` | `PluginLogicError` |
| `http` | 宿主能力层失败：**传输层**失败（连不上、超时、TLS 错，无响应体）。能拿到响应的任何状态码都走成功信封 | `http` | `CapabilityError(httpStatus)` |
| `permission` | 能力权限拒绝：主机白名单/权限三元组不匹配（`host not allowed`） | `permission` | `PermissionError` |
| `sandbox` | 沙箱/资源：fuel/epoch 耗尽、内存配额超限、宿主结果表打满、pump 超时 | `fuel` + `timeout` 并入 | `SandboxError` |
| `abi` | 协议违例：缺导出、import 形状不符、非法请求、版本不符、结果缓冲耗尽 | `abi` | `AbiError` |

兼容规则：

- **旧式 v0 信封 `{"error":"..."}` 仍被容忍**：guest 侧按 `plugin` 处理，
  宿主侧回退 `PluginException`（行为与 v0.2 相同）。
- **v0.2 码归一**：解析层把 `fuel`/`timeout` 映射为 `sandbox`（detail 保留原文）；
  guest PDK `parse_host_response` 与宿主信封解析都按此归一，之后内部只出现 v1 五码。
- trap 不走信封（与 v0.2 相同）：trap 由宿主执行层捕获包装为 `SandboxError`。

### `abi_info()` 可选导出（v1 新增，诊断用途）

```
abi_info() -> ptr   // NUL 结尾 JSON，每次调用新分配；宿主读后 free_result
```

返回 `{"abiVersion":1,"capabilities":[...],"exports":["alloc",...]}`。

⚠️ **仅限诊断，不用于安全判定**（§16.6 A2）：它运行在沙箱内，运行期可被插件
代码随意伪造；装载决策只信 custom section / `metadata_json()`（两者等价，
编译期嵌入）。宿主可选择在装载后调用它做一致性对账，不一致仅记 warn 日志。

### `last_error_for(handle)`（v1 新增导出，按任务取错误）

```
last_error_for(handle:i32) -> ptr   // 0 = 该 handle 无错误；非 0 = 错误信封，读后 free_result
```

- v0.2 的 `last_error()` 是全局单槽：并发任务互相覆盖错误（M3）。
  v1 **新增** `last_error_for(handle)`：guest 侧错误表按 task handle 分槽，
  `take_result(handle)==0` 出错时宿主取 `last_error_for(handle)` 得到**该任务**的错误。
- **旧导出 `last_error()` 签名与语义不变**（仍返回最近错误并清槽），
  旧宿主无需改动即可运行（§16.6 A1——不改签名是硬约束）。
- 宿主调用约定：**优先 `last_error_for(handle)`，模块无此导出时回退 `last_error()`**。
- 每个错误指针只取一次（take-and-clear，与 `last_error()` 相同）；
  任务经 `free_result` 回收时其错误槽一并清除。
- **PDK 现状（2026-12-07）**：`grain_pdk` 已导出 `last_error_for(handle)`，
  错误表按 handle 分槽；`last_error()` 语义保持不变。
- **宿主现状（2026-12-08）**：同步与异步两条 pump 路径都已实现「优先
  `last_error_for(handle)`，无该导出时回退 `last_error()`」，判决项
  `ac_last_error_for_test.dart`（AC17）。

### v0.2 → v1 兼容矩阵（§12.5）

| 插件状态 | 默认行为 | `compatV02()` 模式 |
| --- | --- | --- |
| 无 `abiVersion`（v0.2 旧插件） | 拒绝，错误提示升级 | 按 v0.2 处理 + warn |
| `abiVersion:1` 但无 `capabilities` | 拒绝（fail-closed） | 放行，按「全部已注册能力」处理 + warn |
| 有 `capabilities` 但无 `permissions` | 拒绝 | 放行，按「宿主策略」处理 + warn |
| 完整声明 | 正常 | 正常 |

> ⚠️ **实现勘误（2026-12-08）**：`compatV02()` API 未按矩阵落地。实际行为：
> v0.2 插件（无 abiVersion）默认保持旧行为（不注入策略、不拒绝），v1 插件
> fail-closed。矩阵右列描述的过渡语义由「v0.2 默认放行」隐式覆盖。若未来
> 需要显式 compatV02 开关，按本矩阵实现并在此处更新。

### guest 导出（v1 视角）

核心 5 导出冻结：`alloc` / `dealloc` / `metadata_json` / `take_result` /
`free_result`。`latest`/`search`/`detail`/`watch` 属于**冻结层之上的业务导出**
（非核心协议），v1.1+ 的调用约定演进不影响它们的存在性。v1 新增
`last_error_for`（上节）与可选 `abi_info`。guest handle 空间
（`0x4000_0000` 基址、host handle < `0x4000_0000`）冻结。

## 总览（v0.2 原文）

- 目标：`wasm32-unknown-unknown`，无 WASI。宿主能力全部经 `import "grain"` 注入。
- 字符串 ABI：所有跨边界缓冲区均为 **NUL 结尾 UTF-8 串**（guest 分配；宿主读前
  strlen；宿主写入必须显式写 NUL——复用的 ABI 堆块不保证零填充）。
- guest 侧 ABI 堆为 2MB 静态堆（first-fit 空闲链表），块头自带长度，
  `dealloc` 忽略 len 参数。

## Guest 导出（11 项，与宿主严格校验清单一一对应）

| 导出 | 说明 |
| --- | --- |
| `alloc(len) -> ptr` | ABI 堆分配 |
| `dealloc(ptr, len)` | 释放（len 仅 ABI 兼容保留，长度从块头读） |
| `metadata_json() -> ptr` | NUL 结尾 JSON；**每次调用新分配**（宿主读完调 `free_result(ptr)`，缓存会悬垂） |
| `latest(page) -> handle` | 0 = 立即失败（宿主调 `last_error`）；非 0 = guest handle |
| `search(kw_ptr) -> handle` | 同上；kw 是宿主写入的 NUL 结尾 UTF-8 串 |
| `category(cat_ptr, page) -> handle` | **可选导出**（v1.x 增量）；cat 为宿主写入的 NUL 结尾 UTF-8 分类名，page 为 i32（1 起）；语义同 `latest`/`search`。插件未实现时宿主 `callCategory` 抛 `AbiError`。未知分类由插件返回 `plugin` 错误信封 |
| `detail(url_ptr) -> handle` | **v0.2 可选导出**；url 同上；结果 JSON 契约见下节。插件未实现时宿主 `callDetail` 抛 `AbiError` |
| `watch(url_ptr) -> handle` | **v0.2 可选导出**；url 同上；结果 JSON 契约见下节。插件未实现时宿主 `callWatch` 抛 `AbiError` |
| `take_result(handle) -> ptr` | 0 = 未完成或出错（**宿主应查 `last_error()` 区分**）；非 0 = NUL 结尾 JSON 指针，读完 `free_result(ptr)` |
| `last_error() -> ptr` | NUL 结尾**错误信封** `{"code":"plugin\|http\|abi\|fuel\|permission\|timeout","message","detail"?,"httpStatus"?}`；无错误返回 0；读后所有权归宿主（free_result 释放） |
| `free_result(ptr)` | 释放结果/错误/元数据指针（task 结果同时移除 task；每个指针只调一次） |
| `memory` | 线性内存导出 |

`detail`/`watch` 与 `latest`/`search` 共用同一条异步桥：返回 guest handle，
宿主 pump 轮询 `take_result`，错误经 `last_error` 上报。

guest handle 形如 `0x40000000 | slab_index`，永不与 host handle（<0x40000000）混淆。

## 结果 JSON 契约（v0.2 新增）

`latest`/`search`/`category` 返回**条目数组**，条目形状由插件自定义（本仓库示例插件为
`{"title","url","cover","update"}`）。`detail`/`watch` 返回**单个对象**：

### detail(url) -> object

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `title` | string | 作品标题 |
| `cover` | string | 封面 URL（无封面时为空串） |
| `description` | string | 简介（无简介时为空串） |
| `episodes` | array | 分集列表，元素为 `{"title":string,"url":string}` |

`episodes[].url` 是**插件私有协议值**，供调用方原样回传给同一插件的
`watch`；宿主不得解析其结构。`detail` 的入参 `url` 通常是 `latest`/`search`
返回条目的 `url` 字段。

### watch(url) -> object

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `url` | string | 可直接请求的媒体地址（HTTP 直链） |
| `headers` | object? | 可选请求头（如 `Referer`/`User-Agent`）；省略表示无需额外头 |

### 示例插件约定

- **360zy**：`detail` 的 `episode.url` 取自 maccms `vod_play_url` 的直链；
  `watch` 原样返回 `{"url": url}`（maccms 提供直链，无需二次解析）。
- **bili-wbi**：`episode.url` 编码为 `{bvid}|{cid}|{page}`（竖线分隔的
  **私有协议**）。`watch` 解析后调用 WBI 签名的 playurl：`fnval=16` 优先取
  `data.dash.video` 中最高 `bandwidth` 的 `baseUrl`，失败回退
  `data.durl[0].url`；返回对象带 `Referer: https://www.bilibili.com` 与
  `User-Agent` 请求头。

## Host import（module "grain"）

| import | 响应 JSON |
| --- | --- |
| `grain_log(level, ptr, len)` | —；level 0=debug 1=info 2=warn 3=error |
| `grain_http_request(req_ptr, req_len) -> handle` | req `{"url","method","headers":{...},"body"}`；resp `{"status":int,"headers":{...},"body":"..."}` 或错误信封 |
| `grain_xpath_query(html_ptr,html_len,xpath_ptr,xpath_len) -> handle` | `{"results":["text",...]}` 或错误信封 |
| `grain_doc_open(html_ptr, html_len) -> handle` | `{"docId":int}` 或错误信封。解析一次、可反复 extract。页面上限 2 MB（超限 `fuel`），同时打开上限 8 份 |
| `grain_doc_extract(doc_id, req_ptr, req_len) -> handle` | 请求 `{"items":"css","fields":{...},"limit","skip","baseUrl"}`；响应 `{"rows":[{...}]}` 或错误信封。形状与选择器约束见 `docs/m1-contract.md` §2/§4 |
| `grain_doc_close(doc_id) -> handle` | `{"ok":true}` 或错误信封；关闭后再 extract 同 id 返回 `abi` |
| `grain_crypto_md5(ptr, len) -> handle` | `{"value":"hex"}` 或错误信封 |
| `grain_crypto_base64_encode(ptr, len) -> handle` | `{"value":"b64"}` 或错误信封 |
| `grain_event_wait(handle, buf_ptr, buf_cap) -> i32` | 0=未完成；-1=buf 太小（guest 翻倍重试）；-2=未知 handle；>0=已写入 buf 的响应 JSON 字节数 |

http 响应的 `headers` 必须含原始 `Date` 头——wasm 内无时钟，插件靠它推导时间。

**任何状态码都是成功往返**：一次 HTTP 交换只要拿到了响应，宿主就把
`status`/`headers`/`body` 原样放进成功信封——包括 4xx/5xx 与非标准状态码
（如反爬挑战页常用的 850）。插件据此自行判断语义；丢弃正文只会让这类
页面无法处理。传输层失败（连不上、超时、TLS 错）才回 `code:"http"` 信封，
此时没有可用的响应体。

响应体按 `Content-Type` charset → 前 4 KB 内 `<meta charset>` → 严格 UTF-8 →
GBK 回退的顺序解码，支持 utf-8、gbk（gb2312/gb18030 归一化）、big5、latin1。
每个插件实例持有独立的内存 cookie jar，自动处理 `Set-Cookie` 与后续请求的
`Cookie`。重定向由宿主手动跟随，最多 5 跳；初始 URL 与每一跳都校验
`allowedHosts`，任一跳不通过返回 `code:"permission"`（不是 `fuel`）。

`grain_doc_*` 是批量提取原语：一次解析 + 一次调用返回 N 行 × M 字段，
替代「每取一个字段就重新解析一遍」。解析与选择器执行全部在宿主侧的 worker
isolate 进行，单次调用 5 s 硬超时（超时 kill 并重建 worker），因此**插件内
不需要、也不应该自旋等待**。它是可选 import——未声明则宿主不注册。

## 错误信封（v0.1 新增）

错误统一为 `{"code":string,"message":string,"detail"?:string,"httpStatus"?:int}`：

| code | 语义 | 宿主侧异常 |
| --- | --- | --- |
| `plugin` | 插件自身逻辑/业务错误（guest `Error::msg`） | `PluginLogicError` |
| `http` | 宿主能力层失败：传输层失败（连不上、超时、TLS 错）；有响应时任何状态码都是成功信封 | `CapabilityError(httpStatus)` |
| `abi` | 协议违例：缺导出、import 形状不符、非法请求、结果缓冲耗尽 | `AbiError` |
| `fuel` | 沙箱/资源：fuel 耗尽、宿主结果表打满 | `SandboxError` |
| `permission` | 能力权限拒绝：主机白名单/权限三元组不匹配（`host not allowed`） | `PermissionError` |
| `timeout` | 宿主泵超时（pump 默认预算 30s，`callLatest/callSearch/callDetail/callWatch(timeout:)`） | `TimeoutError` |

- guest PDK `Error` 带 `code` 字段；`last_error()` 输出本信封。
- **trap 不走信封**：guest panic / `unreachable` / fuel 耗尽导致的 wasm trap
  由宿主执行层捕获后包装为 `SandboxError`，原始 trap 文本进 `detail`。
- 宿主能力层（`_runHttp` 等）失败时把带 code 的信封透传给插件，PDK
  `parse_host_response` 归一化保留 code。
- 宿主 pump 解析信封按上表类型化抛出；**旧式 v0 信封 `{"error":"..."}`
  仍被容忍**：guest 侧按 `plugin` 处理，宿主侧回退 `PluginException`。
- 宿主另设每插件日志环（上限 500 条）：guest `grain_log` 与该插件的
  宿主侧事件（http 异常、event_wait 错误、fuel/trap）进同一环，
  `GrainPlugin.logs` 读取；日志接收器 `GrainLogger` 可在 instantiate 注入。

## v0 → v0.1 差异

1. `grain_log` 签名 `(msg_ptr, msg_len)` → `(level:i32, msg_ptr, msg_len)`。
2. 错误通道 `{"error":"..."}` → 结构化错误信封（上节）。
3. **兼容性**：v0 插件必须**用 v0.1 PDK 重编译**——`grain_log` import
    arity 变更使旧 wasm 无法实例化（instantiate 会报 import 不匹配）；
   错误信封双向容忍只是过渡期的解析兜底。

## v0.1 → v0.2 差异

**纯新增，无破坏性变更。**

1. guest 新增可选导出 `detail(url)` 与 `watch(url)`；宿主新增
   `callDetail(url)` / `callWatch(url)`（与 `callLatest`/`callSearch` 同款泵）。
2. 导出清单 9 → 11。未实现这两个导出的插件在宿主调用时抛 `AbiError`
   （与缺失 `search` 同款文案），不影响其他调用。
3. **兼容性**：v0.1 插件**无需重编译**即可继续运行；需要详情/播放能力的插件
   按需实现两个导出即可。

参考实现：`pdk/rust/tools/mock_host.mjs`（Node，含异步时延模拟、错误通道与
detail/watch 路由演示）。

## 异步桥（核心结论）

grain_wasm 的 import 是纯同步 Dart 闭包，guest 调用栈无法挂起，grain_wasm 无
async import。落地架构（guest PDK 的 async/await 状态机 + 宿主泵）：

1. 宿主调 `latest(page)` → `#[plugin_fn]` 生成的导出函数把插件 async fn 装进
   task slab，**同步做完所有能做的**，立即返回 handle。
2. 状态机本体由 Rust async/await 编译器生成（插件作者无感）。
3. 宿主轮询 `take_result(handle)`：每次调用 poll 一次 future（noop waker）。
   - `Pending` → 返回 0；宿主 await 自己的 dio Future 后再次轮询。
   - `Ready(Ok(json))` → 结果写进 NUL 结尾缓冲，返回指针。
   - `Ready(Err)` → 置 `last_error` 并返回 0（出错终态，重轮询会重复上报）。
4. future 内部 `await grain_pdk::http(...)`：第一次 poll 调
   `grain_http_request` import 拿 host handle 后 Pending；之后每次 poll 调
   `grain_event_wait(handle, buf, cap)` 同步检查——宿主 Future 已完成则把响应
   JSON 写进 guest 内存返回字节数，future 当场继续推进。

限制：guest 不得在任何导出函数里自旋等 host（卡死事件循环且烧 fuel）；
异步边界只能走「handle + event_wait 直写 + 宿主泵」。

实现注记（v1.1，`offMainIsolate` 默认开启）：guest 跑在 frb 线程池，能力
import 经 `HostCallEvent` 流回到主 isolate 执行，宿主完成后 `post_event_response`
预置响应；随后 guest 的 `grain_event_wait` 由原生层在该 worker 上直接应答
（读预置响应 → 写 guest 内存 → 返回字节数）。语义与上表完全一致，只是
不再经过主 isolate 写内存（那会争夺 worker 持有的实例锁）。

## 元数据

`grain_pdk::plugin_meta!{ "name": "...", ... }` 展开为：
- 常量 JSON（编译期 `concat!` 拼接）
- `#[used] #[link_section = "grain.metadata"]` 静态字节 → wasm custom section
  （宿主从原始 wasm 字节解析；guest 编译期嵌入，无需 build.rs/wasm-opt）
- ABI 导出 `metadata_json()`（NUL 结尾缓冲，每次调用新分配）

宏接受 **JSON 字面量语法**（2026-12-07 起）：裸键或带引号键、数组、嵌套对象
（`permissions` 必需）、负数、`true/false/null`、尾逗号均可；旧的「全引号标量」
写法继续有效。每个 crate 调用一次。示例：

```rust
plugin_meta! {
    abiVersion: 1,
    name: "示例站",
    nsfw: false,
    capabilities: ["http", "log"],
    permissions: {
        net: ["https://a.com:443", "https://*.b.com:443"],
        log: true,
    },
}
```

## ABI 强制校验规则

宿主 `instantiate` 对「真正使用 grain 能力」的插件（声明了 grain import 或
带有 `metadata_json`/`latest`/`search`/`detail`/`watch`/`take_result`/`last_error`
导出）强制要求 `alloc`/`dealloc`/`take_result`/`free_result` 四个导出；
`detail`/`watch` 本身是可选导出，不要求存在。裸探针模块
（如 panic_test 只有 spin/panic/add）放行。

## 性能数据（六项验证，2026-11-19 实测）

| # | 验证项 | 结果 |
|---|--------|------|
| 1 | latest 耗时/条数 | 969 ms / 20 条（真实 360资源数据；冷启动首轮 ~12s 为 7 域名串行故障转移，稳态 ~1s） |
| 2 | 异步桥（http/xpath/crypto） | search("孤独摇滚") 436 ms 精确命中，dio→event_wait 直写链路 |
| 3 | fuel 掐死死循环 | spin() 0~5 ms 内 trap：`all fuel consumed by WebAssembly`（100000 fuel 耗尽） |
| 4 | panic 恢复 | trap（`wasm unreachable`）被宿主捕获，之后同进程新实例正常装载 |
| 5 | 内存曲线 | RSS 1→73.8 MB，5→87.8，10→98.0，20→118.6 MB，约 2~2.6 MB/插件 |
| 6 | WBI 签名全流程 | latest（免签名 /popular）176 ms / 20 条真实数据；search 被源站风控拦截（机房 IP），签名链经 mock 宿主 + Python 参考向量验证 |

harness 在六项之后另有 [7]/[8] 两项 detail/watch 判决（360zy 详情 → 首集
直链 → HTTP 200/206 校验），其结果取决于运行环境的真实网络。

## 宿主环境踩坑记录

- **grain_wasm 原生库不在 pub 包**：首次使用需 本地 cargo 构建原生库（见 native/NOTICE.md） 从
  github releases 拉取（约 20MB），网络受限环境需重试或断点续传。
- **Windows GUI runner 不透传 argv**：`Platform.executableArguments` 拿不到
  启动参数，harness 用 `WASM_DIR` 环境变量覆盖插件目录。
- **Rust extern import 默认进 `env` module**：必须
  `#[link(wasm_import_module = "grain")]` 才能对上宿主注册的 module "grain"
  （PDK 已处理，插件作者无感）。
- **wasm 内存增长会 detach 宿主侧 DataView**：宿主每次访问线性内存都要新建视图。
- **import 回调里抛异常会直接 segfault 整个进程**（grain_wasm 实测）：宿主侧
  event_wait 把异常兜成 -2 未知 handle，错误细节走宿主日志。
- **dio 把响应 header 名规范为小写**（`date`），guest 按 ABI 约定大小写敏感查
  `Date`——宿主在 headerMap 补规范大小写键。

## guest 侧踩坑记录

1. **无 MSVC**：proc-macro 等宿主构件需要链接器；用 rustc 自带
   `rust-lld.exe`（`.cargo/config.toml` 已配置），无需安装 VS Build Tools。
2. **`concat!` 吃字面量内容不给引号**：`plugin_meta!` 的键要自己包 `\"`；
   而 `stringify!` 保留字面量源码文本（自带引号）——两者行为相反，别混。
3. **宏插值 `#pt.ty`** 会被解析成插值 `pt` + 字面 `.ty`，要先 `let ty = &pt.ty`。
4. **复用的 ABI 堆块不保证零填充**：宿主往 `alloc` 返回的内存写字符串必须
   显式写 NUL 结尾。
5. **wasm 内无时钟**：需要时间参数（如按更新小时过滤、WBI 的 wts）只能从
   响应 `Date` 头推导；ABI v1 若加 `grain_now()` 可省一次请求。
