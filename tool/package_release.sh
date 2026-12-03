#!/bin/bash
# 打包 grain_engine 发布产物（供消费方从 GitHub Release 拉取）。
#
# 用法：
#   ./tool/package_release.sh
# 产物：
#   dist/grain_engine-<version>.tar.gz（含 grain_engine/ 前缀，内容为 HEAD 已提交文件）
#
# 发布流程：
#   1. 提交并打 tag：git tag v<version> && git push origin v<version>
#   2. 运行本脚本
#   3. 在 GitHub 创建 Release v<version>，上传 dist/grain_engine-<version>.tar.gz
#      （消费方脚本会按该命名下载）
#
# 注意：使用 git archive，未提交的改动不会进入产物——先提交再打包。
set -euo pipefail

cd "$(dirname "$0")/.."

VER=$(awk '/^version:/{print $2; exit}' pubspec.yaml)
[ -n "$VER" ] || { echo "pubspec.yaml 中未找到 version" >&2; exit 1; }

OUT="dist"
FILE="$OUT/grain_engine-$VER.tar.gz"
mkdir -p "$OUT"
rm -f "$FILE"

# 只打包消费方运行所需内容（Dart 源码 + 插件模块 + 两个平台的原生库 + 许可）。
# 开发者内容（pdk、example、docs、tool、release-notes、CI 配置）不进入产物。
git archive --format=tar.gz --prefix=grain_engine/ -o "$FILE" HEAD \
  pubspec.yaml \
  lib \
  android \
  native/windows-x64 \
  native/NOTICE.md \
  LICENSE \
  THIRD_PARTY_LICENSE.txt

SHA=$(sha256sum "$FILE" | cut -d' ' -f1)
echo "产物: $FILE"
echo "大小: $(du -h "$FILE" | cut -f1)"
echo "SHA256: $SHA"
echo ""
echo "下一步：创建 GitHub Release（tag: v$VER）并上传该文件。"
