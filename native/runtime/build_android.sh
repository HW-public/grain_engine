#!/bin/bash
# 编译 grain_wasm Android 原生库（16KB 页对齐）。
#
# 用法：
#   ANDROID_NDK_HOME=<ndk 路径> ./build_android.sh [输出目录]
# 默认输出到 ./jniLibs，目录结构为 <abi>/libgrain_wasm_dart.so。
#
# 说明：
# - arm64-v8a / x86_64 用 wasmtime 后端（默认）
# - armeabi-v7a 必须用 wasmi 后端（wasmtime 不支持 armv7）
# - 16KB 对齐由同目录 .cargo/config.toml 的 rustflags 保证
set -euo pipefail

cd "$(dirname "$0")"
OUT="${1:-jniLibs}"
mkdir -p "$OUT"

if [ -z "${ANDROID_NDK_HOME:-}" ]; then
  echo "请设置 ANDROID_NDK_HOME（r28+，如 D:/Android/Sdk/ndk/29.0.13113456）" >&2
  exit 1
fi

build_with_wasmtime() {
  cp Cargo.wasmtime.toml Cargo.toml
  cp src/api_wasmtime.rs src/api.rs
  cargo ndk -o "$OUT" -t arm64-v8a -t x86_64 --manifest-path Cargo.toml build --release
}

build_with_wasmi() {
  cp Cargo.wasmi.toml Cargo.toml
  cp src/api_wasmi.rs src/api.rs
  cargo ndk -o "$OUT" -t armeabi-v7a --manifest-path Cargo.toml build --release
}

build_with_wasmtime
build_with_wasmi
# 恢复默认 wasmtime 配置（Cargo.toml 与 api.rs 同步恢复）
cp Cargo.wasmtime.toml Cargo.toml
cp src/api_wasmtime.rs src/api.rs

echo "产物已输出到 $OUT"
echo "16KB 对齐校验：readelf -lW $OUT/arm64-v8a/libgrain_wasm_dart.so | grep LOAD  # align 应为 0x4000"
