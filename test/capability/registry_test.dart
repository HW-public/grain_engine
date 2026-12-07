import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/src/capability/capability.dart';
import 'package:grain_engine/src/capability/registry.dart';
import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';
import 'package:grain_engine/src/http/grain_http_client.dart';

/// 最小 CapabilityHost 桩：只记录调用，不做真实 IO。
class _FakeHost implements CapabilityHost {
  int _next = 1;
  final Map<int, String> completed = {};
  final List<String> logs = [];

  @override
  String get pluginName => 'fake';

  @override
  bool get isDisposed => false;

  @override
  final Set<int> docIds = {};

  @override
  GrainHttpClient get httpClient => throw UnimplementedError('no http in test');

  @override
  Uint8List readBytes(int ptr, int len) => Uint8List(len);

  @override
  String readStr(int ptr, int len) => '';

  @override
  int? registerPending() => _next++;

  @override
  int registerCompleted(String responseJson) {
    final id = _next++;
    completed[id] = responseJson;
    return id;
  }

  @override
  void complete(int handle, String responseJson) {
    completed[handle] = responseJson;
  }

  @override
  void record(int level, String msg, {Object? error}) => logs.add(msg);
}

class _EchoCapability extends GrainCapability {
  const _EchoCapability();

  @override
  String get name => 'echo';

  @override
  List<String> get importNames => const ['grain_echo'];

  @override
  List<CapabilityImport> build(CapabilityHost host) => [
    CapabilityImport(
      name: 'grain_echo',
      params: const [ValueTy.i32],
      invoke: (args) => [host.registerCompleted('${args.first}')],
    ),
  ];
}

void main() {
  test('register/resolve/list', () {
    final registry = CapabilityRegistry.standard();
    expect(registry.resolve('http'), isNotNull);
    expect(registry.resolveImport('grain_http_request'), isNotNull);
    expect(
      registry.list(),
      containsAll(['clock', 'crypto', 'doc', 'http', 'log', 'xpath']),
    );
  });

  test('AC6: adding a capability is a one-line registration', () {
    final registry = CapabilityRegistry.standard()
      ..register(const _EchoCapability());
    expect(registry.resolve('echo'), isNotNull);
    final built = registry.buildImports({'grain.grain_echo'}, _FakeHost());
    expect(built.single.name, 'grain_echo');
  });

  test('buildImports only links declared imports', () {
    final registry = CapabilityRegistry.standard();
    final built = registry.buildImports({
      'grain.grain_log',
      'grain.grain_crypto_md5',
    }, _FakeHost());
    expect(
      built.map((b) => b.name),
      containsAll(['grain_log', 'grain_crypto_md5']),
    );
    expect(built.map((b) => b.name), isNot(contains('grain_http_request')));
  });

  test('duplicate import claimed by two capabilities fails fast', () {
    final registry = CapabilityRegistry()..register(const _EchoCapability());
    // const 构造会被规范化成同一实例 → 幂等。
    expect(() => registry.register(const _EchoCapability()), returnsNormally);
    // 不同能力抢同一个 import → ArgumentError。
    expect(() => registry.register(_ImpostorCapability()), throwsArgumentError);
  });
}

/// 与 [_EchoCapability] 抢同一个 import 名，模拟两个能力冲突。
class _ImpostorCapability extends GrainCapability {
  @override
  String get name => 'impostor';

  @override
  List<String> get importNames => const ['grain_echo'];

  @override
  List<CapabilityImport> build(CapabilityHost host) => const [];
}
