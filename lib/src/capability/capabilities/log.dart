/// grain_log 能力（v1 阶段 3.2 迁入，语义与 host_runtime `_log` 完全一致）。
library;

import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';

import '../capability.dart';

/// `grain_log(level, msg_ptr, msg_len)`：guest 日志进宿主日志环。
/// void import，任何异常都兜成 error 级日志（import 回调抛异常会 segfault）。
class LogCapability extends GrainCapability {
  const LogCapability();

  @override
  String get name => 'log';

  @override
  List<String> get importNames => const ['grain_log'];

  @override
  List<CapabilityImport> build(CapabilityHost host) => [
    CapabilityImport(
      name: 'grain_log',
      params: const [ValueTy.i32, ValueTy.i32, ValueTy.i32],
      results: const [],
      invoke: (args) {
        try {
          host.record(args[0], host.readStr(args[1], args[2]));
        } catch (e) {
          host.record(3, 'log decode failed', error: e);
        }
        return const [];
      },
    ),
  ];
}
