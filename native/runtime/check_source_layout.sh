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

# 6. Windows trap 修复的 vendor patch 必须仍在 Cargo.toml 里，否则编出来的
#    dll 在 Windows 上 trap 会 abort 而不是返回 Err。
grep -q 'wasmtime-runtime = { path = "vendor/wasmtime-runtime" }' Cargo.toml \
  || fail "Cargo.toml 缺少 wasmtime-runtime vendor patch（C-unwind trap 修复）"

echo "OK: runtime source layout consistent (api.rs only, REGISTRY+epoch present, wasmtime default, vendor patch in place)"
