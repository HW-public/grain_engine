/// grain_http_request 能力（v1 阶段 3.2 迁入，语义与 host_runtime
/// `_httpRequest` / `_runHttp` 完全一致：异步执行、信封响应）。
///
/// 迁移说明：白名单/重定向语义仍由 [CapabilityHost.httpClient]
/// （GrainHttpClient）承载，行为与原件逐行一致；v1 的权限三元组
/// （policy.dart）在集成期由 host 侧组装后注入 allowedOrigins。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';

import '../../http/grain_http_client.dart';
import '../capability.dart';

/// `grain_http_request(req_ptr, req_len)` → host handle；异步完成后
/// guest 经 event_wait 取响应。响应信封：
/// 成功 `{"status","body","headers"}`；拒绝 `{"code":"permission"}`;
/// 网络失败 `{"code":"http","message","httpStatus"?}`。
class HttpCapability extends GrainCapability {
  const HttpCapability();

  @override
  String get name => 'http';

  @override
  List<String> get importNames => const ['grain_http_request'];

  @override
  List<CapabilityImport> build(CapabilityHost host) => [
    CapabilityImport(
      name: 'grain_http_request',
      params: const [ValueTy.i32, ValueTy.i32],
      invoke: (args) {
        // 全函数兜底：readStr 解码失败等异常穿出 FFI 会 segfault 宿主进程。
        try {
          final reqJson = host.readStr(args[0], args[1]);
          final handle = host.registerPending();
          if (handle == null) {
            // 结果表打满（插件发请求不消费）：拒绝新请求，防宿主内存膨胀。
            // 沙箱资源冲突 → code "fuel"（SandboxError）。
            host.record(
              2,
              'host result table full, rejecting request: $reqJson',
            );
            return [
              host.registerCompleted(
                jsonEncode({
                  'code': 'fuel',
                  'message': 'host result table full',
                }),
              ),
            ];
          }
          unawaited(_run(host, handle, reqJson));
          return [handle];
        } catch (e) {
          // 插件发来的请求形状不符 = 协议违例 → code "abi"。
          host.record(3, 'http request decode failed', error: e);
          return [
            host.registerCompleted(
              jsonEncode({'code': 'abi', 'message': 'invalid request: $e'}),
            ),
          ];
        }
      },
    ),
  ];

  Future<void> _run(CapabilityHost host, int handle, String reqJson) async {
    try {
      final req = jsonDecode(reqJson) as Map<String, dynamic>;
      final url = req['url'] as String;
      final response = await host.httpClient.request(
        url: url,
        method: (req['method'] as String?) ?? 'GET',
        headers: (req['headers'] as Map?)?.cast<String, dynamic>(),
        body: (req['body'] as String?)?.isNotEmpty == true
            ? req['body'] as String
            : null,
      );
      host.complete(
        handle,
        jsonEncode({
          'status': response.statusCode,
          'body': response.body,
          'headers': response.headers,
        }),
      );
    } on HostNotAllowedException catch (e) {
      host.record(2, 'host not allowed: ${e.host}', error: e);
      host.complete(
        handle,
        jsonEncode({
          'code': 'permission',
          'message': 'host not allowed: ${e.host}',
        }),
      );
    } on DioException catch (e) {
      host.record(3, 'http request failed', error: e);
      // 能力层失败：能拿到源站状态码就带上（guest 可区分风控/超时）。
      final status = e.response?.statusCode;
      host.complete(
        handle,
        jsonEncode({
          'code': 'http',
          'message': e.toString(),
          if (status != null) 'httpStatus': status,
        }),
      );
    } catch (e) {
      host.record(3, 'http request failed', error: e);
      host.complete(
        handle,
        jsonEncode({'code': 'http', 'message': e.toString()}),
      );
    }
  }
}
