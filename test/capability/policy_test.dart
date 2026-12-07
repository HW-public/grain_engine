import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/src/capability/policy.dart';

GrainHostPolicy _policy(List<String> net) =>
    GrainHostPolicy.fromPermissions({'net': net});

void main() {
  test('exact triple allows, scheme/port mismatch denies', () {
    final p = _policy(['https://a.com:443']);
    expect(p.allowsUrl(Uri.parse('https://a.com/x')), isTrue);
    expect(p.allowsUrl(Uri.parse('http://a.com/x')), isFalse);
    expect(p.allowsUrl(Uri.parse('https://a.com:8443/x')), isFalse);
    expect(p.allowsUrl(Uri.parse('https://b.com/x')), isFalse);
  });

  test('port defaults to scheme default when omitted', () {
    final p = _policy(['https://a.com']);
    expect(p.allowsUrl(Uri.parse('https://a.com')), isTrue);
    expect(p.allowsUrl(Uri.parse('https://a.com:8443')), isFalse);

    final http = _policy(['http://a.com']);
    expect(http.allowsUrl(Uri.parse('http://a.com')), isTrue);
    expect(http.allowsUrl(Uri.parse('https://a.com')), isFalse);
  });

  test('wildcard matches any depth of subdomain, not apex', () {
    final p = _policy(['https://*.a.com:443']);
    expect(p.allowsUrl(Uri.parse('https://x.a.com')), isTrue);
    expect(p.allowsUrl(Uri.parse('https://x.y.a.com')), isTrue);
    expect(p.allowsUrl(Uri.parse('https://a.com')), isFalse);
  });

  test('wildcard is label-anchored, no string-prefix tricks', () {
    final p = _policy(['https://*.a.com:443']);
    expect(p.allowsUrl(Uri.parse('https://evila.com')), isFalse);
    expect(p.allowsUrl(Uri.parse('https://a.com.evil.net')), isFalse);
    expect(p.allowsUrl(Uri.parse('https://xa.com')), isFalse);
  });

  test('private network denied unless explicitly listed', () {
    expect(_policy([]).allowsUrl(Uri.parse('http://127.0.0.1:8080')), isFalse);
    expect(
      _policy([
        'http://*.example.com',
      ]).allowsUrl(Uri.parse('http://192.168.1.1')),
      isFalse,
    );
    // 声明了私有 host 也不放行：必须显式开 allowPrivateNetwork。
    expect(
      _policy([
        'http://192.168.1.1:80',
      ]).allowsUrl(Uri.parse('http://192.168.1.1')),
      isFalse,
    );
    // 显式 opt-in 后，精确规则才生效。
    final optedIn = GrainHostPolicy.fromPermissions({
      'net': ['http://192.168.1.1:80'],
    }, allowPrivateNetwork: true);
    expect(optedIn.allowsUrl(Uri.parse('http://192.168.1.1')), isTrue);
  });

  test('private host classification', () {
    for (final host in [
      'localhost',
      '127.0.0.1',
      '10.1.2.3',
      '172.16.0.1',
      '172.31.255.255',
      '192.168.0.1',
      '169.254.1.1',
      '::1',
      'fd00::1',
      'fe80::1',
    ]) {
      expect(GrainHostPolicy.isPrivateHost(host), isTrue, reason: host);
    }
    for (final host in ['8.8.8.8', 'example.com', '172.32.0.1', '::2']) {
      expect(GrainHostPolicy.isPrivateHost(host), isFalse, reason: host);
    }
  });

  test('log and crypto permissions', () {
    final p = GrainHostPolicy.fromPermissions({
      'log': true,
      'crypto': ['md5', 'base64'],
    });
    expect(p.allowsLog(), isTrue);
    expect(p.allowsCrypto('md5'), isTrue);
    expect(p.allowsCrypto('sha256'), isFalse);
    expect(GrainHostPolicy.denyAll().allowsLog(), isFalse);
  });

  test('malformed rules are rejected at parse time', () {
    expect(
      () => GrainHostPolicy.fromPermissions({'net': 'https://a.com'}),
      throwsA(isA<PolicyFormatException>()),
    );
    expect(
      () => GrainHostPolicy.fromPermissions({
        'net': ['ftp://a.com'],
      }),
      throwsA(isA<PolicyFormatException>()),
    );
    expect(
      () => GrainHostPolicy.fromPermissions({
        'net': ['https://a.*.com'],
      }),
      throwsA(isA<PolicyFormatException>()),
    );
  });
}
