# grain_engine 插件开发指南

## 快速开始（Rust）

前置：Rust stable + target `wasm32-unknown-unknown`。

```bash
rustup target add wasm32-unknown-unknown
cd pdk/rust
cargo build --target wasm32-unknown-unknown --release
# 产物：target/wasm32-unknown-unknown/release/*.wasm
```

### 最小插件

```rust
use grain_pdk::{plugin_fn, plugin_meta, Result};
use serde_json::{json, Value};

plugin_meta! {
    "name": "我的插件",
    "version": "v0.1.0",
    "type": "bangumi",
    "package": "example.com",
    "author": "me",
    "lang": "zh-cn",
    "webSite": "https://example.com",
    "nsfw": false,
}

#[plugin_fn]
pub async fn latest(page: u32) -> Result<Value> {
    let resp = grain_pdk::http(
        "GET",
        &format!("https://example.com/api?page={}", page),
        "{}",
        "",
    ).await?;
    let v = resp.json()?;
    Ok(json!([]))
}

#[plugin_fn]
pub async fn search(keyword: String) -> Result<Value> {
    // keyword 是宿主写入的 NUL 结尾 UTF-8 串，宏自动解码
    Ok(json!([]))
}
```

`#[plugin_fn]` 把 `async fn` 转成 ABI 导出：函数体装进 task slab，
返回 guest handle，异步状态机由编译器生成，**插件作者完全无感**。

参数映射：`u32`/`i32` ← i32；`u64`/`i64` ← i64；`String` ← kw_ptr（NUL 结尾串）。
返回类型必须是 `Result<T, E>`（`T: serde::Serialize`，`E: Display`）。

### 宿主能力（全部异步，沙箱内 await 即可）

| PDK API | 说明 |
| --- | --- |
| `grain_pdk::http(method, url, headers_json, body)` | 宿主代发 HTTP；响应含 `status`/`headers`/`body` |
| `grain_pdk::xpath_query(html, xpath)` | 宿主 XPath 查询，返回文本数组 |
| `grain_pdk::Doc::open(html)` → `.extract(req)` → `.close()` | 批量 HTML 提取：解析一次，返回 N 行 × M 字段（`items` 选择器 + `fields` 形状，同 `docs/m1-contract.md` §2）。比逐字段 XPath 快两三个数量级；2 MB/8 份/5 s 上限 |
| `grain_pdk::host_md5(data)` / `host_base64(data)` | 宿主加密（插件内也有纯 Rust `md5_hex`/`base64_encode` 可对照） |
| `grain_pdk::log(level, msg)` | 宿主日志（`LogLevel::Debug/Info/Warn/Error`，进宿主每插件日志环） |
| `grain_pdk::urlencode(s)` / `md5_hex(b)` / `base64_encode(b)` | 纯 Rust 计算原语，不依赖宿主 |
| `grain_pdk::http_date_hour_utc(s)` / `http_date_to_unix(s)` | HTTP Date 头解析（wasm 内唯一时间来源） |

要点：
- **wasm 内无时钟**：需要时间就从 HTTP 响应 `Date` 头推导（见上表）。
- **不要自旋等宿主**：任何导出函数里死循环等结果会卡死事件循环并烧光 fuel；
  异步边界只能 await PDK 的宿主操作。
- 纯计算（签名、编码、解析）尽量在插件内做（纯 Rust 原语），只有 IO 走宿主。

### 验证插件

```bash
# 单元测试（宿主，rust-lld 链接）
cargo test -p grain-pdk -p plugin-bili-wbi

# Node mock 宿主端到端（无需真实网络）
node tools/mock_host.mjs target/wasm32-unknown-unknown/release/plugin_360zy.wasm latest
node tools/mock_host.mjs target/wasm32-unknown-unknown/release/plugin_bili_wbi.wasm search "鬼灭"

# 检查 wasm 二进制（custom section/import/export）
python tools/inspect_wasm.py target/wasm32-unknown-unknown/release/plugin_360zy.wasm
```

### 在宿主（Dart/Flutter）中装载

```dart
final plugin = await GrainPlugin.instantiate('plugin_360zy.wasm');
final latest = await plugin.callLatest(1);
final search = await plugin.callSearch('孤独摇滚');
print(plugin.metadata); // custom section grain.metadata
plugin.dispose();
```

资源控制：
- `GrainPlugin.instantiate(path, consumeFuel: true, fuelAmount: 100000)`
  给插件加 fuel 上限（指令预算）。
- `perCallFuel: N`（需 `consumeFuel: true`）是**每次调用**的预算：宿主在每次
  `latest`/`search`/`detail`/`watch` 进入 guest 前补足 N（同步与异步传输两条
  路径都一样）。需要单次跑重计算的插件（签名、PoW 一类）靠它声明自己的算力
  需求，不必让宿主为所有插件统一调高预算。
- 插件也可以在自己的 metadata 里写 `"perCallFuel": N` 自报需求，宿主读到后
  按「宿主上限 与 插件申请 取较小值」生效；插件不写就沿用宿主配置。这样同一个
  引擎既能装轻量插件，也能装需要更多算力的插件，而无需为每个插件改宿主代码。
- `GrainPlugin.instantiate(path, epochInterruption: true, epochTickMillis: 100)`
  按**时间**中断（wasmtime 后端）：引擎每 `epochTickMillis` 递增 epoch，
  guest 调用超过预算即被 trap。用 `plugin.setGuestCallBudget(Duration(...))`
  设单次调用预算（默认 30 s）。
- `GrainPlugin.instantiate(path, maxMemoryBytes: 16 * 1024 * 1024)` 设线性内存配额
  （默认 16 MiB），超出即 `memory.grow` 失败。
- trap（guest panic/unreachable/fuel 耗尽/epoch 到期）只影响该实例，宿主进程与
  其他插件不受影响，异常可由 Dart 捕获。

> **结论修正（2026-12-07）：fuel 耗尽与 epoch 到期都是可捕获的 trap，不再
> abort 进程。**
> 早前的「fuel 耗尽 → `panic in a function that cannot unwind` → 进程退出 127」
> 判定是 **wasmtime 14 在 Windows 上的库调用 ABI bug**：trap 通过 SEH 展开穿越
> 了 `extern "C"`（nounwind）帧，现代 rustc 检测到后直接 abort——与 `panic=abort`
> 无关。仓库内置的 `native/runtime/vendor/wasmtime-runtime` 把这些帧声明为
> `extern "C-unwind"` 后，两种 trap 都返回普通错误（`wasm trap: all fuel
> consumed` / `wasm trap: interrupt`），进程存活、Dart 可捕获。
> 复现：`example/spikes/bin/s5_fuel_abort.dart`（fuel）与 `s7_epoch_abort.dart`
> （epoch）。**新平台/新工具链接入时务必先跑这两个 spike 复核。**
>
> 仍建议：fuel 是**指令预算**不是超时，成本可预测性差；需要「按时间掐死」
> 用 `epochInterruption`（epoch 是粗粒度，精度约一个 tick）。wasmi 后端
> （armv7）没有 epoch，只能靠 fuel。

完整示例见 `example/harness/`（`flutter run -d windows --release`，
`WASM_DIR` 环境变量指向 wasm 产物目录）。

## 其他语言（规划）

ABI 与语言无关：任何能编译到 `wasm32-unknown-unknown` 的语言都可以写插件，
只需实现 [ABI v0.2](abi.md) 的 11 个导出（其中 `detail`/`watch` 可选）并
import module "grain" 的 6 个函数。

- **AssemblyScript**：与 JS 心智最接近，适合前端开发者；规划提供
  as-grain-pdk 绑定层（尚无排期）。
- **TinyGo / C / Zig**：同样可行，遵循 ABI 文档手工实现导出即可。

非 Rust 语言插件在落地前的临时方案：用 Rust PDK 写薄包装，内部通过
stdio 协议桥接外部进程（会破坏单沙箱模型，不推荐）。
