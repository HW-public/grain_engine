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

class HostNotAllowedException implements Exception {
  final String host;

  const HostNotAllowedException(this.host);

  @override
  String toString() => 'HostNotAllowedException: $host';
}

class GrainHttpClient {
  final Set<String>? _allowedHosts;
  final int _maxRedirects;
  final Dio _dio;
  bool _closed = false;

  GrainHttpClient({Set<String>? allowedHosts, int maxRedirects = 5})
    : _allowedHosts = allowedHosts,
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
    final allowedHosts = _allowedHosts;
    if (allowedHosts != null && !allowedHosts.contains(uri.host)) {
      throw HostNotAllowedException(uri.host);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _dio.close();
  }
}
