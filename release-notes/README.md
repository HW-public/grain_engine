# release-notes

每个版本一个 Markdown 文件，文件名 = tag，例如 `v0.1.0.md`。

- 推送 `v*` tag 触发 `.github/workflows/release.yml`：自动打包
  `dist/grain_engine-<version>.tar.gz` 并创建 GitHub Release
- Release 正文取自对应文件；文件不存在时回退自动生成的 release notes
- 正文与构建解耦：发版后修正文案，直接改这里的文件并重新推一条
  同名 tag（或手动更新 Release 正文）即可，无需重新打包

约定：

- 文件名必须与 tag 完全一致（`v` 前缀）
- tag 必须与 `pubspec.yaml` 的 `version` 一致，否则流水线会失败
- 消费方不依赖正文内容；正文只用于人读
