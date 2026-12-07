/// grain_xpath_query 能力（v1 阶段 3.2 迁入，语义与 host_runtime
/// `_xpathQuery` 完全一致：同步完成，返回 `{"results":[...]}`）。
library;

import 'dart:convert';

import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';
import 'package:xpath_selector_html_parser/xpath_selector_html_parser.dart';

import '../capability.dart';

/// `grain_xpath_query(html_ptr, html_len, xpath_ptr, xpath_len)`：
/// HTML XPath 查询，同步返回 `{"results":[string,...]}`。
///
/// 与 host_runtime 原件一致：结果表打满检查**不适用**本 import
/// （原件直接分配 handle，只有 http/doc 走 `_registerHostResult` 上限）。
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
          final html = host.readStr(args[0], args[1]);
          final xpath = host.readStr(args[2], args[3]);
          final query = HtmlXPath.html(html).query(xpath);
          return [
            host.registerCompleted(
              jsonEncode({
                'results': [for (final node in query.nodes) node.text ?? ''],
              }),
            ),
          ];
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
}
