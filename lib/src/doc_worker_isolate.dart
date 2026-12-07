/// Doc Worker isolate 入口：持有所有已解析的 `package:html` 文档，
/// 在 Worker 内完成解析与选择器提取（架构 D2，主 isolate 不碰 DOM）。
///
/// 消息形状（由 `doc_worker.dart` 生成，内部协议，非 ABI 契约）：
/// - 请求：`{"id": int, "op": "open"|"extract"|"close"|"closeMany"|"shutdown", ...}`
/// - 成功：`{"id": int, "ok": true, "result": object}`
/// - 失败：`{"id": int, "ok": false, "code": "abi"|"fuel", "message": String}`
library;

import 'dart:isolate';

import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;

import 'doc_worker.dart';

/// 异常转字符串：优先用 [Error.toString]，避免抛对象本身丢失信息。
String errorOf(Object e) => e.toString();

/// 括号平衡扫描的纯函数实现（在 Worker isolate 内跑，便于不启 isolate 的单测）。
///
/// 从 [from]（或 [marker] 首次出现之后）开始找第一个 [open] 字符，随后按深度
/// 配对：字符串字面量内的括号不计数，`\` 后一个字符整体跳过（`\"` 不会提前
/// 结束字符串）。找到深度归零的 [close] 时返回含首尾括号的片段。
///
/// 返回 null：没有 [open]、到末尾仍未平衡、或结果长度超过 [maxLength]。
String? balancedJsonSlice(
  String input, {
  int from = 0,
  String? marker,
  int open = 0x7b,
  int close = 0x7d,
  int maxLength = 262144,
}) {
  var start = from < 0 ? 0 : from;
  if (marker != null && marker.isNotEmpty) {
    final at = input.indexOf(marker, start);
    if (at < 0) return null;
    start = at + marker.length;
  }
  if (start > input.length) return null;

  var depth = 0;
  var inString = false;
  var escaped = false;
  var opened = false;
  var begin = -1;
  for (var i = start; i < input.length; i++) {
    final c = input.codeUnitAt(i);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (c == 0x5c) {
        // 反斜杠：下一个字符无条件吃掉。
        escaped = true;
      } else if (c == 0x22) {
        inString = false;
      }
      continue;
    }
    if (c == 0x22) {
      inString = true;
      continue;
    }
    if (!opened) {
      if (c != open) continue;
      opened = true;
      begin = i;
      depth = 1;
      continue;
    }
    if (c == open) {
      depth++;
    } else if (c == close) {
      depth--;
      if (depth == 0) {
        final end = i + 1;
        if (end - begin > maxLength) return null;
        return input.substring(begin, end);
      }
    }
    // 已扫描长度超过上限：最终结果只会更长，提前放弃（不扫完整页）。
    if (i - begin + 1 > maxLength) return null;
  }
  return null;
}

/// Worker 入口：isolate 启动后第一条消息必须是主 isolate 的 SendPort。
/// [firstDocId] 是本次 isolate 的 docId 起始值；Worker 被超时 kill 后重建时
/// 由宿主传入「已用过的最大值 + 1」，保证 docId 在整个进程内单调、跨重建不复用
/// （否则旧插件手里的陈旧 docId 可能指向新文档）。
void docWorkerMain((SendPort, int) args) {
  final (toHost, firstDocId) = args;
  final inbox = ReceivePort();
  // 契约 §3：docId 由 Worker 全局自增，跨插件唯一。
  final docs = <int, Document>{};
  var nextDocId = firstDocId;

  toHost.send(<String, Object?>{'type': 'ready', 'port': inbox.sendPort});

  void reply(int id, Map<String, Object?> result) {
    toHost.send(<String, Object?>{'id': id, 'ok': true, 'result': result});
  }

  void replyError(int id, String code, String message) {
    toHost.send(<String, Object?>{
      'id': id,
      'ok': false,
      'code': code,
      'message': message,
    });
  }

  inbox.listen((Object? message) {
    if (message is! Map) return;
    final rawId = message['id'];
    if (rawId is! int) return;
    final id = rawId;

    try {
      switch (message['op']) {
        case 'open':
          final html = message['html'];
          if (html is! String) {
            replyError(id, 'abi', 'doc.open: html must be a string');
            return;
          }
          // 契约 §1：上限在主机侧已按 UTF-8 字节拦截，这里兜底重复检查。
          final byteLen = message['bytes'];
          if (byteLen is int && byteLen > maxDocBytes) {
            replyError(
              id,
              'fuel',
              'doc.open: $byteLen bytes exceeds the $maxDocBytes byte limit',
            );
            return;
          }
          // 契约 §1/§3：同时打开的 doc 上限 8，第 9 个即 fuel。
          if (docs.length >= maxOpenDocs) {
            replyError(
              id,
              'fuel',
              'doc.open: at most $maxOpenDocs documents may be open at once',
            );
            return;
          }
          final Document document;
          try {
            document = html_parser.parse(html);
          } catch (e) {
            replyError(id, 'abi', 'doc.open: parse failed: ${errorOf(e)}');
            return;
          }
          final docId = nextDocId++;
          docs[docId] = document;
          reply(id, <String, Object?>{'docId': docId});

        case 'extract':
          final docId = message['docId'];
          if (docId is! int) {
            replyError(id, 'abi', 'doc.extract: docId must be an integer');
            return;
          }
          final document = docs[docId];
          if (document == null) {
            // 契约 §3：doc.close 后再 extract 同 id → abi。
            replyError(id, 'abi', 'doc.extract: docId $docId is not open');
            return;
          }
          final request = message['request'];
          if (request is! Map) {
            replyError(id, 'abi', 'doc.extract: request must be an object');
            return;
          }
          try {
            reply(
              id,
              extractFromDocument(document, Map<String, dynamic>.from(request)),
            );
          } on DocWorkerException catch (e) {
            replyError(id, e.code, e.message);
          } on DocLimitException catch (e) {
            replyError(id, e.code, e.message);
          }

        case 'regex':
          final input = message['input'];
          final pattern = message['pattern'];
          final group = message['group'];
          final ignoreCase = message['ignoreCase'] == true;
          if (input is! String || pattern is! String || group is! int) {
            replyError(id, 'abi', 'doc.regex: invalid arguments');
            return;
          }
          try {
            final re = RegExp(
              pattern,
              dotAll: true,
              caseSensitive: !ignoreCase,
            );
            final match = re.firstMatch(input);
            String? value;
            if (match != null) {
              if (group == 0 || group > match.groupCount) {
                value = match.group(0);
              } else {
                value = match.group(group) ?? match.group(0);
              }
            }
            reply(id, <String, Object?>{'match': value});
          } catch (e) {
            replyError(id, 'abi', 'doc.regex: invalid pattern: $e');
          }

        case 'regexReplace':
          final input = message['input'];
          final pattern = message['pattern'];
          final replacement = message['replacement'];
          if (input is! String ||
              pattern is! String ||
              replacement is! String) {
            replyError(id, 'abi', 'doc.regexReplace: invalid arguments');
            return;
          }
          try {
            final re = RegExp(pattern, dotAll: true);
            reply(id, <String, Object?>{
              'result': input.replaceAll(re, replacement),
            });
          } catch (e) {
            replyError(id, 'abi', 'doc.regexReplace: invalid pattern: $e');
          }

        case 'balancedJson':
          final input = message['input'];
          final from = message['from'] ?? 0;
          final marker = message['marker'];
          final open = message['open'] ?? '{';
          final close = message['close'] ?? '}';
          final maxLength = message['maxLength'] ?? 262144;
          if (input is! String ||
              from is! int ||
              (marker != null && marker is! String) ||
              open is! String ||
              close is! String ||
              open.length != 1 ||
              close.length != 1 ||
              maxLength is! int ||
              maxLength <= 0) {
            replyError(id, 'abi', 'doc.balancedJson: invalid arguments');
            return;
          }
          reply(id, <String, Object?>{
            'match': balancedJsonSlice(
              input,
              from: from,
              marker: marker as String?,
              open: open.codeUnitAt(0),
              close: close.codeUnitAt(0),
              maxLength: maxLength,
            ),
          });

        case 'close':
          final docId = message['docId'];
          if (docId is! int) {
            replyError(id, 'abi', 'doc.close: docId must be an integer');
            return;
          }
          // 契约 §1：docId 不存在 → abi。
          if (docs.remove(docId) == null) {
            replyError(id, 'abi', 'doc.close: docId $docId is not open');
            return;
          }
          reply(id, <String, Object?>{'ok': true});

        case 'closeMany':
          final ids = message['ids'];
          if (ids is! List) {
            replyError(id, 'abi', 'doc.closeMany: ids must be a list');
            return;
          }
          for (final docId in ids) {
            if (docId is int) docs.remove(docId);
          }
          reply(id, <String, Object?>{'ok': true});

        case 'shutdown':
          docs.clear();
          reply(id, <String, Object?>{'ok': true});
          inbox.close();
          Isolate.exit();

        default:
          replyError(id, 'abi', 'unknown doc worker op: ${message['op']}');
      }
    } catch (e) {
      // 未预期异常不杀 Worker：回信封，让调用方拿到 code。
      replyError(id, 'abi', 'doc worker: ${errorOf(e)}');
    }
  });
}
