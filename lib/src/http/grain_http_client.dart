import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart' hide ResponseDecoder;
import 'package:dio_cookie_manager/dio_cookie_manager.dart';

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
class AllowedOrigin {
  /// null 表示裸 host 条目（任意 scheme）。
  final String? scheme;

  /// 小写 host。
  final String host;

  /// null 表示任意端口（仅裸 host 条目）。
  final int? port;

  const AllowedOrigin._({this.scheme, required this.host, this.port});

  /// 裸 host 条目：匹配该 host 的任意 scheme/端口。
  factory AllowedOrigin.host(String host) =>
      AllowedOrigin._(host: host.toLowerCase());

  /// 解析 `scheme://host[:port]` 三元组；无效（缺 scheme 或 host）返回 null。
  static AllowedOrigin? tryParse(String entry) {
    final uri = Uri.tryParse(entry);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    return AllowedOrigin._(
      scheme: uri.scheme.toLowerCase(),
      host: uri.host.toLowerCase(),
      // Uri 对 http/https 省略端口时返回默认端口（80/443）。
      port: uri.port,
    );
  }

  bool matches(Uri uri) {
    if (uri.host.toLowerCase() != host) return false;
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
  final int _maxRedirects;
  final Dio _dio;
  bool _closed = false;

  GrainHttpClient({
    Set<String>? allowedHosts,
    Iterable<AllowedOrigin>? allowedOrigins,
    int maxRedirects = 5,
  }) : _allowed = (allowedHosts == null && allowedOrigins == null)
           ? null
           : [...?allowedHosts?.map(AllowedOrigin.host), ...?allowedOrigins],
       _maxRedirects = maxRedirects,
       _dio = Dio(
         BaseOptions(
           connectTimeout: const Duration(seconds: 15),
           receiveTimeout: const Duration(seconds: 30),
           responseType: ResponseType.bytes,
           followRedirects: false,
           validateStatus: (status) =>
               status != null && status >= 200 && status < 400,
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
    final allowed = _allowed;
    if (allowed == null) return;
    for (final entry in allowed) {
      if (entry.matches(uri)) return;
    }
    throw HostNotAllowedException(uri.host, _mismatchReason(uri, allowed));
  }

  /// 找出最接近的条目，指出是哪个分量不匹配。
  static String _mismatchReason(Uri uri, List<AllowedOrigin> allowed) {
    final host = uri.host.toLowerCase();
    for (final entry in allowed) {
      if (entry.host != host) continue;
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
