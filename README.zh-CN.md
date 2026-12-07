# grain_engine

[English](README.md) | **简体中文**

**Flutter 原生的 WASM 插件引擎** —— 用任意语言编写插件，在 VM 级沙箱中运行。

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Engine](https://img.shields.io/badge/engine-wasmtime%20(FFI)-blue.svg)](#)
[![Platforms](https://img.shields.io/badge/platforms-Android%20%C2%B7%20Windows-orange.svg)](#)

> **平台支持**：当前支持 Android 与 Windows。macOS、Linux、Web 为规划中
> （宿主目前 `import 'dart:io'`，Web 无法编译；`native_bootstrap.dart` 只初始化
> Android 与 Windows）。

插件不再绑定单一脚本语言：用 **Rust / Go / AssemblyScript / C / C# / Zig** 等
任何能编译到 WebAssembly 的语言编写，产物是 `.wasm` 二进制 + 内嵌元数据，
装载即读、零执行。宿主（你的 Flutter App）经 FFI 嵌入 wasmtime 运行插件，
沙箱隔离与能力白名单全部由 VM 保证。

对于完全不需要代码的站点，同一引擎还提供**声明式规则格式**（`schema: 1`）：
list / search / detail / watch 用 JSON 描述，由宿主执行，共用同一套传输、
提取与资源闸。规则与 WASM 插件是同一采集底座的两个消费者——
见 [docs/architecture.md](docs/architecture.md)。

## 特性

- **两种加站方式** — 普通站点写十几行 JSON 规则；需要签名 / PoW / 加密的站点
  才升级为 WASM 插件。规则是刻意非图灵完备的 DSL：装载期静态校验，不执行任意代码
- **任意语言写插件** — 统一 ABI + PDK 吸收语言差异，插件作者不受语言绑定
- **VM 级沙箱** — 线性内存隔离；插件仅能调用宿主显式暴露的 `grain_*` 能力，
  无文件系统、无原生网络
- **采集底座（不只是执行器）** — HTTP 会话（每插件独立 cookie、逐跳重定向校验）、
  **GBK/GB18030 字符集探测**、批量 HTML 提取（`doc.open` → `doc.extract` →
  `doc.close`，全部在可 kill 的 worker isolate）、`maccms:*` 与 `hls.variants` 标准库
- **故障隔离** — 插件 panic 只 trap 自身，同进程其他插件照常运行
- **燃料预算（附警告）** — 显式开启的指令预算。**桌面构建下燃料耗尽会 abort 进程**
  （实测：`panic in a function that cannot unwind` → 退出码 127），所以 fuel 只是
  可信插件的成本上限，**绝不是超时机制**——见 [docs/open-issues.md](docs/open-issues.md)
  #17 与 `docs/design/engine-v1-redesign.md` §19
- **有界解析** — 单文档 2 MB、同时 8 份、5 s 硬超时（超时直接 kill worker isolate；
  在 Dart 里这是中断灾难性正则的唯一手段）
- **详情与播放** — 可选 `detail`/`watch` 导出解析分集列表与媒体直链
  （源站需要时一并返回请求头）；规则侧用 `watch` 提取管线 + 多线路 fallback 表达同样的能力
- **元数据内嵌** — 名称/版本/类型/包名存于 `.wasm` custom section，
  不执行任何代码即可读取与索引
- **轻量** — 单插件内存约 2.3MB，冷启动毫秒级
- **开箱即用** — grain_wasm 原生库已内嵌（Windows x64），首次 `instantiate`
  自动落到官方查找目录，无需 setup 命令、无需下载；其他平台执行
  本地 cargo 构建原生库（见 [native/NOTICE.md](native/NOTICE.md)）

## 30 秒上手

**写插件**（Rust，PDK 把 async/ABI 细节全部藏起来）：

```rust
use grain_pdk::{plugin_fn, plugin_meta, Error, Result, Value};

plugin_meta! {
    "name": "示例源",
    "version": "1.0.0",
    "type": "bangumi",
    "package": "example.com",
}

#[plugin_fn]
pub async fn latest(page: u32) -> Result<Value> {
    let resp = grain_pdk::http(
        "GET",
        &format!("https://example.com/latest?page={page}"),
        "{}", "",
    ).await?;
    // 解析 resp.body → 条目列表（serde_json 已在 PDK 依赖里）
    Ok(resp.body.into())
}
```

```bash
cargo build --target wasm32-unknown-unknown --release
# → target/.../release/my_plugin.wasm   就是一个完整插件
```

**用插件**（Dart / Flutter 宿主）：

```dart
final plugin = await GrainPlugin.instantiate('my_plugin.wasm');
final meta   = plugin.metadata;              // 不执行代码，custom section 直读
final latest = await plugin.callLatest(1);   // JSON 字符串
final search = await plugin.callSearch('孤独摇滚');
final detail = await plugin.callDetail(itemUrl);    // 可选导出
final watch  = await plugin.callWatch(episodeUrl);  // 可选导出
plugin.dispose();
```

**……或者只写一条规则**（无代码、无构建步骤）：

```json
{
  "schema": 1,
  "id": "example.com",
  "base": "https://example.com",
  "list": {
    "url": "/latest?page={page}",
    "items": "div.video-item",
    "fields": {
      "title": {"sel": "a", "attr": "title"},
      "url":   {"sel": "a", "attr": "href", "absolute": true},
      "cover": [{"sel": "img", "attr": "data-original", "absolute": true},
                {"sel": "img", "attr": "src", "absolute": true}]
    }
  },
  "watch": {"direct": true}
}
```

```dart
final source = RuleSource.fromJsonText(await File('example.json').readAsString());
final rows   = await source.callLatest(1);   // 同一个 SourceProvider 接口
source.dispose();
```

完整规则语法：[docs/rule-schema.md](docs/rule-schema.md)；现成示例：
`example/harness/rules/360zy.json`、`example/harness/rules/vdm8.json`。

跑通验证套件（真实网络，九项判决；无网络的单测为
`cd example/harness && flutter test test/`）：

```bash
cd pdk/rust && cargo build --target wasm32-unknown-unknown --release
cd ../.. && cd example/harness && flutter pub get
WASM_DIR=../../pdk/rust/target/wasm32-unknown-unknown/release flutter run -d windows --release
```

## 工作原理

```
┌──────────────────────────────────────────────────────────┐
│ 你的 Flutter App                                          │
│  ┌────────────────────────────────────────────────────┐  │
│  │ SourceProvider（latest / search / detail / watch）  │  │
│  └────────┬──────────────────────────────┬────────────┘  │
│           │                              │               │
│  ┌────────▼─────────┐          ┌─────────▼──────────┐    │
│  │ RuleSource       │          │ WasmSource         │    │
│  │ JSON 规则（受限DSL）│        │ GrainPlugin        │    │
│  │ 装载期静态校验    │          │ wasmtime 沙箱      │    │
│  └────────┬─────────┘          └─────────┬──────────┘    │
│           └──────────────┬───────────────┘               │
│  ┌───────────────────────▼───────────────────────────┐   │
│  │ L1 采集底座                                        │   │
│  │  · HTTP 会话（cookie、逐跳重定向校验）             │   │
│  │  · 字符集探测（BOM → 响应头 → meta → GBK）         │   │
│  │  · doc.open/extract/close + regex（worker isolate）│   │
│  │  · 标准库：maccms.* · hls.variants                 │   │
│  │  · 资源闸：2 MB/文档 · 8 份 · 5 s kill-isolate     │   │
│  └───────────────────────┬───────────────────────────┘   │
├────────── ABI v0.2（docs/abi.md 权威）───────────────────┤
│   plugin.wasm（任意语言编译，grain.metadata）             │
│   · 只能 import "grain"：白名单内 9 个能力                │
│   · async fn 由 PDK 宏转状态机，事件驱动                  │
└──────────────────────────────────────────────────────────┘
```

规则与 WASM 插件是**同一底座的两个消费者**——任何一方都不重复实现传输与提取。
与 JS 插件引擎的本质区别：插件是**编译后的二进制**而非脚本文本——
审核者可反编译查看、运行时不含解释器攻击面、性能近原生。规则通道存在的理由：
绝大多数站点根本不需要代码。

## 实测数据（真实网络；复现见 example/harness 与 example/spikes）

| # | 验证项 | 结果 |
|---|--------|------|
| 1 | 真实源拉取 | latest 969ms / 20 条（JS 引擎基线 491ms/17 条，同量级） |
| 2 | 异步桥 | search 436ms 精确命中；host 能力异步结果经 event_wait 直写 |
| 3 | fuel 裁决（2026-12-07） | `spin()` + fuel 100000 → `panic in a function that cannot unwind` → **进程 abort，退出码 127**。`flutter test` 与纯 `dart run` 结果一致，是 cdylib 强制 panic=abort。**fuel 只是成本上限，永远不是超时** |
| 4 | panic 隔离 | `panic()`（wasm `unreachable`）被捕获为类型化错误；同进程新实例照常装载 |
| 5 | 内存曲线 | ~2.3MB/插件（20 实例 RSS 118.6MB） |
| 6 | 复杂校验 | B 站 WBI 签名（nav→置换派生→MD5）全链路演通，实测 176ms/20 条 |
| 7 | 批量提取 | 2000 行页面（696 KB）：解析 + 20×4 批量提取 = **129ms**；旧形态（每字段重解析）同页耗时 **44.6s** |
| 8 | isolate 硬超时 | `Isolate.kill(immediate)` 在截止后约 220ms 终止灾难性正则——所有正则进 worker isolate 的依据 |
| 9 | 真实 GBK（2026-12-07） | 3 个真实 GBK 站（仅 `<meta>` 声明）解码 **0 乱码**；UTF-8 控制组无误判 |

## 与同类方案

| | grain_engine | JS 引擎插件 | 声明式规则（Kazumi 类） |
|---|---|---|---|
| 插件语言 | 任意（WASM） | 仅 JS | 无代码（配置） |
| 表达力上限 | 图灵完备 + 沙箱内自实现算法 | 同左 | 低（表达不了签名/计算） |
| 安全 | VM 硬隔离 + 权限三元组 | 软约束沙箱 | 数据不可执行（最稳） |
| 生态起点 | 开荒 | 成熟 | 成熟 |
| 运行时体积 | wasmtime ~11MB | 引擎 ~1MB | 无 |

grain_engine 刻意**同时覆盖后两列**：普通站点走声明式规则（同一底座、静态资源闸、
无需代码审核），只有需要签名 / PoW / 加密的站点才升级为 WASM 插件。WASM 那一半的
取舍说清楚：用「生态从零」换「表达力 × 安全性 × 多语言作者群」。

## 仓库结构

```
lib/            Dart 引擎包（宿主侧）
                · rules/rule_source.dart   声明式规则解释器
                · doc_worker*.dart         可 kill isolate 中的 HTML 提取
                · http/                    会话、重定向、字符集探测
                · stdlib/                  maccms.* · hls.variants
android/        Flutter 插件模块 —— 携带预构建 Android 运行时库（jniLibs）
native/runtime/ Rust WASM 运行时（crate grain_wasm_dart）+ Android 构建脚本
native/windows-x64/ 预构建 Windows 运行时 DLL
pdk/rust/       Rust PDK + 过程宏 + 示例插件 + 工具链
docs/           abi.md（协议权威）· architecture.md（设计 + ADR）
                · rule-schema.md（规则语法）· plugin-development.md（编写指南）
                · engine-runtime.md（原生构建与分发）
                · design/engine-v1-redesign.md（v1 L0 加固计划）
example/        harness（测试）+ spikes（联网探针，CI 不执行）
```

## Roadmap

- [ ] v1 L0 加固：epoch 时间超时、guest 调用移出 Dart 主 isolate、每实例锁、
      能力注册表 —— 见 [docs/design/engine-v1-redesign.md](docs/design/engine-v1-redesign.md)
- [ ] 规则：热更新、`permissions.net` 通配符、`episodes` 首线路过滤
- [ ] 规则分发：插件清单中的 `kind: "rule"` 条目
- [ ] 经能力注册表向 WASM 插件暴露 `doc.*` 与标准库
- [ ] PDK：AssemblyScript（TS 语法）· Go/TinyGo
- [ ] 宿主能力扩充：WebView 逃生舱（验证码/浏览器指纹场景）、WebSocket
- [ ] `grain_now()` 时钟进口（省一次 HTTP Date 往返）
- [ ] 插件热更新与来源签名校验
- [ ] pub.dev 发布

## 协议与许可

- ABI 版本：v0.2（见 [docs/abi.md](docs/abi.md)，预 v1 前可能调整）
- 本仓库：MIT（© 2026 HW）
- 运行时依赖：内嵌的 WASM 运行时（MIT）→
  [wasmtime](https://wasmtime.dev/)（Apache-2.0），均为成熟开源件
