# M0 Spikes

对应 [docs/architecture.md](../../docs/architecture.md) §7。三个 spike 的结论
已回填到该文档；这里保留可复跑的最小实现。

```bash
cd example/spikes
dart pub get
dart run bin/s1_extract_cost.dart       # 解析 + 批量提取耗时
dart run bin/s2_isolate_regex.dart      # isolate.kill() 能否硬超时灾难性正则
dart run bin/s3_selector_fidelity.dart  # 真实站点 CSS 选择器兼容度
dart run bin/s4_gbk_live.dart           # 真实站点验证 ResponseDecoder 字符集探测链
```

- `common.dart`：抓页（含 charset 探测近似实现）、合成大页面。
- 结果：S1 旧形态慢 3 个数量级；S2 kill 有效（≈220ms）；S3 `:has`/`:nth-of-type`
  不可用、`:nth-child` 有 bug —— DSL 需禁用这些选择器。
