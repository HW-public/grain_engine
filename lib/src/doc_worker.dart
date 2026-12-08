/// 文档句柄 Worker（架构 D2）：HTML 解析与选择器提取全部在独立 isolate 执行，
/// 主 isolate 只做消息代理，不碰 DOM。
///
/// 契约见 `docs/m1-contract.md`：`doc.open` / `doc.extract` / `doc.close`，
/// 请求/响应形状 §2，选择器约束 §4，Dart API §5。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:html/dom.dart';

import 'doc_worker_isolate.dart';

/// 单页 HTML 上限（UTF-8 字节，契约 §1：超过即 `fuel`）。
const int maxDocBytes = 2 * 1024 * 1024;

/// Worker 内同时打开的文档上限（契约 §1/§3：第 9 个即 `fuel`）。
const int maxOpenDocs = 8;

/// 单次 `open`/`extract` 硬超时（契约 §5：超时 kill Worker）。
const Duration docWorkerTimeout = Duration(seconds: 5);

/// `extract` 的默认行数。
const int defaultRowLimit = 100;

/// `extract` 的行数上限（契约 §2）。
const int maxRowLimit = 500;

/// Worker 侧拒绝/失败的异常基类；[code] 与契约 §1 的错误码一致。
class DocWorkerException implements Exception {
  DocWorkerException(this.code, this.message);

  /// 错误码：`abi` / `fuel` / `timeout`。
  final String code;

  /// 人类可读的错误消息。
  final String message;

  @override
  String toString() => 'DocWorkerException($code): $message';
}

/// 资源上限（页面超 2 MB 或文档数超 8），[code] 固定为 `fuel`。
///
/// 注意：刻意**不**继承 [DocWorkerException]——宿主侧按信封分发时先捕获基类、
/// 再单独捕获本类（见 `host_runtime.dart`），并列层级保证两个分支都可达。
class DocLimitException implements Exception {
  DocLimitException(this.message);

  /// 固定为 `fuel`（契约 §1）。
  final String code = 'fuel';

  /// 人类可读的错误消息。
  final String message;

  @override
  String toString() => 'DocLimitException(fuel): $message';
}

/// 硬超时（Worker 已被 kill，下次调用惰性重建），[code] 固定为 `timeout`。
class DocTimeoutException extends DocWorkerException {
  DocTimeoutException(String message) : super('timeout', message);
}

/// 单例：一个常驻 Worker isolate，持有所有已解析文档。
abstract class DocWorker {
  /// 全局单例；首次调用才 spawn isolate。
  static final DocWorker instance = _DocWorkerIsolateHost();

  /// 解析 [html]，返回 docId。超过 [maxDocBytes] 抛 [DocLimitException]。
  Future<int> open(String html);

  /// 在 [docId] 上执行提取。请求/响应形状见契约 §2。
  Future<Map<String, dynamic>> extract(int docId, Map<String, dynamic> request);

  /// 在 Worker 内执行一次正则匹配，返回指定分组；无匹配返回 null。
  ///
  /// 用于规则 `watch.extract`，避免灾难性回溯卡在主 isolate；
  /// 超时沿用 5 s 并 kill/rebuild Worker。
  Future<String?> regex(
    String input,
    String pattern, {
    int group = 1,
    bool ignoreCase = false,
  });

  /// 在 Worker 内执行正则替换（替换串支持 `$1` 分组引用），返回替换后文本。
  ///
  /// 用于规则 `watch.fallback.replace`；与 [regex] 同理不在主 isolate 跑。
  Future<String> regexReplace(String input, String pattern, String replacement);

  /// 在 Worker 内扫描并返回第一个括号平衡的 JSON 片段（含首尾括号）。
  ///
  /// 用于规则 `watch.extract` 的 `balancedJson` 步骤：JSON 字符串值里出现
  /// 未转义的 `{` / `}` 时，`regex` 的 `\{.*?\}` 会提前截断；这里按深度配对，
  /// 并跳过 JSON 字符串字面量（含 `\"` 转义）。扫描在 Worker isolate 执行，
  /// 主 isolate 不碰大文本。
  ///
  /// - [from]：起始下标（含，允许负值，按 0 处理）。
  /// - [marker]：可选定位串；非空时**优先于** [from]，从它首次出现之后开始
  ///   找 [open]。规则引擎可直接传 `player_aaaa=` 之类的标记，无需先切前缀。
  /// - [open] / [close]：单字符括号，默认 `{` / `}`。
  /// - [maxLength]：结果长度上限（含括号）；超出返回 null。
  ///
  /// 找不到平衡片段时返回 null。
  Future<String?> balancedJson(
    String input, {
    int from = 0,
    String? marker,
    String open = '{',
    String close = '}',
    int maxLength = 262144,
  });

  /// 释放文档。
  Future<void> close(int docId);

  /// 释放某个插件实例打开过的全部文档（`GrainPlugin.dispose()` 调用）。
  Future<void> releasePluginDocs(Set<int> ids);

  /// 关闭 Worker（测试/退出用）。
  Future<void> shutdown();
}

/// 在 [root] 上执行一次提取（纯函数，便于不启 isolate 的单测）。
///
/// 形状校验、选择器白名单、字段取值全部在这里；任何协议违例抛
/// [DocWorkerException]（`code:"abi"`）。
Map<String, dynamic> extractFromDocument(
  Document root,
  Map<String, dynamic> request,
) {
  final items = request['items'];
  if (items is! String || items.isEmpty) {
    throw DocWorkerException(
      'abi',
      'request.items must be a non-empty CSS selector',
    );
  }
  _validateSelector(items, 'request.items');

  final rawFields = request['fields'];
  if (rawFields is! Map) {
    throw DocWorkerException('abi', 'request.fields must be an object');
  }
  final fields = <String, List<_FieldRule>>{};
  for (final entry in rawFields.entries) {
    final name = entry.key;
    if (name is! String || name.isEmpty) {
      throw DocWorkerException(
        'abi',
        'request.fields keys must be non-empty strings',
      );
    }
    fields[name] = _FieldRule.parseAll(name, entry.value);
  }

  final skip = _intOption(request, 'skip', 0);
  if (skip < 0) {
    throw DocWorkerException('abi', 'request.skip must not be negative');
  }
  final limit = _intOption(
    request,
    'limit',
    defaultRowLimit,
  ).clamp(0, maxRowLimit);

  final rawBaseUrl = request['baseUrl'];
  if (rawBaseUrl != null && rawBaseUrl is! String) {
    throw DocWorkerException('abi', 'request.baseUrl must be a string');
  }
  Uri? base;
  if (rawBaseUrl is String && rawBaseUrl.isNotEmpty) {
    base = Uri.tryParse(rawBaseUrl);
    if (base == null) {
      throw DocWorkerException('abi', 'request.baseUrl is not a valid URI');
    }
  }

  final List<Element> rows;
  try {
    rows = root.querySelectorAll(items);
  } catch (e) {
    throw DocWorkerException('abi', 'request.items failed to match: $e');
  }

  final matched = <Map<String, dynamic>>[];
  var skipped = 0;
  for (final row in rows) {
    final values = <String, dynamic>{};
    for (final field in fields.entries) {
      final value = _extractField(row, field.value, base);
      if (value != null && value.isNotEmpty) {
        values[field.key] = value;
      }
    }
    // 契约 §2：只返回至少一个字段非空的行；skip/limit 在过滤后生效。
    if (values.isEmpty) continue;
    if (skipped < skip) {
      skipped++;
      continue;
    }
    matched.add(values);
    if (matched.length >= limit) break;
  }
  return <String, dynamic>{'rows': matched};
}

/// 校验一条 CSS 选择器；不支持/语法错时抛 [DocWorkerException]（`abi`）。
///
/// 规则源装载期用它做静态校验，让「选择器用错」在装载时报错，而不是等第一次
/// 请求才暴露。[context] 用于错误消息定位（如 `list.fields.title.sel`）。
void validateSelector(String selector, String context) =>
    _validateSelector(selector, context);

/// 契约 §4：装载期/调用期中央静态校验。
///
/// 不维护「不支持伪类」黑名单——那会随 `package:html` 升级漂移，漏一个就
/// 变成裸 `UnimplementedError` 穿透。改为让库自己回答：在探针文档上试跑
/// 一次，库抛 `UnimplementedError`/`FormatException` 就说明它不支持这个
/// 选择器，转成 `abi` 信封。库支持哪些伪类由库版本决定，探测永远与之一致。
///
/// 探针文档必须**含元素**：`querySelectorAll` 只在匹配到元素时才 visit
/// 伪类（空 `Document()` 直接返回空集，什么都不会触发）。
///
/// 唯一的静态特例是 `:nth-child()`：它**不抛异常但算错**（用 `parent.nodes`
/// 含文本节点计数，`(1)` 命中第 2 个元素、`(2n)` 抛错、`(even)` 恒空），试跑
/// 探测发现不了，只能按语法拦。
void _validateSelector(String selector, String context) {
  final lower = selector.toLowerCase();
  if (lower.contains(':nth-child(')) {
    throw DocWorkerException(
      'abi',
      '$context: :nth-child() is unreliable in package:html; '
          'use skip/limit or the field array index instead',
    );
  }
  try {
    _selectorProbeRoot.querySelectorAll(selector);
  } on UnimplementedError catch (e) {
    throw DocWorkerException('abi', '$context: $e');
  } on FormatException catch (e) {
    throw DocWorkerException('abi', '$context: invalid selector: $e');
  }
}

/// 试跑用探针文档（只构造一次；`querySelectorAll` 不修改它）。
///
/// 常见标签各有一个实例，保证类型/后代选择器能命中元素、走到伪类 visit。
final Document _selectorProbeRoot = () {
  final doc = Document();
  final body = Element.tag('body');
  doc.append(body);
  for (final tag in const ['div', 'span', 'a', 'li', 'p', 'td', 'img']) {
    body.append(Element.tag(tag));
  }
  return doc;
}();

int _intOption(Map<String, dynamic> request, String key, int fallback) {
  final value = request[key];
  if (value == null) return fallback;
  if (value is! int) {
    throw DocWorkerException('abi', 'request.$key must be an integer');
  }
  return value;
}

bool _boolFlag(Map<dynamic, dynamic> rule, String key, String name) {
  final value = rule[key];
  if (value == null) return false;
  if (value is! bool) {
    throw DocWorkerException('abi', 'fields.$name.$key must be a boolean');
  }
  return value;
}

/// 单字段取值规则（契约 §2 的 `fields.<name>`）。
class _FieldRule {
  const _FieldRule({
    required this.name,
    required this.sel,
    required this.attr,
    required this.html,
    required this.absolute,
    required this.trim,
  });

  /// 解析 `fields.<name>`：单个对象，或对象数组（`||` 回退，按序取第一个
  /// 非空值）。数组必须非空，元素逐个走 [parse] 校验。
  static List<_FieldRule> parseAll(String name, Object? raw) {
    if (raw is List) {
      if (raw.isEmpty) {
        throw DocWorkerException(
          'abi',
          'fields.$name fallback list must not be empty',
        );
      }
      return [for (final entry in raw) _FieldRule.parse(name, entry)];
    }
    return [_FieldRule.parse(name, raw)];
  }

  factory _FieldRule.parse(String name, Object? raw) {
    if (raw is! Map) {
      throw DocWorkerException('abi', 'fields.$name must be an object');
    }
    final rawSel = raw['sel'];
    if (rawSel != null && rawSel is! String) {
      throw DocWorkerException('abi', 'fields.$name.sel must be a string');
    }
    final sel = (rawSel as String?)?.trim() ?? '';
    if (sel.isNotEmpty) _validateSelector(sel, 'fields.$name.sel');

    final rawAttr = raw['attr'];
    if (rawAttr != null && rawAttr is! String) {
      throw DocWorkerException('abi', 'fields.$name.attr must be a string');
    }
    if (rawAttr is String && rawAttr.isEmpty) {
      throw DocWorkerException('abi', 'fields.$name.attr must not be empty');
    }

    final text = _boolFlag(raw, 'text', name);
    final html = _boolFlag(raw, 'html', name);
    final absolute = _boolFlag(raw, 'absolute', name);
    final trim = _boolFlag(raw, 'trim', name);
    // `first` 仅为可读性：默认就是取第一个匹配（契约 §2）。
    _boolFlag(raw, 'first', name);

    final modes = (rawAttr != null ? 1 : 0) + (text ? 1 : 0) + (html ? 1 : 0);
    if (modes > 1) {
      throw DocWorkerException(
        'abi',
        'fields.$name: text/attr/html are mutually exclusive',
      );
    }

    return _FieldRule(
      name: name,
      sel: sel,
      attr: rawAttr as String?,
      html: html,
      absolute: absolute,
      trim: trim,
    );
  }

  final String name;
  final String sel;
  final String? attr;
  final bool html;
  final bool absolute;
  final bool trim;
}

/// 取一个字段的值；按序尝试回退规则，全部取不到返回 null（调用方不写空键）。
String? _extractField(Element row, List<_FieldRule> rules, Uri? base) {
  for (final rule in rules) {
    final value = _extractFieldOne(row, rule, base);
    if (value != null && value.isNotEmpty) return value;
  }
  return null;
}

/// 单条规则的取值；取不到返回 null。
String? _extractFieldOne(Element row, _FieldRule rule, Uri? base) {
  var node = row;
  if (rule.sel.isNotEmpty) {
    final Element? found;
    try {
      found = row.querySelector(rule.sel);
    } catch (e) {
      throw DocWorkerException('abi', 'fields.${rule.name}.sel failed: $e');
    }
    if (found == null) return null;
    node = found;
  }

  String value;
  if (rule.attr != null) {
    final attribute = _attributeValue(node, rule.attr!);
    if (attribute == null) return null;
    value = attribute;
  } else if (rule.html) {
    value = node.innerHtml;
  } else {
    // 契约 §2：text 默认已 trim。
    value = node.text.trim();
  }

  if (rule.trim) value = value.trim();
  if (rule.absolute && base != null && value.isNotEmpty) {
    try {
      value = base.resolve(value).toString();
    } catch (_) {
      // 解析失败（畸形 URL）时保留原值，由调用方判空/判合法。
    }
  }
  return value;
}

/// 属性查找：普通属性键是 String，命名空间属性（xlink 等）是 [AttributeName]。
String? _attributeValue(Element element, String name) {
  final direct = element.attributes[name];
  if (direct != null) return direct;
  for (final entry in element.attributes.entries) {
    final key = entry.key;
    if (key is AttributeName && key.name == name) return entry.value;
  }
  return null;
}

/// 主 isolate 侧 Worker 代理：SendPort/ReceivePort + 请求号 → Completer。
class _DocWorkerIsolateHost implements DocWorker {
  Isolate? _isolate;
  SendPort? _toWorker;
  ReceivePort? _inbox;
  ReceivePort? _events;
  Future<SendPort>? _starting;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  int _nextRequestId = 1;

  /// 下一个 docId 起始值。Worker 被 kill 后重建时从此继续，保证 docId 不复用。
  int _nextDocId = 1;

  @override
  Future<int> open(String html) async {
    final byteLen = utf8.encode(html).length;
    if (byteLen > maxDocBytes) {
      throw DocLimitException(
        'document is $byteLen bytes, exceeds the $maxDocBytes byte limit',
      );
    }
    final result = await _request({
      'op': 'open',
      'html': html,
      'bytes': byteLen,
    });
    final docId = result['docId'];
    if (docId is! int) {
      throw DocWorkerException('abi', 'doc worker returned no docId');
    }
    if (docId >= _nextDocId) _nextDocId = docId + 1;
    return docId;
  }

  @override
  Future<Map<String, dynamic>> extract(
    int docId,
    Map<String, dynamic> request,
  ) => _request({'op': 'extract', 'docId': docId, 'request': request});

  @override
  Future<String?> regex(
    String input,
    String pattern, {
    int group = 1,
    bool ignoreCase = false,
  }) async {
    final result = await _request({
      'op': 'regex',
      'input': input,
      'pattern': pattern,
      'group': group,
      'ignoreCase': ignoreCase,
    });
    final match = result['match'];
    return match is String ? match : null;
  }

  @override
  Future<String> regexReplace(
    String input,
    String pattern,
    String replacement,
  ) async {
    final result = await _request({
      'op': 'regexReplace',
      'input': input,
      'pattern': pattern,
      'replacement': replacement,
    });
    final out = result['result'];
    if (out is! String) {
      throw DocWorkerException('abi', 'doc worker returned no replace result');
    }
    return out;
  }

  @override
  Future<String?> balancedJson(
    String input, {
    int from = 0,
    String? marker,
    String open = '{',
    String close = '}',
    int maxLength = 262144,
  }) async {
    final result = await _request({
      'op': 'balancedJson',
      'input': input,
      'from': from,
      if (marker != null) 'marker': marker,
      'open': open,
      'close': close,
      'maxLength': maxLength,
    });
    final match = result['match'];
    return match is String ? match : null;
  }

  @override
  Future<void> close(int docId) async {
    await _request({'op': 'close', 'docId': docId});
  }

  @override
  Future<void> releasePluginDocs(Set<int> ids) async {
    // Worker 没起过 / 已被超时 kill：文档自然已不在，无需重建 isolate。
    if (ids.isEmpty || _isolate == null) return;
    await _request({'op': 'closeMany', 'ids': ids.toList(growable: false)});
  }

  @override
  Future<void> shutdown() async {
    if (_toWorker == null) {
      _reset();
      return;
    }
    try {
      await _request({'op': 'shutdown'});
    } catch (_) {
      // 收尾阶段失败不重要：下面 kill 兜底。
    } finally {
      if (_isolate != null) {
        _abort(DocWorkerException('abi', 'doc worker shut down'));
      }
    }
  }

  /// 发送一次请求，5 s 内无响应 → kill isolate、标记死亡、抛超时。
  Future<Map<String, dynamic>> _request(Map<String, Object?> message) async {
    final port = await _ensureStarted();
    final id = _nextRequestId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    final timer = Timer(docWorkerTimeout, () {
      if (_pending.remove(id) == null) return;
      final error = DocTimeoutException(
        'doc worker request timed out after ${docWorkerTimeout.inSeconds}s',
      );
      completer.completeError(error);
      _abort(error);
    });
    try {
      port.send(<String, Object?>{'id': id, ...message});
    } catch (e) {
      timer.cancel();
      _pending.remove(id);
      throw DocWorkerException('abi', 'failed to reach doc worker: $e');
    }
    try {
      return await completer.future;
    } finally {
      timer.cancel();
      _pending.remove(id);
    }
  }

  Future<SendPort> _ensureStarted() {
    final port = _toWorker;
    if (port != null) return Future.value(port);
    return _starting ??= _doStart().whenComplete(() => _starting = null);
  }

  Future<SendPort> _doStart() async {
    final inbox = ReceivePort();
    final events = ReceivePort();
    _inbox = inbox;
    _events = events;
    final ready = Completer<SendPort>();

    inbox.listen((Object? message) {
      if (message is Map && message['type'] == 'ready') {
        final port = message['port'];
        if (port is SendPort && !ready.isCompleted) ready.complete(port);
        return;
      }
      _dispatch(message);
    });

    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        docWorkerMain,
        (inbox.sendPort, _nextDocId),
        debugName: 'grain-doc-worker',
        errorsAreFatal: true,
      );
    } catch (e) {
      _reset();
      throw DocWorkerException('abi', 'failed to spawn doc worker: $e');
    }
    _isolate = isolate;
    isolate.addErrorListener(events.sendPort);
    isolate.addOnExitListener(events.sendPort);
    events.listen((Object? message) {
      if (!identical(_isolate, isolate)) return; // 已主动 kill/关闭
      final detail = message is List && message.isNotEmpty
          ? '${message.first}'
          : 'exited unexpectedly';
      _failPending(DocWorkerException('abi', 'doc worker crashed or $detail'));
      _reset();
    });

    try {
      final port = await ready.future.timeout(docWorkerTimeout);
      _toWorker = port;
      return port;
    } on TimeoutException {
      final error = DocTimeoutException(
        'doc worker did not become ready within ${docWorkerTimeout.inSeconds}s',
      );
      _abort(error);
      throw error;
    }
  }

  void _dispatch(Object? message) {
    if (message is! Map) return;
    final id = message['id'];
    if (id is! int) return;
    final completer = _pending.remove(id);
    if (completer == null || completer.isCompleted) return;
    if (message['ok'] == true) {
      final result = message['result'];
      completer.complete(
        result is Map ? Map<String, dynamic>.from(result) : <String, dynamic>{},
      );
      return;
    }
    final code = message['code'] is String ? message['code'] as String : 'abi';
    final text = message['message'] is String
        ? message['message'] as String
        : 'doc worker error';
    completer.completeError(
      code == 'fuel' ? DocLimitException(text) : DocWorkerException(code, text),
    );
  }

  void _failPending(Exception error) {
    final pending = _pending.values.toList(growable: false);
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) completer.completeError(error);
    }
  }

  void _reset() {
    _inbox?.close();
    _inbox = null;
    _events?.close();
    _events = null;
    _isolate = null;
    _toWorker = null;
  }

  /// kill 当前 Worker 并让所有在途请求失败；下次调用惰性重建。
  void _abort(Exception error) {
    final isolate = _isolate;
    _reset();
    isolate?.kill(priority: Isolate.immediate);
    _failPending(error);
  }
}
