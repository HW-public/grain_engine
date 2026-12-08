import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/src/http/grain_http_client.dart';

const _gbkTitle = <int>[0xD6, 0xD0, 0xCE, 0xC4, 0xB1, 0xEA, 0xCC, 0xE2];

Future<void> _handleRequest(HttpRequest request) async {
  final response = request.response;
  final path = request.uri.path;

  if (path == '/gbk') {
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      'text/html; charset=gbk',
    );
    response.add(_gbkTitle);
  } else if (path == '/meta') {
    response.headers.set(HttpHeaders.contentTypeHeader, 'text/html');
    response.add(utf8.encode('<meta charset="gbk">'));
    response.add(_gbkTitle);
  } else if (path == '/set-cookie') {
    response.headers.set(
      HttpHeaders.setCookieHeader,
      'sid=abc123; Path=/; HttpOnly',
    );
    response.write('ok');
  } else if (path == '/check-cookie') {
    response.write(request.headers.value(HttpHeaders.cookieHeader) ?? '');
  } else if (path == '/redirect') {
    response.statusCode = HttpStatus.found;
    response.headers.set(HttpHeaders.locationHeader, '/final');
  } else if (path == '/redirect-evil') {
    response.statusCode = HttpStatus.found;
    response.headers.set(
      HttpHeaders.locationHeader,
      'http://evil.invalid/steal',
    );
  } else if (path == '/redirect-other-port') {
    // 重定向到同 host 的其他端口（无需真实服务，权限校验在连接前）。
    response.statusCode = HttpStatus.found;
    response.headers.set(
      HttpHeaders.locationHeader,
      'http://127.0.0.1:1/final',
    );
  } else if (path == '/final') {
    response.write('final-ok');
  } else if (path == '/404') {
    response.statusCode = HttpStatus.notFound;
    response.write('not-found');
  } else {
    response.statusCode = HttpStatus.notFound;
  }

  await response.close();
}

void main() {
  late HttpServer server;
  late String baseUrl;
  final clients = <GrainHttpClient>[];

  GrainHttpClient createClient({
    Set<String>? allowedHosts,
    Iterable<AllowedOrigin>? allowedOrigins,
  }) {
    final client = GrainHttpClient(
      allowedHosts: allowedHosts,
      allowedOrigins: allowedOrigins,
    );
    clients.add(client);
    return client;
  }

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen(_handleRequest);
  });

  tearDown(() async {
    for (final client in clients) {
      client.close();
    }
    clients.clear();
    await server.close(force: true);
  });

  test('decodes GBK bytes declared by Content-Type', () async {
    final client = createClient(allowedHosts: {'127.0.0.1'});

    final response = await client.request(url: '$baseUrl/gbk', method: 'GET');

    expect(response.statusCode, HttpStatus.ok);
    expect(response.body, contains('中文标题'));
  });

  test('decodes GBK bytes declared by a meta charset', () async {
    final client = createClient(allowedHosts: {'127.0.0.1'});

    final response = await client.request(url: '$baseUrl/meta', method: 'GET');

    expect(response.body, contains('中文标题'));
  });

  test('retains cookies across requests in one client session', () async {
    final client = createClient(allowedHosts: {'127.0.0.1'});

    await client.request(url: '$baseUrl/set-cookie', method: 'GET');
    final response = await client.request(
      url: '$baseUrl/check-cookie',
      method: 'GET',
    );

    expect(response.body, contains('sid=abc123'));
  });

  test('follows a same-host redirect', () async {
    final client = createClient(allowedHosts: {'127.0.0.1'});

    final response = await client.request(
      url: '$baseUrl/redirect',
      method: 'GET',
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.body, 'final-ok');
  });

  test('enforces allowedHosts for the initial request', () async {
    final allowedClient = createClient(allowedHosts: {'127.0.0.1'});
    final response = await allowedClient.request(
      url: '$baseUrl/final',
      method: 'GET',
    );
    expect(response.statusCode, HttpStatus.ok);

    final deniedClient = createClient(allowedHosts: {'example.com'});
    await expectLater(
      deniedClient.request(url: '$baseUrl/final', method: 'GET'),
      throwsA(
        isA<HostNotAllowedException>().having(
          (error) => error.host,
          'host',
          '127.0.0.1',
        ),
      ),
    );
  });

  test('rejects a redirect to a disallowed host before connecting', () async {
    final client = createClient(allowedHosts: {'127.0.0.1'});

    await expectLater(
      client.request(url: '$baseUrl/redirect-evil', method: 'GET'),
      throwsA(
        isA<HostNotAllowedException>().having(
          (error) => error.host,
          'host',
          'evil.invalid',
        ),
      ),
    );
  });

  test('returns a non-2xx response with its status and body intact', () async {
    final client = createClient(allowedHosts: {'127.0.0.1'});

    // Any completed HTTP exchange is data: status, headers and body all reach
    // the caller. Dropping the body would make challenge/limit pages (which
    // often use non-standard status codes) impossible to handle.
    final response = await client.request(url: '$baseUrl/404', method: 'GET');

    expect(response.statusCode, HttpStatus.notFound);
    expect(response.body, 'not-found');
  });

  group('AllowedOrigin matching', () {
    test('bare host matches any scheme and port', () {
      final origin = AllowedOrigin.host('Example.COM');

      expect(origin.matches(Uri.parse('http://example.com/a')), isTrue);
      expect(origin.matches(Uri.parse('https://example.com:8443/a')), isTrue);
      expect(origin.matches(Uri.parse('http://other.com/a')), isFalse);
    });

    test('triple matches exact scheme+host+port case-insensitively', () {
      final origin = AllowedOrigin.tryParse('HTTPS://Example.com:443')!;

      expect(origin.matches(Uri.parse('https://example.com/')), isTrue);
      expect(origin.matches(Uri.parse('https://example.com:443/')), isTrue);
      expect(origin.matches(Uri.parse('http://example.com/')), isFalse);
      expect(origin.matches(Uri.parse('https://example.com:8443/')), isFalse);
      expect(origin.matches(Uri.parse('https://other.com/')), isFalse);
    });

    test('triple with omitted port defaults to the scheme port', () {
      final https = AllowedOrigin.tryParse('https://example.com')!;
      final http = AllowedOrigin.tryParse('http://example.com')!;

      expect(https.matches(Uri.parse('https://example.com:443/')), isTrue);
      expect(https.matches(Uri.parse('https://example.com:8443/')), isFalse);
      expect(http.matches(Uri.parse('http://example.com/')), isTrue);
      expect(http.matches(Uri.parse('http://example.com:8080/')), isFalse);
    });

    test('tryParse rejects entries without scheme or host', () {
      expect(AllowedOrigin.tryParse('example.com'), isNull);
      expect(AllowedOrigin.tryParse('https://'), isNull);
      expect(AllowedOrigin.tryParse('not a url at all'), isNull);
    });
  });

  group('wildcard entries', () {
    test('bare wildcard matches any subdomain at any depth', () {
      final origin = AllowedOrigin.host('*.Example.COM');

      expect(origin.matches(Uri.parse('http://a.example.com/a')), isTrue);
      expect(origin.matches(Uri.parse('https://a.b.example.com/a')), isTrue);
      expect(origin.matches(Uri.parse('https://a.example.com:8443/a')), isTrue);
    });

    test('bare wildcard excludes the apex domain', () {
      final origin = AllowedOrigin.host('*.example.com');

      expect(origin.matches(Uri.parse('https://example.com/')), isFalse);
      expect(origin.matches(Uri.parse('https://www.example.com/')), isTrue);
    });

    test('bare wildcard anchors at a label boundary', () {
      final origin = AllowedOrigin.host('*.example.com');

      // 不含 ‘.’ 边界的后缀不算子域。
      expect(origin.matches(Uri.parse('https://evilexample.com/')), isFalse);
      expect(origin.matches(Uri.parse('https://badexample.com/')), isFalse);
      // 把通配域塞进路径之外的域名后缀。
      expect(
        origin.matches(Uri.parse('https://example.com.evil.net/')),
        isFalse,
      );
      expect(
        origin.matches(Uri.parse('https://example.com.attacker/')),
        isFalse,
      );
    });

    test('triple wildcard respects scheme and port', () {
      final origin = AllowedOrigin.tryParse('https://*.example.com:443')!;

      expect(origin.matches(Uri.parse('https://a.example.com/')), isTrue);
      expect(origin.matches(Uri.parse('https://a.b.example.com:443/')), isTrue);
      expect(origin.matches(Uri.parse('https://example.com/')), isFalse);
      expect(origin.matches(Uri.parse('http://a.example.com/')), isFalse);
      expect(origin.matches(Uri.parse('https://a.example.com:8443/')), isFalse);
      expect(origin.matches(Uri.parse('https://evilexample.com/')), isFalse);
    });

    test('wildcard triple with omitted port defaults to the scheme port', () {
      final https = AllowedOrigin.tryParse('https://*.example.com')!;

      expect(https.matches(Uri.parse('https://a.example.com:443/')), isTrue);
      expect(https.matches(Uri.parse('https://a.example.com:8443/')), isFalse);
    });

    test('tryParse rejects malformed wildcard entries', () {
      // 通配符必须是最左侧的独立标签。
      expect(AllowedOrigin.tryParse('https://a.*.com'), isNull);
      expect(AllowedOrigin.tryParse('https://*.*'), isNull);
      // 空标签。
      expect(AllowedOrigin.tryParse('https://*.'), isNull);
      expect(AllowedOrigin.tryParse('https://*'), isNull);
      expect(AllowedOrigin.tryParse('https://*.example..com'), isNull);
      expect(AllowedOrigin.tryParse('https://..'), isNull);
    });

    test('AllowedOrigin.host rejects malformed wildcard entries', () {
      expect(() => AllowedOrigin.host('a.*.com'), throwsArgumentError);
      expect(() => AllowedOrigin.host('*'), throwsArgumentError);
      expect(() => AllowedOrigin.host('*.'), throwsArgumentError);
      expect(() => AllowedOrigin.host('*.example..com'), throwsArgumentError);
      expect(() => AllowedOrigin.host(''), throwsArgumentError);
    });
  });

  group('wildcard enforcement', () {
    // 回环地址只有 127.0.0.1，拿不到真实子域；用 `*.0.0.1` 命中
    // `127.0.0.1`，从而在真实 HttpServer 上验证通配符的放行与拦截。
    test('allows a request matching the wildcard triple', () async {
      final client = createClient(
        allowedOrigins: [
          AllowedOrigin.tryParse('http://*.0.0.1:${server.port}')!,
        ],
      );

      final response = await client.request(
        url: '$baseUrl/final',
        method: 'GET',
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(response.body, 'final-ok');
    });

    test('rejects a wildcard scheme/port mismatch before connecting', () async {
      final client = createClient(
        allowedOrigins: [
          AllowedOrigin.tryParse('http://*.0.0.1:${server.port + 1}')!,
        ],
      );

      await expectLater(
        client.request(url: '$baseUrl/final', method: 'GET'),
        throwsA(
          isA<HostNotAllowedException>()
              .having((error) => error.host, 'host', '127.0.0.1')
              .having(
                (error) => error.reason,
                'reason',
                contains('port ${server.port} != ${server.port + 1}'),
              ),
        ),
      );
    });

    test('enforces the wildcard on a redirect hop', () async {
      final client = createClient(
        allowedOrigins: [
          AllowedOrigin.tryParse('http://*.0.0.1:${server.port}')!,
        ],
      );

      await expectLater(
        client.request(url: '$baseUrl/redirect-other-port', method: 'GET'),
        throwsA(
          isA<HostNotAllowedException>()
              .having((error) => error.host, 'host', '127.0.0.1')
              .having((error) => error.reason, 'reason', contains('port')),
        ),
      );
    });

    test('rejects a redirect to a host outside the wildcard', () async {
      final client = createClient(
        allowedOrigins: [AllowedOrigin.host('*.0.0.1')],
      );

      await expectLater(
        client.request(url: '$baseUrl/redirect-evil', method: 'GET'),
        throwsA(
          isA<HostNotAllowedException>().having(
            (error) => error.host,
            'host',
            'evil.invalid',
          ),
        ),
      );
    });
  });

  group('triple enforcement', () {
    test('allows the exact scheme+host+port', () async {
      final client = createClient(
        allowedOrigins: [
          AllowedOrigin.tryParse('http://127.0.0.1:${server.port}')!,
        ],
      );

      final response = await client.request(
        url: '$baseUrl/final',
        method: 'GET',
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(response.body, 'final-ok');
    });

    test('rejects a scheme mismatch before connecting', () async {
      final client = createClient(
        allowedOrigins: [
          AllowedOrigin.tryParse('https://127.0.0.1:${server.port}')!,
        ],
      );

      await expectLater(
        client.request(url: '$baseUrl/final', method: 'GET'),
        throwsA(
          isA<HostNotAllowedException>()
              .having((error) => error.host, 'host', '127.0.0.1')
              .having(
                (error) => error.reason,
                'reason',
                contains('scheme http != https'),
              ),
        ),
      );
    });

    test('rejects a port mismatch before connecting', () async {
      final client = createClient(
        allowedOrigins: [
          AllowedOrigin.tryParse('http://127.0.0.1:${server.port + 1}')!,
        ],
      );

      await expectLater(
        client.request(url: '$baseUrl/final', method: 'GET'),
        throwsA(
          isA<HostNotAllowedException>().having(
            (error) => error.reason,
            'reason',
            contains('port ${server.port} != ${server.port + 1}'),
          ),
        ),
      );
    });

    test('rejects a redirect hop violating the triple', () async {
      final client = createClient(
        allowedOrigins: [
          AllowedOrigin.tryParse('http://127.0.0.1:${server.port}')!,
        ],
      );

      await expectLater(
        client.request(url: '$baseUrl/redirect-other-port', method: 'GET'),
        throwsA(
          isA<HostNotAllowedException>()
              .having((error) => error.host, 'host', '127.0.0.1')
              .having((error) => error.reason, 'reason', contains('port')),
        ),
      );
    });

    test('bare-host entries still match any port on the host', () async {
      final client = createClient(
        allowedOrigins: [AllowedOrigin.host('127.0.0.1')],
      );

      final response = await client.request(
        url: '$baseUrl/final',
        method: 'GET',
      );

      expect(response.statusCode, HttpStatus.ok);
    });
  });
}
