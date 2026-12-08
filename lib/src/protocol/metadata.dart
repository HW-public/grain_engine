/// 插件 metadata 的 v1 schema 校验（ABI v1 核心协议，见 docs/abi.md）。
///
/// 解析逻辑与 `host_runtime.dart` 的「custom section 优先，其次
/// metadata_json」取值方式无关——本模块只接收已取得的 JSON 文本。
/// 装载期由宿主调用 [GrainPluginMetadata.parse]，校验失败抛
/// [MetadataFormatException]（协议违例，错误信封 `code:"abi"`）。
library;

import 'dart:convert';

import 'abi_version.dart';

/// 已校验的插件 metadata。
class GrainPluginMetadata {
  GrainPluginMetadata._({
    required this.raw,
    required this.name,
    required this.version,
    required this.abiVersion,
    required this.capabilities,
    required this.permissions,
    required this.maxMemoryBytes,
    required this.perCallFuel,
  });

  /// 原始 JSON 对象（未知字段保留，不做丢弃）。
  final Map<String, dynamic> raw;

  /// 插件名（缺省空串）。
  final String name;

  /// 插件版本（缺省空串）。
  final String version;

  /// ABI 版本；缺失时为 0（v0.2 兼容，解析期已 warn）。
  final int abiVersion;

  /// 声明使用的能力名（如 `["http","log","crypto"]`）；缺失时空表。
  final List<String> capabilities;

  /// 权限声明；缺省空表。形状见 docs/abi.md「权限」节。
  final Map<String, dynamic> permissions;

  /// 内存配额上限（字节）；缺省 16 MiB。
  final int maxMemoryBytes;

  /// 插件自己声明的**单次调用**燃料预算；未声明时为 null。
  ///
  /// 这只是申请值：宿主把它与自己配置的上限取较小者（见
  /// `instantiate(perCallFuel: ...)`），插件无法越过宿主的封顶。
  final int? perCallFuel;

  /// v1 默认内存配额：16 MiB。
  static const int defaultMaxMemoryBytes = 16 * 1024 * 1024;

  /// 校验并解析 metadata JSON 文本。
  ///
  /// - 非法 JSON / 非对象 → [MetadataFormatException]；
  /// - `abiVersion` 类型非 int → [MetadataFormatException]；
  /// - `capabilities` 非字符串数组 / `permissions` 非对象 /
  ///   `maxMemoryBytes` 非正整数 → [MetadataFormatException]；
  /// - `perCallFuel` 非正整数（缺省合法）→ [MetadataFormatException]；
  /// - 缺失 `abiVersion` → 按 0 处理并经 [onWarning] 告警；
  /// - 插件 abiVersion 高于宿主 → [AbiVersionException]。
  static GrainPluginMetadata parse(
    String text, {
    int hostAbiVersion = kGrainAbiVersionCurrent,
    void Function(String message)? onWarning,
  }) {
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      throw MetadataFormatException('metadata is not valid JSON: ${e.message}');
    }
    if (decoded is! Map<String, dynamic>) {
      throw MetadataFormatException(
        'metadata must be a JSON object, got ${decoded.runtimeType}',
      );
    }

    final abiVersion = normalizeAbiVersion(
      decoded['abiVersion'],
      onWarning: onWarning,
    );
    ensureAbiCompatible(abiVersion, hostAbiVersion: hostAbiVersion);

    final capabilities = _stringList(decoded['capabilities'], 'capabilities');
    final permissions = _stringKeyedMap(decoded['permissions'], 'permissions');
    final maxMemoryBytes = _positiveInt(
      decoded['maxMemoryBytes'],
      'maxMemoryBytes',
      fallback: defaultMaxMemoryBytes,
    );
    final perCallFuel = _optionalPositiveInt(
      decoded['perCallFuel'],
      'perCallFuel',
    );

    return GrainPluginMetadata._(
      raw: decoded,
      name: _string(decoded['name'], 'name'),
      version: _string(decoded['version'], 'version'),
      abiVersion: abiVersion,
      capabilities: capabilities,
      permissions: permissions,
      maxMemoryBytes: maxMemoryBytes,
      perCallFuel: perCallFuel,
    );
  }

  /// 能力交集：插件声明 ∩ 宿主支持（保序，去重）。
  ///
  /// 未声明 `capabilities`（空表）的 v0.2 插件按「全集」处理，
  /// 由宿主以 compat 策略决定是否放行。
  List<String> capabilitiesWithin(Iterable<String> hostSupported) {
    if (capabilities.isEmpty) {
      return List.unmodifiable(hostSupported);
    }
    final supported = hostSupported.toSet();
    final seen = <String>{};
    return List.unmodifiable(
      capabilities.where((c) => supported.contains(c) && seen.add(c)),
    );
  }

  static String _string(Object? value, String field) {
    if (value == null) return '';
    if (value is! String) {
      throw MetadataFormatException('metadata "$field" must be a string');
    }
    return value;
  }

  static List<String> _stringList(Object? value, String field) {
    if (value == null) return const [];
    if (value is! List) {
      throw MetadataFormatException('metadata "$field" must be an array');
    }
    final out = <String>[];
    for (final item in value) {
      if (item is! String || item.isEmpty) {
        throw MetadataFormatException(
          'metadata "$field" must contain non-empty strings',
        );
      }
      out.add(item);
    }
    return List.unmodifiable(out);
  }

  static Map<String, dynamic> _stringKeyedMap(Object? value, String field) {
    if (value == null) return const {};
    if (value is! Map<String, dynamic>) {
      throw MetadataFormatException('metadata "$field" must be an object');
    }
    return Map.unmodifiable(value);
  }

  static int _positiveInt(
    Object? value,
    String field, {
    required int fallback,
  }) {
    if (value == null) return fallback;
    if (value is! int || value <= 0) {
      throw MetadataFormatException('metadata "$field" must be a positive int');
    }
    return value;
  }

  static int? _optionalPositiveInt(Object? value, String field) {
    if (value == null) return null;
    if (value is! int || value <= 0) {
      throw MetadataFormatException('metadata "$field" must be a positive int');
    }
    return value;
  }
}

/// metadata 形状违例（协议错误，宿主应映射为 `AbiError`）。
class MetadataFormatException implements Exception {
  MetadataFormatException(this.message);

  final String message;

  @override
  String toString() => 'MetadataFormatException: $message';
}
