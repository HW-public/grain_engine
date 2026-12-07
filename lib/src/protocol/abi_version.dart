/// ABI 版本常量与 major 校验（ABI v1 核心协议，见 docs/abi.md「ABI v1」节）。
///
/// v1 约定：`abiVersion` 是 metadata 中的 int（v1 = 1），宿主校验 major——
/// 插件声明版本高于宿主当前版本即拒绝装载（错误信封 `code:"abi"`）。
/// 版本号是单个 int，major 即版本本身；为将来「major.minor」字符串形式
/// 预留了 [abiMajor] 解析，但 v1 metadata 只产生 int。
library;

/// 宿主当前实现的 ABI 版本（v1）。
const int kGrainAbiVersionV1 = 1;

/// 宿主当前实现的 ABI 版本（= [kGrainAbiVersionV1]）。
const int kGrainAbiVersionCurrent = kGrainAbiVersionV1;

/// ABI 版本不符（插件声明的版本高于宿主支持版本）。
///
/// 宿主应在装载阶段抛出 `AbiError`，错误信封 code 为 `abi`，
/// message 含双方版本号（AC4）。
class AbiVersionException implements Exception {
  AbiVersionException({required this.pluginVersion, required this.hostVersion});

  /// 插件 metadata 声明的 abiVersion。
  final int pluginVersion;

  /// 宿主当前支持的 abiVersion（[kGrainAbiVersionCurrent]）。
  final int hostVersion;

  @override
  String toString() =>
      'AbiVersionException: plugin requires abiVersion $pluginVersion, '
      'host supports $hostVersion';
}

/// 从 metadata 原始值归一 abiVersion。
///
/// - `null`（缺失）→ 返回 0（按 v0.2 处理）并触发 [onWarning]；
/// - int → 原样返回（bool 在 Dart 中不是 int，会被拒绝）；
/// - 其他类型 → 抛 [FormatException]（协议违例，装载失败）。
int normalizeAbiVersion(
  Object? raw, {
  void Function(String message)? onWarning,
}) {
  if (raw == null) {
    onWarning?.call('metadata missing abiVersion; treating plugin as ABI v0');
    return 0;
  }
  if (raw is int) {
    return raw;
  }
  throw FormatException(
    'metadata abiVersion must be an int, got ${raw.runtimeType}',
  );
}

/// 提取版本号的 major 成分。v1 的 abiVersion 是 int，major 即其本身；
/// 若未来引入 "1.2" 字符串形式，这里返回点号前的整数。
int abiMajor(int abiVersion) => abiVersion;

/// 校验插件声明的 abiVersion 与宿主兼容（仅校验 major）。
///
/// 插件版本 ≤ 宿主版本 → 通过（旧插件由兼容矩阵/compatV02 策略另行处置）；
/// 插件版本 > 宿主版本 → 抛 [AbiVersionException]。
void ensureAbiCompatible(
  int pluginAbiVersion, {
  int hostAbiVersion = kGrainAbiVersionCurrent,
}) {
  if (abiMajor(pluginAbiVersion) > abiMajor(hostAbiVersion)) {
    throw AbiVersionException(
      pluginVersion: pluginAbiVersion,
      hostVersion: hostAbiVersion,
    );
  }
}
