#!/bin/bash
# 一条命令重编仓库内提交的原生产物，并校验其是否与 native/runtime 源码同步。
#
# 用法：
#   ./tool/rebuild_native.sh            # 重编 Windows dll；若设置了 ANDROID_NDK_HOME，
#                                       # 同时重编 arm64-v8a / x86_64 的 .so 并拷进插件
#   ANDROID_NDK_HOME=<ndk> ./tool/rebuild_native.sh
#   ./tool/rebuild_native.sh --check    # 只校验：已提交的 dll 与两个 .so 是否比
#                                       # native/runtime 源码旧（CI release.yml 同款判定）
#
# 校验失败（落后/缺失/工作区有未提交的 Rust 改动）退出码 1；构建失败退出码非 0。
#
# 背景：dll 与 .so 是随仓库提交的预编译产物，消费方不本地重编。改了
# native/runtime 的 Rust 源码却忘记重编，就会把旧运行时发出去（12-03 事故）。
set -euo pipefail

cd "$(dirname "$0")/.."

SRC_PATHS=(native/runtime/src native/runtime/Cargo.toml native/runtime/Cargo.lock)
ARTIFACTS=(
  native/windows-x64/grain_wasm_dart.dll
  android/src/main/jniLibs/arm64-v8a/libgrain_wasm_dart.so
  android/src/main/jniLibs/x86_64/libgrain_wasm_dart.so
  android/src/main/jniLibs/armeabi-v7a/libgrain_wasm_dart.so
)
ABIS=(arm64-v8a x86_64 armeabi-v7a)

# ---------------------------------------------------------------- 校验模式 --
do_check() {
  local stale=0 a commit

  # 工作区若还有未提交的 Rust 改动，产物不可能包含它们 → 视为落后。
  local dirty
  dirty=$(git status --porcelain -- "${SRC_PATHS[@]}")
  if [ -n "$dirty" ]; then
    echo "落后：native/runtime 有未提交改动，产物不可能包含它们：" >&2
    echo "$dirty" >&2
    stale=1
  fi

  for a in "${ARTIFACTS[@]}"; do
    if [ ! -f "$a" ]; then
      echo "缺失：$a（应先重编并提交）" >&2
      stale=1
      continue
    fi
    commit=$(git log -1 --format=%H -- "$a")
    if [ -z "$commit" ]; then
      echo "未跟踪：$a（未被 git 提交，不能随发布分发）" >&2
      stale=1
      continue
    fi
    if ! git diff --quiet "$commit" HEAD -- "${SRC_PATHS[@]}"; then
      echo "落后：$a 最后更新于 $commit，其后 native/runtime 源码有改动：" >&2
      git diff --stat "$commit" HEAD -- "${SRC_PATHS[@]}" >&2
      stale=1
      continue
    fi
    echo "新鲜：$a（$commit）"
  done

  if [ "$stale" -ne 0 ]; then
    echo "" >&2
    echo "产物已过期，请运行 ./tool/rebuild_native.sh 重编并提交。" >&2
    exit 1
  fi
  echo "全部原生产物与 native/runtime 源码同步。"
}

if [ "${1:-}" = "--check" ]; then
  do_check
  exit 0
fi
if [ "$#" -gt 0 ]; then
  echo "错误：未知参数 '$1'（支持 --check，或留空执行重编）" >&2
  exit 2
fi

# ---------------------------------------------------------------- 构建模式 --
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# 先拷到临时名再 mv，避免中途失败留下半个产物。
install_file() {
  local src=$1 dst=$2
  cp "$src" "$dst.tmp.$$"
  mv -f "$dst.tmp.$$" "$dst"
  echo "已更新 $dst"
}

# 1) Windows dll
echo "==> 重编 Windows dll"
(
  cd native/runtime
  cargo build --release --locked
)
install_file native/runtime/target/release/grain_wasm_dart.dll \
  native/windows-x64/grain_wasm_dart.dll

# 2) Android .so（需要 NDK）
if [ -z "${ANDROID_NDK_HOME:-}" ]; then
  echo ""
  echo "注意：未设置 ANDROID_NDK_HOME，已跳过 Android .so 重编（仅更新了 dll）。"
  echo "      要更新 Android 库：ANDROID_NDK_HOME=<NDK r28+ 路径> ./tool/rebuild_native.sh"
  exit 0
fi

echo "==> 重编 Android .so（${ABIS[*]}）"
bash native/runtime/build_android.sh "$TMP_DIR/jniLibs" "${ABIS[@]}" >/dev/null
for abi in "${ABIS[@]}"; do
  mkdir -p "android/src/main/jniLibs/$abi"
  install_file "$TMP_DIR/jniLibs/$abi/libgrain_wasm_dart.so" \
    "android/src/main/jniLibs/$abi/libgrain_wasm_dart.so"
done

# 3) 16KB 页对齐校验（NDK 自带 llvm-readelf；LOAD 段 align 必须为 0x4000）
READELF=$(echo "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin/llvm-readelf)
if [ ! -x "$READELF" ]; then
  echo "错误：未在 $ANDROID_NDK_HOME/toolchains/llvm/prebuilt/*/bin 找到 llvm-readelf" >&2
  exit 1
fi
echo "==> 16KB 对齐校验（llvm-readelf -lW）"
fail=0
for abi in "${ABIS[@]}"; do
  so="android/src/main/jniLibs/$abi/libgrain_wasm_dart.so"
  aligns=$("$READELF" -lW "$so" | awk '/^  LOAD/{print $NF}')
  echo "$abi: LOAD align = $(echo "$aligns" | tr '\n' ' ')"
  for al in $aligns; do
    if [ "$al" != "0x4000" ]; then
      echo "错误：$so 的 LOAD 段未按 16KB 对齐（期望 0x4000，实际 $al）" >&2
      fail=1
    fi
  done
done
if [ "$fail" -ne 0 ]; then
  exit 1
fi

echo ""
echo "完成。请检查 git status 并提交产物（提交后 ./tool/rebuild_native.sh --check 应通过）。"
