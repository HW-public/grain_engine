import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart' hide ResponseDecoder;
import 'package:dio_cookie_manager/dio_cookie_manager.dart';

import '../capability/policy.dart';
import 'response_decoder.dart';

class GrainHttpResponse {
  final int statusCode;
  final Map<String, String> headers;
  final String body;
  final String charset;

  const GrainHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
    required this.charset,
  });
}

/// 网络权限条目：裸 host（任意 scheme/端口）或 scheme+host+port 三元组。
///
/// - 裸 host 条目（[AllowedOrigin.host]）：只比对 host，scheme/port 任意。
/// - 三元组条目（[AllowedOrigin.tryParse]）：scheme/host 大小写不敏感；
///   省略端口时归一为 scheme 默认端口（http 80 / https 443）。
///
/// host 可写成通配符 `*.example.com`（裸的或三元组都行）。语义：
/// - 至少匹配一级子域，多级子域也算：`a.example.com`、`a.b.example.com` 命中；
/// - **不**匹配裸域 `example.com`（apex 排除），也不匹配无边界前缀
///   （`evilexample.com`）或后缀伪造（`example.com.evil.net`）；
/// - 通配符必须是最左侧的独立标签（`a.*.com` 非法），且不允许空标签
///   （`*.`、`*..com` 非法）；非法条目在解析期被拒绝，不会退化为宽松匹配。
class AllowedOrigin {
  /// null 表示裸 host 条目（任意 scheme）。
  final String? scheme;

  /// 小写 host；通配符条目形如 `*.example.com`。
  final String host;

  /// null 表示任意端口（仅裸 host 条目）。
  final int? port;

  const AllowedOrigin._({this.scheme, required this.host, this.port});

  /// 裸 host 条目：匹配该 host 的任意 scheme/端口。
  ///
  /// host 可为通配符（`*.example.com`）。非法条目（见类注释）抛
  /// [ArgumentError]，避免拼错的权限条目静默放行。
  factory AllowedOrigin.host(String host) {
    final normalized = _normalizeHost(host);
    if (normalized == null) {
      throw ArgumentError.value(host, 'host', 'invalid allowlist host entry');
    }
    return AllowedOrigin._(host: normalized);
  }

  /// 解析 `scheme://host[:port]` 三元组；无效（缺 scheme 或 host）返回 null。
  static AllowedOrigin? tryParse(String entry) {
    final uri = Uri.tryParse(entry);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    final host = _normalizeHost(uri.host);
    if (host == null) return null;
    return AllowedOrigin._(
      scheme: uri.scheme.toLowerCase(),
      host: host,
      // Uri 对 http/https 省略端口时返回默认端口（80/443）。
      port: uri.port,
    );
  }

  /// 校验并归一化 host 条目；非法返回 null。
  ///
  /// 通配符只允许出现在最左侧且自带标签边界（`*.`）；其余位置出现 `*`
  /// 一律拒绝。空标签（`..`、首尾 `.`）同样拒绝，避免 `*.` 这类条目
  /// 退化成匹配任意 host。
  static String? _normalizeHost(String raw) {
    final host = raw.trim().toLowerCase();
    if (host.isEmpty) return null;
    final wildcard = host.startsWith('*.');
    if (host.contains('*') && !wildcard) return null;
    final suffix = wildcard ? host.substring(2) : host;
    if (suffix.isEmpty || suffix.contains('*')) return null;
    if (suffix.startsWith('.') ||
        suffix.endsWith('.') ||
        suffix.contains('..')) {
      return null;
    }
    return host;
  }

  /// 是否通配符条目。
  bool get isWildcard => host.startsWith('*.');

  /// host 是否命中。通配符按标签边界比对：必须以 `.{suffix}` 结尾，
  /// 因此 apex 与 `evilexample.com` / `example.com.evil.net` 都不命中。
  bool _hostMatches(String candidate) {
    if (!isWildcard) return candidate == host;
    final suffix = host.substring(1); // '.example.com'
    return candidate.length > suffix.length && candidate.endsWith(suffix);
  }

  bool matches(Uri uri) {
    if (!_hostMatches(uri.host.toLowerCase())) return false;
    final s = scheme;
    if (s != null && uri.scheme.toLowerCase() != s) return false;
    final p = port;
    if (p != null && uri.port != p) return false;
    return true;
  }

  @override
  bool operator ==(Object other) =>
      other is AllowedOrigin &&
      other.scheme == scheme &&
      other.host == host &&
      other.port == port;

  @override
  int get hashCode => Object.hash(scheme, host, port);

  @override
  String toString() =>
      scheme == null ? host : '$scheme://$host${port == null ? '' : ':$port'}';
}

class HostNotAllowedException implements Exception {
  final String host;

  /// 哪个分量不匹配（scheme/port/host），便于定位是哪条权限没覆盖。
  final String? reason;

  const HostNotAllowedException(this.host, [this.reason]);

  @override
  String toString() =>
      'HostNotAllowedException: $host${reason == null ? '' : ' ($reason)'}';
}

class GrainHttpClient {
  /// null 表示不限制；否则初始 URL 与每个重定向跳都必须命中至少一条。
  final List<AllowedOrigin>? _allowed;

  /// v1 权限策略（metadata.permissions 求交结果）。非 null 时与
  /// [_allowed] **取交集**：两者都放行才发请求（capabilities 决定能否链接，
  /// permissions 决定能否调用，见 docs/abi.md）。null = 不启用策略。
  final GrainHostPolicy? _policy;

  final int _maxRedirects;
  final Dio _dio;
  bool _closed = false;

  GrainHttpClient({
    Set<String>? allowedHosts,
    Iterable<AllowedOrigin>? allowedOrigins,
    GrainHostPolicy? policy,
    int maxRedirects = 5,
    Duration? connectTimeout,
    Duration? receiveTimeout,
  }) : _allowed = (allowedHosts == null && allowedOrigins == null)
           ? null
           : [...?allowedHosts?.map(AllowedOrigin.host), ...?allowedOrigins],
       _policy = policy,
       _maxRedirects = maxRedirects,
       _dio = Dio(
         BaseOptions(
           connectTimeout: connectTimeout ?? const Duration(seconds: 15),
           receiveTimeout: receiveTimeout ?? const Duration(seconds: 30),
           responseType: ResponseType.bytes,
           followRedirects: false,
           // 任何源站状态码都是「一次成功的 HTTP 往返」：状态、头、正文原样
           // 交给调用方。非 2xx 的正文同样是数据（风控/挑战/限流页），丢弃它
           // 会让插件永远无法识别需要处理的页面。传输层失败（连不上、超时）
           // 仍抛 DioException。
           validateStatus: (status) => status != null,
         ),
       ) {
    _dio.interceptors.add(CookieManager(CookieJar()));
  }

  Future<GrainHttpResponse> request({
    required String url,
    required String method,
    Map<String, dynamic>? headers,
    String? body,
  }) async {
    var currentUri = Uri.parse(url);
    var currentMethod = method.toUpperCase();
    var requestBody = (body?.isNotEmpty == true) ? body : null;
    final requestHeaders = <String, dynamic>{...?headers};
    var redirects = 0;

    while (true) {
      _checkAllowedHost(currentUri);

      final response = await _dio.request<List<int>>(
        currentUri.toString(),
        data: requestBody,
        options: Options(
          method: currentMethod,
          headers: Map<String, dynamic>.of(requestHeaders),
        ),
      );

      final statusCode = response.statusCode ?? 0;
      final locations = response.headers['location'];
      final location = locations != null && locations.isNotEmpty
          ? locations.first
          : null;

      if (statusCode >= 300 &&
          statusCode < 400 &&
          location != null &&
          location.isNotEmpty) {
        if (redirects >= _maxRedirects) {
          throw DioException(
            requestOptions: response.requestOptions,
            response: response,
            type: DioExceptionType.badResponse,
            message: 'Maximum redirect count ($_maxRedirects) exceeded',
          );
        }

        final nextUri = currentUri.resolve(location);
        if (nextUri.host != currentUri.host) {
          requestHeaders.removeWhere((key, value) {
            final lowerKey = key.toLowerCase();
            return lowerKey == 'authorization' || lowerKey == 'cookie';
          });
        }

        if (currentMethod != 'GET' &&
            currentMethod != 'HEAD' &&
            (statusCode == 301 || statusCode == 302 || statusCode == 303)) {
          currentMethod = 'GET';
          requestBody = null;
        }

        currentUri = nextUri;
        redirects++;
        continue;
      }

      // header 值必须是纯字符串（guest 端 as_str 直取），dio 给的是数组。
      final headerMap = <String, String>{
        for (final entry in response.headers.map.entries)
          entry.key.toLowerCase(): entry.value.join(', '),
      };
      // dio 把 header 名规范为小写，而 ABI 约定插件按 "Date" 查找（wasm 内
      // 无时钟，靠它推导时间）——补一份规范大小写键。
      final date = headerMap['date'];
      if (date != null && !headerMap.containsKey('Date')) {
        headerMap['Date'] = date;
      }

      final decoded = ResponseDecoder.decode(
        response.data ?? const <int>[],
        contentType: headerMap['content-type'],
      );
      return GrainHttpResponse(
        statusCode: statusCode,
        headers: headerMap,
        body: decoded.text,
        charset: decoded.charset,
      );
    }
  }

  void _checkAllowedHost(Uri uri) {
    // v1 策略与旧白名单取交集：任一未放行即拒绝。
    final policy = _policy;
    if (policy != null && !policy.allowsUrl(uri)) {
      final reason = policy.netRules.isEmpty
          ? 'no net permission declared'
          : 'not covered by permissions.net';
      throw HostNotAllowedException(uri.host, reason);
    }
    final allowed = _allowed;
    if (allowed == null) return;
    for (final entry in allowed) {
      if (entry.matches(uri)) return;
    }
    throw HostNotAllowedException(uri.host, _mismatchReason(uri, allowed));
  }

  /// 找出最接近的条目，指出是哪个分量不匹配。
  ///
  /// 通配符条目同样参与「最接近」判断：host 命中但 scheme/端口不对时，
  /// 仍要报出具体分量，而不是退化成笼统的 host 未放行。
  static String _mismatchReason(Uri uri, List<AllowedOrigin> allowed) {
    final host = uri.host.toLowerCase();
    for (final entry in allowed) {
      if (!entry._hostMatches(host)) continue;
      final parts = <String>[];
      final scheme = entry.scheme;
      if (scheme != null && scheme != uri.scheme.toLowerCase()) {
        parts.add('scheme ${uri.scheme} != $scheme');
      }
      final port = entry.port;
      if (port != null && port != uri.port) {
        parts.add('port ${uri.port} != $port');
      }
      if (parts.isNotEmpty) return parts.join(', ');
    }
    return 'host not in allowlist';
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _dio.close();
  }
}
