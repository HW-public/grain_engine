import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/src/protocol/error_envelope.dart';

void main() {
  test('v1 codes round-trip', () {
    for (final code in GrainErrorCode.values) {
      final env = GrainErrorEnvelope(code: code, message: 'm');
      final parsed = GrainErrorEnvelope.parse(env.encode());
      expect(parsed.code, code);
      expect(parsed.message, 'm');
    }
  });

  test('legacy fuel/timeout normalize to sandbox with original in detail', () {
    final env = GrainErrorEnvelope.parse(
      '{"code":"fuel","message":"out of fuel"}',
    );
    expect(env.code, GrainErrorCode.sandbox);
    expect(env.message, 'out of fuel');
    expect(env.detail, contains('fuel'));

    final timeout = GrainErrorEnvelope.parse(
      '{"code":"timeout","message":"pump timed out"}',
    );
    expect(timeout.code, GrainErrorCode.sandbox);
    expect(timeout.detail, contains('timeout'));
  });

  test('old-style {"error"} is treated as plugin', () {
    final env = GrainErrorEnvelope.parse('{"error":"bad things"}');
    expect(env.code, GrainErrorCode.plugin);
    expect(env.message, 'bad things');
    expect(env.isError, isTrue);
  });

  test('unknown code falls back to abi', () {
    final env = GrainErrorEnvelope.parse('{"code":"weird","message":"x"}');
    expect(env.code, GrainErrorCode.abi);
  });

  test('httpStatus survives round-trip', () {
    final env = GrainErrorEnvelope(
      code: GrainErrorCode.http,
      message: '503',
      httpStatus: 503,
    );
    expect(GrainErrorEnvelope.parse(env.encode()).httpStatus, 503);
  });

  test('non-object / invalid JSON throws EnvelopeFormatException', () {
    expect(
      () => GrainErrorEnvelope.parse('[]'),
      throwsA(isA<EnvelopeFormatException>()),
    );
    expect(
      () => GrainErrorEnvelope.parse('{'),
      throwsA(isA<EnvelopeFormatException>()),
    );
  });

  test('ok envelope is not an error', () {
    final env = GrainErrorEnvelope(code: GrainErrorCode.ok, message: '');
    expect(env.isOk, isTrue);
    expect(env.isError, isFalse);
  });
}
