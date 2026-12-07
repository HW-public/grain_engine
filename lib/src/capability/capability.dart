/// 能力层基类型（v1 决策 D）：声明式注册表替代 host_runtime 的硬编码 import。
///
/// 一个 [GrainCapability] 对应一组 `grain.*` import 的宿主实现；装载流程为：
/// 读 metadata.capabilities → 与注册表求交集 → 只注册交集内且模块实际
/// import 的能力 → 缺任何一个拒绝装载（fail-closed，v1 文档 §3 决策 D）。
///
/// 与 host_runtime 的分工：能力实现必须是**纯函数**——返回 host handle /
/// 同步值，不回调 guest（v1 文档 §20.3：async 模式下对重入 assert 失败）。
/// event_wait / pump 等异步桥机制留在 host_runtime，能力只经
/// [CapabilityHost] 与宿主状态交互。
library;

import 'dart:typed_data';

import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';

import '../http/grain_http_client.dart';

/// 能力实现的宿主侧运行时上下文。
///
/// host_runtime 在集成期（3.4）实现本接口并传入 registry.buildImports；
/// 语义与 host_runtime 现有私有方法一一对应：
/// - [readBytes]/[readStr] ← `GrainPlugin.readBytes/readStr`
/// - [registerPending] ← `_registerHostResult()`（表满返回 null）
/// - [registerCompleted] ← `_completeSync()`（不占上限语义，与原件一致）
/// - [complete] ← `_HostResult.complete`
/// - [record] ← `_record`（日志环 + logger 双写，logger 故障静默）
/// - [docIds] ← `GrainPlugin._docIds`（同一集合实例，dispose 归属语义不变）
/// - [httpClient] ← `GrainPlugin._http`（连接池生命周期仍由宿主 dispose 收尾）
abstract class CapabilityHost {
  /// 插件实例名（排障日志用）。
  String get pluginName;

  /// 从 guest 线性内存读原始字节。
  Uint8List readBytes(int ptr, int len);

  /// 从 guest 线性内存读 UTF-8 字符串（strict 解码）。
  String readStr(int ptr, int len);

  /// 登记一个待完成的 host handle；结果表打满返回 null。
  int? registerPending();

  /// 登记一个已完成结果并返回其 host handle（与 `_completeSync` 一致：
  /// 不检查结果表上限，同步能力的最常用路径）。
  int registerCompleted(String responseJson);

  /// 回填某个待完成 host handle 的响应 JSON。
  void complete(int handle, String responseJson);

  /// 写插件日志环（+ logger 回调，回调异常已被宿主吞掉）。
  void record(int level, String msg, {Object? error});

  /// 实例是否已 dispose（doc open 迟到结果的回收判定）。
  bool get isDisposed;

  /// 本实例打开的 docId 归属集合（与宿主共享同一实例）。
  Set<int> get docIds;

  /// 本实例的 HTTP 客户端（白名单语义沿用 GrainHttpClient；连接池由
  /// 宿主在 dispose 时关闭，能力层不接管生命周期）。
  GrainHttpClient get httpClient;
}

/// 一个 grain import 的宿主实现。
///
/// [invoke] 是 **FFI 安全**的：grain import 回调里抛异常会直接 segfault
/// 宿主进程（grain_wasm 实测），所有实现必须自行兜死异常、返回信封。
/// 非 void import 返回单元素表（host handle）；void import 返回空表。
class CapabilityImport {
  const CapabilityImport({
    required this.name,
    required this.params,
    this.results = const [ValueTy.i32],
    required this.invoke,
  });

  /// import 名（不含 `grain.` 前缀），如 `grain_http_request` 的 `http_request`。
  final String name;

  /// import 签名参数类型（全 i32）。
  final List<ValueTy> params;

  /// 返回类型；空表 = void import（如 grain_log）。
  final List<ValueTy> results;

  /// 实际处理逻辑。参数为 guest 传入的 i32 实参，永不抛出。
  final List<int> Function(List<int> args) invoke;
}

/// 已构建的宿主 import（registry → host_runtime 的交付物）。
class BuiltImport {
  BuiltImport({required this.name, required this.function});

  /// import 名（不含 `grain.` 前缀）。
  final String name;

  /// 可直接 `builder.addImport('grain', name, function)` 的宿主函数。
  final WasmFunction function;
}

/// 能力：一组相关 import 的宿主实现（决策 D 的注册表单元）。
abstract class GrainCapability {
  const GrainCapability();

  /// 能力名（metadata `capabilities` 声明与之对应），如 `http`。
  String get name;

  /// 本能力覆盖的 import 名列表（不含 `grain.` 前缀）。
  List<String> get importNames;

  /// 为该实例构建 import 实现。每次装载调用一次；实现不应缓存跨实例状态，
  /// 实例级状态经 [CapabilityHost] 读写。
  List<CapabilityImport> build(CapabilityHost host);
}
