/// grain_now 能力（v1 新增；AC6 的靶子能力，host_runtime 无对应实现）。
///
/// wasm 内无时钟（HTTP 响应的 Date header 只是推导手段），宿主时钟
/// 以 `{"value": <epochMillis>}` 提供给 guest。
library;

import 'dart:convert';

import '../capability.dart';

/// `grain_now()` → 同步返回 `{"value": <Unix epoch 毫秒>}`。
class ClockCapability extends GrainCapability {
  const ClockCapability();

  @override
  String get name => 'clock';

  @override
  List<String> get importNames => const ['grain_now'];

  @override
  List<CapabilityImport> build(CapabilityHost host) => [
    CapabilityImport(
      name: 'grain_now',
      params: const [],
      invoke: (args) {
        try {
          return [
            host.registerCompleted(
              jsonEncode({'value': DateTime.now().millisecondsSinceEpoch}),
            ),
          ];
        } catch (e) {
          host.record(3, 'clock now failed', error: e);
          return [
            host.registerCompleted(
              jsonEncode({'code': 'abi', 'message': 'clock: $e'}),
            ),
          ];
        }
      },
    ),
  ];
}
