#!/bin/bash
# 运行时源码布局闸：防止「旧后端副本覆盖新实现」再次发生。
#
# 背景：12-03 的构建脚本用 `cp src/api_wasmtime.rs src/api.rs` 切换后端，
# 而 api_wasmtime.rs 是缺少 REGISTRY/epoch 的旧快照——一次构建就能把
# stage-0.9 的实现静默回退，且没有任何测试能发现（编译照样通过）。
#
# 本脚本只做确定性 grep/文件检查，不编译，本地和 CI 都能跑：
#   ./check_source_layout.sh
set -euo pipefail

cd "$(dirname "$0")"
fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. 唯一实现必须是 src/api.rs，且包含 stage-0.9 的 per-instance 注册表。
grep -q 'static REGISTRY' src/api.rs \
  || fail "src/api.rs 缺少 static REGISTRY（stage-0.9 注册表被回退）"

# 2. epoch 中断接线必须在。
grep -q 'epoch_ticker' src/api.rs \
  || fail "src/api.rs 缺少 epoch_ticker（epoch 中断接线被回退）"

# 3. 不允许再出现按后端拆分的源码副本。
if compgen -G 'src/api_*.rs' > /dev/null; then
  fail "发现旧后端副本：$(echo src/api_*.rs) —— 它们是 12-03 快照，必须删除"
fi

# 4. 不允许再出现按后端拆分的 manifest（切后端只能走 feature）。
if compgen -G 'Cargo.*.toml' > /dev/null; then
  fail "发现后端 manifest 副本：$(echo Cargo.*.toml) —— 只保留 Cargo.toml"
fi

# 5. Cargo.toml 默认后端保持 wasmtime。
grep -q '^default = \["wasmtime"' Cargo.toml \
  || fail "Cargo.toml 默认 feature 不是 wasmtime"

# 6. wasmtime（Cranelift，armv7 经本地 arm32 fork）是唯一运行时，不允许退回 wasmtime 14
#    或引入第二个解释器后端；vendor 目录与 patch 不再需要。
if [ -d vendor ]; then
  fail "发现 vendor/ 目录：wasmtime 51 走 crates.io，旧的 vendor patch 应保持删除"
fi
if grep -q '^\[patch.crates-io\]' Cargo.toml; then
  fail "Cargo.toml 仍有 [patch.crates-io]：wasmtime 51 不需要 vendor patch"
fi

echo "OK: runtime source layout consistent (api.rs only, REGISTRY+epoch present, wasmtime default, no vendor patch)"
