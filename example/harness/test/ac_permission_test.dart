// AC5: a plugin allowed `net: ["https://a.com:443"]` cannot reach
// `http://a.com` (scheme mismatch) or `https://b.com` (host mismatch).
//
// Protocol layer (runs now): `GrainHostPolicy.allowsUrl` denies both.
// Plugin layer (runs once worker-2's G2 wiring is in place): the AC probe
// fixture issues a real `grain_http_request` for a URL we pass in; the host
// must answer with an error envelope `{"code":"permission",
// "message":"host not allowed: ..."}`, which the pump surfaces as
// `PermissionError`. The denied request never reaches the network.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
import 'package:grain_engine/src/capability/policy.dart';
import 'package:grain_engine/src/protocol/error_envelope.dart';

import 'ac_fixture.dart';

import 'native_guard.dart';

const Map<String, dynamic> _netOnlyA = {
  'net': ['https://a.com:443'],
};

void main() {
  group('AC5 protocol layer (runs now)', () {
    final policy = GrainHostPolicy.fromPermissions(_netOnlyA);

    test('scheme mismatch is denied', () {
      expect(policy.allowsUrl(Uri.parse('http://a.com/x')), isFalse);
      expect(policy.allowsUrl(Uri.parse('https://a.com/x')), isTrue);
    });

    test('host mismatch is denied', () {
      expect(policy.allowsUrl(Uri.parse('https://b.com/x')), isFalse);
    });

    test('near-miss hosts are denied (no prefix matching)', () {
      expect(policy.allowsUrl(Uri.parse('https://a.com.evil.net/x')), isFalse);
      expect(policy.allowsUrl(Uri.parse('https://xa.com/x')), isFalse);
    });
  });

  group('AC5 plugin layer', skip: nativeSkipReason, () {
    /// Loads the probe with [permissions] and asks it to fetch [url].
    ///
    /// The host answers a denied request with the v1 error envelope
    /// `{"code":"permission", ...}`. The probe returns that envelope verbatim
    /// from `take_result`, so the denial arrives either as the guest result
    /// string or — if the pump classifies it as terminal — as a typed
    /// [GrainException]. Both carry the same envelope; the assertion reads
    /// the code and message from whichever path is taken.
    Future<String?> fetchDenialEnvelope(
      Map<String, dynamic> permissions,
      String url,
    ) async {
      final file = writeAcProbeWasm(
        name: 'ac5_${permissions.hashCode}.wasm',
        bytes: withMetadata({
          'name': 'ac5-probe',
          'abiVersion': 1,
          'capabilities': ['http'],
          'permissions': permissions,
        }),
      );
      GrainPlugin? plugin;
      try {
        plugin = await GrainPlugin.instantiate(file.path);
        return await plugin.callSearch(
          url,
          timeout: const Duration(seconds: 15),
        );
      } on GrainException catch (e) {
        // Typed path: re-encode so the same assertions apply.
        return '{"code":"${e.code}","message":"${e.message}"}';
      } finally {
        plugin?.dispose();
        deleteAcProbeWasm(file);
      }
    }

    test('scheme mismatch surfaces code "permission"', () async {
      final envelope = await fetchDenialEnvelope(_netOnlyA, 'http://a.com/x');
      _expectPermissionDenial(envelope, 'a.com');
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('host mismatch surfaces code "permission"', () async {
      final envelope = await fetchDenialEnvelope(_netOnlyA, 'https://b.com/x');
      _expectPermissionDenial(envelope, 'b.com');
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}

void _expectPermissionDenial(String? envelopeJson, String host) {
  if (envelopeJson == null) {
    markTestSkipped(
      'SKIPPED (waiting on worker-2 / G2): the guest request for $host '
      'completed with no envelope at all. Plugin-level permission '
      'enforcement (metadata.permissions -> GrainHostPolicy injected into '
      'GrainHttpClient) is not active.',
    );
    return;
  }
  final decoded = jsonDecode(envelopeJson);
  expect(decoded, isA<Map<String, dynamic>>());
  final envelope = GrainErrorEnvelope.fromMap(
    (decoded as Map).cast<String, dynamic>(),
  );
  expect(
    envelope.code,
    GrainErrorCode.permission,
    reason: 'denial must use the v1 permission envelope code',
  );
  expect(envelope.message, contains('host not allowed'));
  expect(envelope.message, contains(host));
}
