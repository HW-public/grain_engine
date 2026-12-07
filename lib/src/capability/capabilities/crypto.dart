/// grain_crypto_* 能力（v1 阶段 3.2 迁入，语义与 host_runtime
/// `_cryptoMd5` / `_cryptoBase64` 完全一致：同步完成，出错回 `abi` 信封）。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';

import '../capability.dart';

/// `grain_crypto_md5(ptr, len)` / `grain_crypto_base64_encode(ptr, len)`：
/// 纯计算同步返回 `{"value":"..."}`。
class CryptoCapability extends GrainCapability {
  const CryptoCapability();

  @override
  String get name => 'crypto';

  @override
  List<String> get importNames => const [
    'grain_crypto_md5',
    'grain_crypto_base64_encode',
  ];

  @override
  List<CapabilityImport> build(CapabilityHost host) => [
    CapabilityImport(
      name: 'grain_crypto_md5',
      params: const [ValueTy.i32, ValueTy.i32],
      invoke: (args) {
        try {
          final digest = md5.convert(host.readBytes(args[0], args[1]));
          return [
            host.registerCompleted(jsonEncode({'value': digest.toString()})),
          ];
        } catch (e) {
          host.record(3, 'md5 failed', error: e);
          return [
            host.registerCompleted(
              jsonEncode({'code': 'abi', 'message': 'md5 failed: $e'}),
            ),
          ];
        }
      },
    ),
    CapabilityImport(
      name: 'grain_crypto_base64_encode',
      params: const [ValueTy.i32, ValueTy.i32],
      invoke: (args) {
        try {
          return [
            host.registerCompleted(
              jsonEncode({
                'value': base64Encode(host.readBytes(args[0], args[1])),
              }),
            ),
          ];
        } catch (e) {
          host.record(3, 'base64 failed', error: e);
          return [
            host.registerCompleted(
              jsonEncode({'code': 'abi', 'message': 'base64 failed: $e'}),
            ),
          ];
        }
      },
    ),
  ];
}
