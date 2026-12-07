/// grain_doc_* 能力（v1 阶段 3.2 迁入，语义与 host_runtime
/// `_docOpen` / `_docExtract` / `_docClose` 及其 _run* 完全一致）。
///
/// DOM 解析/提取在 DocWorker isolate 执行（契约 docs/m1-contract.md），
/// 主 isolate 只做消息代理。docId 归属集合经 [CapabilityHost.docIds]
/// 与宿主共享，dispose 释放语义不变。
library;

import 'dart:async';
import 'dart:convert';

import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';

import '../../doc_worker.dart';
import '../capability.dart';

/// `grain_doc_open` / `grain_doc_extract` / `grain_doc_close`：
/// 异步文档生命周期，guest 经 event_wait 取响应。
class DocCapability extends GrainCapability {
  const DocCapability();

  @override
  String get name => 'doc';

  @override
  List<String> get importNames => const [
    'grain_doc_open',
    'grain_doc_extract',
    'grain_doc_close',
  ];

  @override
  List<CapabilityImport> build(CapabilityHost host) => [
    CapabilityImport(
      name: 'grain_doc_open',
      params: const [ValueTy.i32, ValueTy.i32],
      invoke: (args) {
        try {
          final bytes = host.readBytes(args[0], args[1]);
          // 契约 §0：只保证合法 UTF-8；畸形字节宽松解码而非抛错。
          final html = utf8.decode(bytes, allowMalformed: true);
          final handle = host.registerPending();
          if (handle == null) {
            host.record(2, 'host result table full, rejecting doc request');
            return [
              host.registerCompleted(
                jsonEncode({
                  'code': 'fuel',
                  'message': 'host result table full',
                }),
              ),
            ];
          }
          unawaited(_runOpen(host, handle, html, args[1]));
          return [handle];
        } catch (e) {
          host.record(3, 'doc open read failed', error: e);
          return [
            host.registerCompleted(
              jsonEncode({'code': 'abi', 'message': 'invalid html buffer: $e'}),
            ),
          ];
        }
      },
    ),
    CapabilityImport(
      name: 'grain_doc_extract',
      params: const [ValueTy.i32, ValueTy.i32, ValueTy.i32],
      invoke: (args) {
        try {
          final reqJson = host.readStr(args[1], args[2]);
          final handle = host.registerPending();
          if (handle == null) {
            host.record(2, 'host result table full, rejecting doc request');
            return [
              host.registerCompleted(
                jsonEncode({
                  'code': 'fuel',
                  'message': 'host result table full',
                }),
              ),
            ];
          }
          unawaited(_runExtract(host, handle, args[0], reqJson));
          return [handle];
        } catch (e) {
          host.record(3, 'doc extract request decode failed', error: e);
          return [
            host.registerCompleted(
              jsonEncode({'code': 'abi', 'message': 'invalid request: $e'}),
            ),
          ];
        }
      },
    ),
    CapabilityImport(
      name: 'grain_doc_close',
      params: const [ValueTy.i32],
      invoke: (args) {
        try {
          final docId = args[0];
          if (!host.docIds.contains(docId)) {
            return [
              host.registerCompleted(
                jsonEncode({
                  'code': 'abi',
                  'message': 'docId $docId not opened by this plugin',
                }),
              ),
            ];
          }
          // 先移除归属再异步 close：释放是生命周期收尾，Worker 侧异常只记日志。
          host.docIds.remove(docId);
          unawaited(_runClose(host, docId));
          return [host.registerCompleted('{"ok":true}')];
        } catch (e) {
          host.record(3, 'doc close failed', error: e);
          return [
            host.registerCompleted(
              jsonEncode({'code': 'abi', 'message': '$e'}),
            ),
          ];
        }
      },
    ),
  ];

  Future<void> _runOpen(
    CapabilityHost host,
    int handle,
    String html,
    int byteLen,
  ) async {
    try {
      final docId = await DocWorker.instance.open(html);
      if (host.isDisposed) {
        // dispose 已释放过归属集合：迟到的 open 结果直接回收，避免泄漏。
        unawaited(_runClose(host, docId));
        host.complete(
          handle,
          jsonEncode({'code': 'abi', 'message': 'plugin disposed'}),
        );
        return;
      }
      host.docIds.add(docId);
      host.complete(handle, jsonEncode({'docId': docId, 'bytes': byteLen}));
    } on DocLimitException catch (e) {
      host.record(2, 'doc open limit: ${e.message}');
      host.complete(handle, jsonEncode({'code': 'fuel', 'message': e.message}));
    } on DocWorkerException catch (e) {
      host.record(2, 'doc open rejected: ${e.message}');
      host.complete(handle, jsonEncode({'code': e.code, 'message': e.message}));
    } catch (e) {
      host.record(3, 'doc open failed', error: e);
      host.complete(
        handle,
        jsonEncode({'code': 'abi', 'message': 'doc open: $e'}),
      );
    }
  }

  Future<void> _runExtract(
    CapabilityHost host,
    int handle,
    int docId,
    String reqJson,
  ) async {
    try {
      if (!host.docIds.contains(docId)) {
        host.complete(
          handle,
          jsonEncode({
            'code': 'abi',
            'message': 'docId $docId not opened by this plugin',
          }),
        );
        return;
      }
      final decoded = jsonDecode(reqJson);
      if (decoded is! Map<String, dynamic>) {
        host.complete(
          handle,
          jsonEncode({'code': 'abi', 'message': 'request must be an object'}),
        );
        return;
      }
      final response = await DocWorker.instance.extract(docId, decoded);
      host.complete(handle, jsonEncode({'rows': response['rows'] ?? const []}));
    } on DocLimitException catch (e) {
      host.record(2, 'doc extract limit: ${e.message}');
      host.complete(handle, jsonEncode({'code': 'fuel', 'message': e.message}));
    } on DocWorkerException catch (e) {
      host.record(2, 'doc extract rejected: ${e.message}');
      host.complete(handle, jsonEncode({'code': e.code, 'message': e.message}));
    } catch (e) {
      host.record(3, 'doc extract failed', error: e);
      host.complete(
        handle,
        jsonEncode({'code': 'abi', 'message': 'doc extract: $e'}),
      );
    }
  }

  Future<void> _runClose(CapabilityHost host, int docId) async {
    try {
      await DocWorker.instance.close(docId);
    } catch (e) {
      host.record(3, 'doc close failed on worker (docId $docId)', error: e);
    }
  }
}
