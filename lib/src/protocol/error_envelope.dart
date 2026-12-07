/// 错误信封 v1 编解码（ABI v1 核心协议，见 docs/abi.md「错误信封 v1」节）。
///
/// v1 判别码为 5 个错误码 + `ok`：
/// `ok | plugin | http | permission | sandbox | abi`。
/// v0.2 的 `fuel` / `timeout` 在解析层归一为 `sandbox`（detail 保留原文）；
/// 旧式 `{"error":"..."}` 仍被容忍，按 `plugin` 处理。
library;

import 'dart:convert';

/// 错误码枚举（v1 定稿）。
enum GrainErrorCode {
  ok('ok'),
  plugin('plugin'),
  http('http'),
  permission('permission'),
  sandbox('sandbox'),
  abi('abi');

  const GrainErrorCode(this.wire);

  /// 信封中的字符串码。
  final String wire;

  /// 解析 wire 码；未知码返回 null（调用方决定如何兜底）。
  static GrainErrorCode? tryParse(String wire) {
    for (final code in values) {
      if (code.wire == wire) return code;
    }
    return null;
  }
}

/// 已解析的错误信封。
class GrainErrorEnvelope {
  const GrainErrorEnvelope({
    required this.code,
    required this.message,
    this.detail,
    this.httpStatus,
  });

  final GrainErrorCode code;
  final String message;
  final String? detail;
  final int? httpStatus;

  /// 是否为成功信封。
  bool get isOk => code == GrainErrorCode.ok;

  /// 是否为错误（非 ok）。
  bool get isError => !isOk;

  /// 编解码为 wire JSON。
  Map<String, dynamic> toJson() => {
    'code': code.wire,
    'message': message,
    if (detail != null) 'detail': detail,
    if (httpStatus != null) 'httpStatus': httpStatus,
  };

  String encode() => jsonEncode(toJson());

  /// 解析信封 JSON 文本。
  ///
  /// 兼容规则（docs/abi.md）：
  /// - v1 五码原样返回；
  /// - v0.2 `fuel` / `timeout` → `sandbox`（原文进 detail 兜底）；
  /// - 旧式 `{"error":"..."}` → `plugin`；
  /// - 其余未知码 → `abi`（协议违例）。
  ///
  /// 非法 JSON 或非对象 → [EnvelopeFormatException]。
  static GrainErrorEnvelope parse(String text) {
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      throw EnvelopeFormatException('envelope is not valid JSON: ${e.message}');
    }
    if (decoded is! Map<String, dynamic>) {
      throw EnvelopeFormatException(
        'envelope must be a JSON object, got ${decoded.runtimeType}',
      );
    }
    return fromMap(decoded);
  }

  /// 从已解码的 Map 构造（不抛异常，未知码按 abi 处理）。
  static GrainErrorEnvelope fromMap(Map<String, dynamic> map) {
    // 旧式 v0 信封：{"error": "..."}
    final legacy = map['error'];
    if (legacy != null && map['code'] == null) {
      return GrainErrorEnvelope(
        code: GrainErrorCode.plugin,
        message: legacy is String ? legacy : jsonEncode(legacy),
      );
    }

    final wire = map['code'];
    final message = map['message'];
    final messageText = message is String
        ? message
        : message == null
        ? ''
        : jsonEncode(message);

    final code = _normalize(wire is String ? wire : '');

    return GrainErrorEnvelope(
      code: code,
      message: messageText,
      detail: _asStringOrNull(map['detail']) ?? _legacyDetail(wire),
      httpStatus: map['httpStatus'] is int ? map['httpStatus'] as int : null,
    );
  }

  /// v0.2 码归一：fuel/timeout → sandbox，detail 记原文码便于排障。
  static GrainErrorCode _normalize(String wire) {
    final parsed = GrainErrorCode.tryParse(wire);
    if (parsed != null) return parsed;
    if (wire == 'fuel' || wire == 'timeout') {
      return GrainErrorCode.sandbox;
    }
    return GrainErrorCode.abi;
  }

  static String? _legacyDetail(Object? wire) {
    if (wire == 'fuel' || wire == 'timeout') {
      return 'original code: $wire';
    }
    return null;
  }

  static String? _asStringOrNull(Object? value) =>
      value is String ? value : null;
}

/// 信封形状违例（非法 JSON / 非对象）。
class EnvelopeFormatException implements Exception {
  EnvelopeFormatException(this.message);

  final String message;

  @override
  String toString() => 'EnvelopeFormatException: $message';
}
