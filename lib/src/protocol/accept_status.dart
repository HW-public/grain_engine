/// `acceptStatus` 声明解析：哪些 HTTP 状态码算「这次请求成功了」。
///
/// 默认（未声明）是 2xx/3xx。有的站点用别的码表达正常响应——反爬挑战页
/// 常用 850，也有站点在 5xx 里回正常数据。约定写在**扩展自己**（规则或
/// 插件 metadata）里，引擎只执行约定，不认识任何具体数字。
///
/// 支持的写法：`true`（任意状态码）、一个 int、`"Nxx"` 类、以及它们的数组。
library;

/// 解析结果。null 表示未声明（调用方用默认 2xx/3xx）。
class AcceptedStatuses {
  const AcceptedStatuses._(this._values);

  /// 任意状态码（`acceptStatus: true`）。
  static const any = AcceptedStatuses._(null);

  /// 具体状态码集合。
  factory AcceptedStatuses.of(Iterable<int> values) =>
      AcceptedStatuses._(List.unmodifiable(values));

  final List<int>? _values;

  bool accepts(int status) {
    final v = _values;
    return v == null || v.contains(status);
  }
}

/// 声明形状不合法。
class AcceptStatusFormatException implements Exception {
  AcceptStatusFormatException(this.message);

  final String message;

  @override
  String toString() => 'AcceptStatusFormatException: $message';
}

/// 解析声明；`spec` 为 null 返回 null（默认语义）。
AcceptedStatuses? parseAcceptStatus(Object? spec, {required String field}) {
  if (spec == null) return null;
  if (spec is bool) {
    if (!spec) {
      throw AcceptStatusFormatException('"$field" must not be false');
    }
    return AcceptedStatuses.any;
  }
  if (spec is int) {
    _checkRange(spec, field);
    return AcceptedStatuses.of([spec]);
  }
  if (spec is! List || spec.isEmpty) {
    throw AcceptStatusFormatException(
      '"$field" must be true, an int, or a non-empty array',
    );
  }
  final values = <int>[];
  for (final entry in spec) {
    if (entry is int) {
      _checkRange(entry, field);
      values.add(entry);
    } else if (entry is String) {
      final match = RegExp(r'^([1-9])xx$').firstMatch(entry);
      if (match == null) {
        throw AcceptStatusFormatException(
          '"$field" entry must be an int or "Nxx", got "$entry"',
        );
      }
      final hundred = int.parse(match.group(1)!);
      for (var i = 0; i < 100; i++) {
        values.add(hundred * 100 + i);
      }
    } else {
      throw AcceptStatusFormatException(
        '"$field" entries must be ints or "Nxx"',
      );
    }
  }
  return AcceptedStatuses.of(values);
}

void _checkRange(int status, String field) {
  if (status < 100 || status > 999) {
    throw AcceptStatusFormatException('"$field" entry out of range: $status');
  }
}
