/// grain_xpath_query 能力（v1 阶段 3.2 迁入；v1.1 把解析移出主 isolate）。
///
/// HTML 解析 + XPath 查询 + JSON 编码在 [Isolate.run] 里执行，主 isolate
/// 只做一次字节拷贝与结果转发（K-12：插件对数百 KB 页面跑几十次查询时
/// 主 isolate 成段卡顿）。返回形状不变：`{"results":[...]}` 或
/// `{"code":"abi","message":...}`。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';
import 'package:xpath_selector_html_parser/xpath_selector_html_parser.dart';

import '../capability.dart';

/// `grain_xpath_query(html_ptr, html_len, xpath_ptr, xpath_len)`：
/// HTML XPath 查询，后台 isolate 完成后登记 host handle，
/// guest 经 event_wait 取 `{"results":[string,...]}`。
class XPathCapability extends GrainCapability {
  const XPathCapability();

  @override
  String get name => 'xpath';

  @override
  List<String> get importNames => const ['grain_xpath_query'];

  @override
  List<CapabilityImport> build(CapabilityHost host) => [
    CapabilityImport(
      name: 'grain_xpath_query',
      params: const [ValueTy.i32, ValueTy.i32, ValueTy.i32, ValueTy.i32],
      invoke: (args) {
        try {
          // 传字节而不是字符串：utf8 解码（大页面最贵的一段）挪进 isolate，
          // 主 isolate 只做一次内存拷贝（`_directView` 在回调返回后失效，
          // 必须先复制再跨 isolate 投递）。
          final htmlBytes = Uint8List.fromList(
            host.readBytes(args[0], args[1]),
          );
          final xpath = host.readStr(args[2], args[3]);
          final handle = host.registerPending();
          if (handle == null) {
            // 结果表打满（插件发请求不消费）：与 doc/http 同形回 fuel 信封。
            host.record(2, 'host result table full, rejecting xpath request');
            return [
              host.registerCompleted(
                jsonEncode({
                  'code': 'fuel',
                  'message': 'host result table full',
                }),
              ),
            ];
          }
          unawaited(_run(host, handle, htmlBytes, xpath));
          return [handle];
        } catch (e) {
          // 非法 xpath/html 入参 = 协议违例 → code "abi"。
          host.record(3, 'xpath query failed', error: e);
          return [
            host.registerCompleted(
              jsonEncode({'code': 'abi', 'message': 'xpath failed: $e'}),
            ),
          ];
        }
      },
    ),
  ];

  Future<void> _run(
    CapabilityHost host,
    int handle,
    Uint8List htmlBytes,
    String xpath,
  ) async {
    String response;
    try {
      // 总时限：isolate 极端卡住时不能让它长期占着未落定的结果表条目
      // （表满 64 条后新请求被拒）。超时按 abi 信封回，与解析失败同形。
      response = await Isolate.run(
        () => _query(htmlBytes, xpath),
      ).timeout(const Duration(seconds: 10));
    } on TimeoutException {
      host.record(3, 'xpath isolate timed out');
      response = jsonEncode({
        'code': 'abi',
        'message': 'xpath timed out after 10s',
      });
    } catch (e) {
      host.record(3, 'xpath isolate failed', error: e);
      response = jsonEncode({'code': 'abi', 'message': 'xpath failed: $e'});
    }
    host.complete(handle, response);
  }
}

/// isolate 内执行：解码 + 解析 + 查询 + 编码。任何异常（畸形 UTF-8、
/// 非法 xpath）都转成 abi 信封，与迁入前的主 isolate 语义一致。
String _query(Uint8List htmlBytes, String xpath) {
  try {
    final html = utf8.decode(htmlBytes);
    final query = HtmlXPath.html(html).query(xpath);
    return jsonEncode({
      'results': [for (final node in query.nodes) node.text ?? ''],
    });
  } catch (e) {
    return jsonEncode({'code': 'abi', 'message': 'xpath failed: $e'});
  }
}
