// Minimal `CapabilityHost` used by the AC6 registry tests: records every
// invocation in memory, does no real IO.
import 'dart:typed_data';

import 'package:grain_engine/src/capability/capability.dart';
import 'package:grain_engine/src/http/grain_http_client.dart';

class AcEchoHost implements CapabilityHost {
  AcEchoHost({this.pluginName = 'ac-test'});

  @override
  final String pluginName;

  int _next = 1;
  final Map<int, String> completed = {};
  final List<String> logs = [];

  @override
  bool get isDisposed => false;

  @override
  final Set<int> docIds = {};

  @override
  GrainHttpClient get httpClient => throw UnimplementedError('no HTTP in test');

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
