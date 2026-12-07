import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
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

  GrainHttpClient createClient({Set<String>? allowedHosts}) {
    final client = GrainHttpClient(allowedHosts: allowedHosts);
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

  test('keeps DioException for a 404 response', () async {
    final client = createClient(allowedHosts: {'127.0.0.1'});

    await expectLater(
      client.request(url: '$baseUrl/404', method: 'GET'),
      throwsA(isA<DioException>()),
    );
  });
}
