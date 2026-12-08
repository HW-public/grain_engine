// End-to-end: a completed HTTP exchange reaches the guest intact for ANY
// status code.
//
// Hosts commonly gate their pages behind non-standard status codes (850 is a
// popular anti-bot challenge) or plain 4xx/5xx pages. The engine must not
// special-case any of them: status, headers and body go into the success
// envelope, and the plugin decides. Only a transport failure (no response)
// becomes an error envelope.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

import 'ac_fixture.dart';

import 'native_guard.dart';

const _challengeBody =
    '<!DOCTYPE html><html><head><title>Protected</title></head>'
    '<body>challenge-body-marker</body></html>';

Future<void> _handle(HttpRequest request) async {
  final path = request.uri.path;
  if (path == '/challenge') {
    // Non-standard status code, as used by anti-bot gates.
    request.response.statusCode = 850;
    request.response.write(_challengeBody);
  } else if (path == '/limited') {
    request.response.statusCode = HttpStatus.tooManyRequests;
    request.response.headers.set('retry-after', '30');
    request.response.write('rate limited, retry in 30s');
  } else {
    request.response.statusCode = HttpStatus.notFound;
    request.response.write('nope');
  }
  await request.response.close();
}

void main() {
  late HttpServer server;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handle);
  });

  tearDown(() async {
    await server.close(force: true);
  });

  Future<String> fetch(String path) async {
    final url = 'http://127.0.0.1:${server.port}$path';
    final file = writeAcProbeWasm(
      name: 'ac_http_status_$pid.wasm',
      bytes: withMetadata({
        'name': 'http-status-probe',
        'abiVersion': 1,
        'capabilities': ['http'],
        'permissions': {
          'net': ['http://127.0.0.1:${server.port}'],
        },
      }),
    );
    GrainPlugin? plugin;
    try {
      plugin = await GrainPlugin.instantiate(
        file.path,
        allowPrivateNetwork: true,
      );
      return await plugin.callSearch(url, timeout: const Duration(seconds: 15));
    } finally {
      plugin?.dispose();
      deleteAcProbeWasm(file);
    }
  }

  test(
    'an 850 challenge page arrives with status and body',
    () async {
      final raw = await fetch('/challenge');
      final envelope = jsonDecode(raw) as Map<String, dynamic>;

      expect(
        envelope['status'],
        850,
        reason: 'no status code is special-cased',
      );
      expect(envelope['body'], contains('challenge-body-marker'));
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );

  test(
    'a 429 arrives with its headers and body',
    () async {
      final raw = await fetch('/limited');
      final envelope = jsonDecode(raw) as Map<String, dynamic>;

      expect(envelope['status'], 429);
      expect(envelope['body'], contains('rate limited'));
      expect(
        (envelope['headers'] as Map)['retry-after'],
        '30',
        reason: 'headers of a non-2xx response are data too',
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: nativeSkipReason,
  );

  test(
    'a transport failure still reports code "http"',
    () async {
      // Bind then close to get a port nothing listens on.
      final dead = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = dead.port;
      await dead.close();

      final file = writeAcProbeWasm(
        name: 'ac_http_dead_$pid.wasm',
        bytes: withMetadata({
          'name': 'http-dead-probe',
          'abiVersion': 1,
          'capabilities': ['http'],
          'permissions': {
            'net': ['http://127.0.0.1:$port'],
          },
        }),
      );
      GrainPlugin? plugin;
      try {
        plugin = await GrainPlugin.instantiate(
          file.path,
          allowPrivateNetwork: true,
        );
        final raw = await plugin.callSearch(
          'http://127.0.0.1:$port/',
          timeout: const Duration(seconds: 30),
        );
        final envelope = jsonDecode(raw) as Map<String, dynamic>;
        expect(envelope['code'], 'http');
        expect(envelope.containsKey('status'), isFalse);
      } finally {
        plugin?.dispose();
        deleteAcProbeWasm(file);
      }
    },
    timeout: const Timeout(Duration(seconds: 90)),
    skip: nativeSkipReason,
  );
}
