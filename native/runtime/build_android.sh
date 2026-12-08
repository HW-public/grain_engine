#!/bin/bash
# 编译 grain_wasm Android 原生库（16KB 页对齐）。
#
# 用法：
#   ANDROID_NDK_HOME=<ndk 路径> ./build_android.sh [输出目录] [abi...]
# 默认输出到 ./jniLibs，目录结构为 <abi>/libgrain_wasm_dart.so。
# 默认 ABI：arm64-v8a x86_64（wasmtime 后端）。
#
# 重要：本脚本**不再改写任何源码**。
#   src/api.rs 是唯一实现，直接参与编译；不存在 api_wasmtime.rs /
#   api_wasmi.rs 副本（12-03 的旧副本已删除：它们缺 stage-0.9 的
#   per-instance REGISTRY 与 epoch 支持，却在旧脚本里用 `cp` 覆盖 api.rs，
#   会把新实现静默回退）。
#   后端只能由 Cargo feature 选择，且当前只有 wasmtime 可用。
#
# 后端现状（如实记录，不要假设 wasmi 能用）：
#   - src/api.rs 顶部硬编码 `use wasmtime::*;`，没有任何 `cfg(feature =
#     "wasmi")` 分支；Cargo.toml 的 wasmi feature 也没有依赖映射。
#     因此 `--no-default-features --features wasmi` 无法编译本 crate。
#   - armeabi-v7a 需要 wasmi（wasmtime 14 不支持 armv7）。wasmi 已决策不做
#     （2026-12-08），本脚本对 armeabi-v7a **直接报错退出**，绝不产出
#     一个后端错误的二进制。
#
# 产物状态（2026-12-08）：android/src/main/jniLibs/ 内 arm64-v8a 与 x86_64 的
#   `.so` 已用 NDK r28c 重编（含 C-unwind trap 修复、stage-0.9 REGISTRY 与
#   epoch），16KB 对齐已用 NDK llvm-readelf 验证。旧的 armeabi-v7a `.so` 已
#   从仓库删除（它早于上述修复）。重新生成：
#     ANDROID_NDK_HOME=<ndk> ./build_android.sh jniLibs
#     cp -r jniLibs/* ../android/src/main/jniLibs/
#   源码改动后务必重编并同期提交（CI release.yml 有 dll/so 落后检测）。
set -euo pipefail

cd "$(dirname "$0")"

OUT="${1:-jniLibs}"
shift || true
if [ "$#" -gt 0 ]; then
  ABIS=("$@")
else
  ABIS=(arm64-v8a x86_64)
fi

if [ -z "${ANDROID_NDK_HOME:-}" ]; then
  echo "错误：请设置 ANDROID_NDK_HOME（r28+，如 D:/Android/Sdk/ndk/29.0.13113456）" >&2
  exit 1
fi

for abi in "${ABIS[@]}"; do
  case "$abi" in
    arm64-v8a|x86_64) ;;
    armeabi-v7a)
      echo "错误：armeabi-v7a 需要 wasmi 后端，但 src/api.rs 目前只能以 wasmtime 编译" >&2
      echo "      （api.rs 硬编码 use wasmtime::*，没有 wasmi cfg 分支）。" >&2
      echo "      在 wasmi 版实现落地前不会产出该 ABI 的二进制，以免发出错误后端。" >&2
      exit 2
      ;;
    *)
      echo "错误：未知 ABI '$abi'（支持 arm64-v8a x86_64）" >&2
      exit 3
      ;;
  esac
done

# 一致性闸：默认后端必须是 wasmtime，且唯一实现 api.rs 未被旧副本污染。
if ! grep -q '^default = \["wasmtime"' Cargo.toml; then
  echo "错误：Cargo.toml 的默认 feature 不是 wasmtime，拒绝构建" >&2
  exit 4
fi
./check_source_layout.sh

# rustc 1.100 的 `dangerous_implicit_autorefs` deny-by-default lint 已在
# vendor/wasmtime-runtime/src/mmap/unix.rs 打补丁修复（与 mmap/windows.rs
# 同款显式 raw-pointer 读法），不再需要 RUSTFLAGS 放行。

mkdir -p "$OUT"
# 安装产物按 target 自动分目录写进各 ABI 子目录。
TARGET_FLAGS=()
for abi in "${ABIS[@]}"; do
  TARGET_FLAGS+=(-t "$abi")
done
cargo ndk -o "$OUT" "${TARGET_FLAGS[@]}" \
  --manifest-path Cargo.toml build --release --locked

echo "产物已输出到 $OUT"
echo "16KB 对齐校验：readelf -lW $OUT/arm64-v8a/libgrain_wasm_dart.so | grep LOAD  # align 应为 0x4000"
