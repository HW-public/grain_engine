# grain_engine

[English](README.md) | **简体中文**

**A WASM plugin engine, native to Flutter** — write plugins in any language and run them in a VM-grade sandbox.

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Engine](https://img.shields.io/badge/engine-wasmtime%20(FFI)-blue.svg)](#)
[![Platforms](https://img.shields.io/badge/platforms-Android%20%C2%B7%20Windows-orange.svg)](#)

> **Platform support:** Android and Windows are supported today. macOS, Linux
> and Web are planned (the host currently imports `dart:io`, so Web does not
> compile; `native_bootstrap.dart` initializes only Android and Windows).

Plugins are no longer bound to a single scripting language: write them in **Rust,
Go, AssemblyScript, C, C#, Zig** — any language that compiles to WebAssembly.
The artifact is a `.wasm` binary with embedded metadata, readable at load time
with zero execution. Your Flutter app embeds wasmtime over FFI to run plugins;
isolation and capability whitelisting are enforced by the VM itself.

And for sites that don't need code at all, the same engine ships a
**declarative rule format** (`schema: 1`): list / search / detail / watch are
described in JSON, executed by the host with the same transport, extraction and
sandbox limits. Rules and WASM plugins are two consumers of one collection
substrate — see [docs/architecture.md](docs/architecture.md).

## Features

- **Two ways to add a source** — a ~15-line JSON rule for ordinary sites, a WASM
  plugin when the site needs signing / PoW / crypto. Rules are a deliberately
  non-Turing-complete DSL: statically validated at load, no arbitrary code
- **Any-language plugins** — one ABI + per-language PDKs absorb the differences;
  plugin authors are not locked into a language
- **VM-grade sandbox** — linear-memory isolation; plugins can only call the
  `grain_*` capabilities the host explicitly exposes. No filesystem, no native
  networking
- **Collection substrate (not just an executor)** — HTTP session with per-plugin
  cookies and hop-by-hop redirect checks, **GBK/GB18030 charset detection**,
  batched HTML extraction (`doc.open` → `doc.extract` → `doc.close`, all in a
  kill-able worker isolate), `maccms:*` and `hls.variants` standard library
- **Fault isolation** — a panicking plugin traps alone; other instances in the
  same process keep running
- **Fuel budget, with a warning** — opt-in instruction budget. Fuel exhaustion is
  a catchable trap on the desktop build (the earlier "aborts the process /
  exit 127" reading was a wasmtime 14 `extern "C"` frame bug; wasmtime 51 now
  returns it as a normal error without a vendor patch), but fuel counts
  instructions, not time, so it stays
  a cost cap for trusted plugins and **never a timeout mechanism** — see
  [docs/plugin-development.md](docs/plugin-development.md) and
  `docs/design/engine-v1-redesign.md` §19
- **Bounded parsing** — 2 MB per document, 8 concurrent docs, 5 s hard timeout
  enforced by killing the worker isolate (the only way to interrupt a
  catastrophic regex in Dart)
- **Detail & playback** — optional `detail`/`watch` exports resolve episode
  lists and direct media URLs (with request headers where the source needs them);
  rules express the same via a `watch` extract pipeline with multi-line fallback
- **Embedded metadata** — name/version/type/package live in a `.wasm` custom
  section; index and inspect plugins without executing a single instruction
- **Lightweight** — ~2.3MB per plugin, millisecond-class cold start
- **Batteries included** — the grain_wasm native library is embedded (Windows
  x64); the first `instantiate` places it into grain_wasm's official lookup
  directory automatically — no setup command, no download. Other platforms:
  本地 cargo 构建原生库（见 native/NOTICE.md） (see [native/NOTICE.md](native/NOTICE.md))

## Quickstart

**Author a plugin** (Rust — the PDK hides all async/ABI details):

```rust
use grain_pdk::{plugin_fn, plugin_meta, Error, Result, Value};

plugin_meta! {
    "name": "Example Source",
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
    // Parse resp.body into an item list (serde_json is already a PDK dependency)
    Ok(resp.body.into())
}
```

```bash
cargo build --target wasm32-unknown-unknown --release
# → target/.../release/my_plugin.wasm   — that's a complete plugin
```

**Consume a plugin** (Dart / Flutter host):

```dart
final plugin = await GrainPlugin.instantiate('my_plugin.wasm');
final meta   = plugin.metadata;              // custom section, zero execution
final latest = await plugin.callLatest(1);   // JSON string
final search = await plugin.callSearch('Lycoris Recoil');
final detail = await plugin.callDetail(itemUrl);    // optional export
final watch  = await plugin.callWatch(episodeUrl);  // optional export
plugin.dispose();
```

**…or just write a rule** (no code, no build step):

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
final rows   = await source.callLatest(1);   // same SourceProvider interface
source.dispose();
```

Full rule syntax: [docs/rule-schema.md](docs/rule-schema.md). Worked examples:
`example/harness/rules/360zy.json`, `example/harness/rules/vdm8.json`.

Run the verification suite (real network, nine verdicts; the network-free unit
suite is `cd example/harness && flutter test test/`):

```bash
cd pdk/rust && cargo build --target wasm32-unknown-unknown --release
cd ../.. && cd example/harness && flutter pub get
WASM_DIR=../../pdk/rust/target/wasm32-unknown-unknown/release flutter run -d windows --release
```

## How it works

```
┌──────────────────────────────────────────────────────────┐
│ Your Flutter App                                          │
│  ┌────────────────────────────────────────────────────┐  │
│  │ SourceProvider (latest / search / detail / watch)   │  │
│  └────────┬──────────────────────────────┬────────────┘  │
│           │                              │               │
│  ┌────────▼─────────┐          ┌─────────▼──────────┐    │
│  │ RuleSource       │          │ WasmSource         │    │
│  │ JSON rule (DSL)  │          │ GrainPlugin        │    │
│  │ statically valid.│          │ wasmtime sandbox   │    │
│  └────────┬─────────┘          └─────────┬──────────┘    │
│           └──────────────┬───────────────┘               │
│  ┌───────────────────────▼───────────────────────────┐   │
│  │ L1 collection substrate                            │   │
│  │  · HTTP session (cookies, per-hop redirect checks) │   │
│  │  · charset detection (BOM → header → meta → GBK)   │   │
│  │  · doc.open/extract/close + regex  (worker isolate)│   │
│  │  · stdlib: maccms.* · hls.variants                 │   │
│  │  · limits: 2 MB/doc · 8 docs · 5 s kill-isolate    │   │
│  └───────────────────────┬───────────────────────────┘   │
├──── ABI v1 core protocol (authoritative: docs/abi.md) ───┤
│   plugin.wasm (any language, grain.metadata)             │
│   · may only import "grain": 9 caps + event_wait         │
│   · async fns compiled to state machines by PDK          │
└──────────────────────────────────────────────────────────┘
```

Rules and WASM plugins are **two consumers of one substrate** — neither
reimplements transport or extraction. The essential difference from JS plugin
engines: a plugin is a **compiled binary**, not a script — reviewers can inspect
it, the runtime exposes no interpreter attack surface, and performance is
near-native. The rule path exists because most sites don't need code at all.

## Measured results (nine verdicts, real network; reproduce via example/harness and example/spikes)

| # | Verdict | Result |
|---|---------|--------|
| 1 | Real-source fetch | latest 969ms / 20 items (JS-engine baseline 491ms/17, same class) |
| 2 | Async bridge | search 436ms, exact hit; async host results via event_wait direct write |
| 3 | Fuel verdict (2026-12-07, corrected) | `spin()` + fuel 100000 → catchable `wasm trap: all fuel consumed`; the host process stays alive and a fresh instance runs. The earlier abort/exit 127 reading was a wasmtime 14 `extern "C"` frame bug (since fixed upstream; wasmtime 51 returns traps as normal errors). **Fuel is a cost cap, never a timeout** |
| 4 | Panic isolation | `panic()` (wasm `unreachable`) caught as a typed error; new instance loads normally in-process |
| 5 | Memory curve | ~2.3MB per plugin (20 instances: 118.6MB RSS) |
| 6 | Complex validation | Bilibili WBI signing (nav → key derivation → MD5) end-to-end, 176ms/20 items |
| 7 | Batch extraction | 2000-row page (696 KB): parse + 20×4 batched extract = **129ms**; the old re-parse-per-field shape took **44.6s** on the same page |
| 8 | Isolate hard timeout | `Isolate.kill(immediate)` terminates a catastrophic regex ~220ms after the deadline — the basis for running all regex in the worker isolate |
| 9 | Live GBK (2026-12-07) | 3 real GBK sites (only `<meta>` declared) decoded with **0 U+FFFD**; UTF-8 control group not misclassified |

## Compared with alternatives

| | grain_engine | JS engine plugins | Declarative rules (Kazumi-style) |
|---|---|---|---|
| Plugin language | Any (WASM) | JS only | No code (config) |
| Expressiveness ceiling | Turing-complete, in-sandbox algorithms | Same | Low (no signing/computation) |
| Security | VM hard isolation + permission triples | Soft-convention sandbox | Data, not executable (safest) |
| Ecosystem starting point | Greenfield | Mature | Mature |
| Runtime size | wasmtime ~11MB | engine ~1MB | none |

grain_engine is deliberately **both** of the last two columns: ordinary sites get
a declarative rule (same substrate, static limits, no code review), and only the
sites that need signing / PoW / crypto escalate to a WASM plugin. The trade-off
of the WASM half, stated plainly: it means starting a plugin ecosystem from zero
in exchange for expressiveness × security × a multi-language author pool.

## Repository layout

```
lib/            Dart engine package (host side)
                · rules/rule_source.dart   declarative rule interpreter
                · doc_worker*.dart         HTML extraction in a kill-able isolate
                · http/                    session, redirects, charset detection
                · stdlib/                  maccms.* · hls.variants
android/        Flutter plugin module — ships prebuilt Android runtime libs (jniLibs)
native/runtime/ Rust WASM runtime (crate grain_wasm_dart) + Android build script
native/windows-x64/ Prebuilt Windows runtime DLL
pdk/rust/       Rust PDK + proc macros + sample plugins + tooling
docs/           abi.md (authoritative protocol) · architecture.md (design + ADRs)
                · rule-schema.md (rule syntax) · plugin-development.md (author guide)
                · engine-runtime.md (native build & distribution)
                · design/engine-v1-redesign.md (v1 L0 hardening plan)
example/        harness (tests) + spikes (network probes, not run in CI)
```

## Roadmap

- [x] v1 L0 hardening: epoch-based timeouts, guest calls off the Dart main
      isolate, per-instance locks, capability registry — see
      [docs/design/engine-v1-redesign.md](docs/design/engine-v1-redesign.md)
- [x] Rules: wildcard `permissions.net`, `episodes` first-line filter,
      `RuleSource.reload()` (manual reload from the path passed to `load`)
- [ ] Rules: automatic hot reload (filesystem watcher)
- [ ] Rule distribution: `kind: "rule"` entries in the plugin manifest
- [x] Expose `doc.*` to WASM plugins through the capability registry
- [ ] Expose the rule stdlib (`maccms.*`, `hls.variants`) to WASM plugins
- [ ] PDKs: AssemblyScript (TS syntax) · Go/TinyGo
- [ ] Host capabilities: WebView escape hatch (CAPTCHA/browser-fingerprint
      scenarios), WebSocket
- [x] `grain_now()` clock import (saves an HTTP Date round-trip)
- [ ] Hot plugin updates and source-signature verification
- [ ] pub.dev release

## Protocol & license

- ABI version: v1 core protocol frozen (see [docs/abi.md](docs/abi.md))
- This repository: MIT (© 2026 HW)
- Runtime dependencies: 内嵌的 WASM 运行时 (MIT) →
  [wasmtime](https://wasmtime.dev/) (Apache-2.0) — both mature open-source projects
