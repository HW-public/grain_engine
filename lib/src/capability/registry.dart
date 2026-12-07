/// 能力注册表（v1 阶段 3.1，决策 D）。
///
/// AC6 目标：新增一个能力 = `registry.register(XxxCapability())` 一行 +
/// 测试，host_runtime 核心零改动。装载期 host_runtime 调用
/// [buildImports]，按模块实际声明的 import（`grain.*` 形状，与
/// `module.getImports()` 输出一致）只链接注册表内存在的能力。
library;

import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';

import 'capabilities/clock.dart';
import 'capabilities/crypto.dart';
import 'capabilities/doc.dart';
import 'capabilities/http.dart';
import 'capabilities/log.dart';
import 'capabilities/xpath.dart';
import 'capability.dart';

/// 能力注册表。register/resolve/list 为基本操作；[buildImports] 是装载期
/// 的装配入口。
class CapabilityRegistry {
  CapabilityRegistry();

  final Map<String, GrainCapability> _byName = {};
  final Map<String, GrainCapability> _byImport = {};

  /// 注册一个能力。同名能力重复注册同一实例为幂等；不同实例或
  /// import 名被其他能力占用时抛 [ArgumentError]（fail fast，
  /// 避免两个能力静默抢同一个 import）。
  void register(GrainCapability capability) {
    final existing = _byName[capability.name];
    if (existing != null && !identical(existing, capability)) {
      throw ArgumentError('capability "${capability.name}" already registered');
    }
    for (final importName in capability.importNames) {
      final owner = _byImport[importName];
      if (owner != null && !identical(owner, capability)) {
        throw ArgumentError(
          'import "$importName" already claimed by capability '
          '"${owner.name}"',
        );
      }
    }
    _byName[capability.name] = capability;
    for (final importName in capability.importNames) {
      _byImport[importName] = capability;
    }
  }

  /// 按能力名解析（metadata `capabilities` 的交集判定用）。
  GrainCapability? resolve(String name) => _byName[name];

  /// 按 import 名解析（完整 wasm import 名，如 `grain_http_request`）。
  GrainCapability? resolveImport(String importName) => _byImport[importName];

  /// 已注册能力名（字典序，稳定输出）。
  List<String> list() {
    final names = _byName.keys.toList()..sort();
    return List.unmodifiable(names);
  }

  /// 装配：按模块实际声明的 import 构建宿主函数表。
  ///
  /// [declared] 为 `'grain.<name>'` 形状集合（host_runtime 现有
  /// `module.getImports().map((i) => '${i.module}.${i.name}')` 产物）。
  /// 返回的每个 [BuiltImport] 可直接 `builder.addImport('grain', ...)`
  /// 替换 host_runtime 的九个 addImportIfDeclared 硬编码块。
  List<BuiltImport> buildImports(Set<String> declared, CapabilityHost host) {
    final out = <BuiltImport>[];
    for (final capability in _byName.values) {
      for (final imp in capability.build(host)) {
        if (declared.contains('grain.${imp.name}')) {
          out.add(BuiltImport(name: imp.name, function: _toWasmFunction(imp)));
        }
      }
    }
    return out;
  }

  /// 内置六个能力（log/http/xpath/crypto/clock/doc）的注册表。
  factory CapabilityRegistry.standard() => CapabilityRegistry()
    ..register(LogCapability())
    ..register(HttpCapability())
    ..register(XPathCapability())
    ..register(CryptoCapability())
    ..register(ClockCapability())
    ..register(DocCapability());
}

/// 把 [CapabilityImport] 包成 grain_wasm 的 [WasmFunction]。
/// grain_wasm 的 WasmFunction.inner 按位置签名接收参数，这里按参数个数
/// 分发（能力 import 全是 0~4 个 i32，超出即编程错误）。
///
/// [CapabilityImport.invoke] 返回 `List<int>`；grain_wasm 的闭包返回值
/// 直接作为 wasm 的 i32 结果，这里取首元素。
WasmFunction _toWasmFunction(CapabilityImport imp) {
  if (imp.results.isEmpty) {
    switch (imp.params.length) {
      case 1:
        return WasmFunction.voidReturn(
          (int a) {
            imp.invoke([a]);
          },
          params: imp.params,
          name: imp.name,
        );
      case 3:
        return WasmFunction.voidReturn(
          (int a, int b, int c) {
            imp.invoke([a, b, c]);
          },
          params: imp.params,
          name: imp.name,
        );
      default:
        throw ArgumentError(
          'void import "${imp.name}" has unsupported arity '
          '${imp.params.length}',
        );
    }
  }
  switch (imp.params.length) {
    case 0:
      return WasmFunction(
        () => imp.invoke(const []).first,
        params: imp.params,
        results: imp.results,
        name: imp.name,
      );
    case 1:
      return WasmFunction(
        (int a) => imp.invoke([a]).first,
        params: imp.params,
        results: imp.results,
        name: imp.name,
      );
    case 2:
      return WasmFunction(
        (int a, int b) => imp.invoke([a, b]).first,
        params: imp.params,
        results: imp.results,
        name: imp.name,
      );
    case 3:
      return WasmFunction(
        (int a, int b, int c) => imp.invoke([a, b, c]).first,
        params: imp.params,
        results: imp.results,
        name: imp.name,
      );
    case 4:
      return WasmFunction(
        (int a, int b, int c, int d) => imp.invoke([a, b, c, d]).first,
        params: imp.params,
        results: imp.results,
        name: imp.name,
      );
    default:
      throw ArgumentError(
        'import "${imp.name}" has unsupported arity ${imp.params.length}',
      );
  }
}
