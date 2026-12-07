/// 声明式规则源（schema: 1）。
///
/// 最小可用范围（Step 4a）：
/// - `maccms:list` / `maccms:detail` 解析器
/// - `items` + `fields` 的 HTML 列表/详情提取（复用 DocWorker）
/// - `watch.direct` 直链返回
/// - `{page}` / `{keyword}` / `{id}` / `{url}` / `{base}` 模板
///
/// 尚未实现：`fallback` 多线路、`a || b` 选择器回退、`acceptIf`、正则提取。
/// 这些属于 Step 4b，超出本文件承诺的语法会在装载期报 [AbiError]。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import '../doc_worker.dart';
import '../exceptions.dart';
import '../http/grain_http_client.dart';
import '../source_provider.dart';
import '../stdlib/maccms.dart';

/// 可注入的传输函数（测试用）。参数依次为 url/method/headers/body。
typedef RuleRequestFn =
    Future<GrainHttpResponse> Function(
      String url,
      String method,
      Map<String, dynamic>? headers,
      String? body,
    );

class RuleSource implements SourceProvider {
  RuleSource._({
    required this.id,
    required this.name,
    required this.metadata,
    required Map<String, dynamic> rule,
    required Set<String> allowedHosts,
    RuleRequestFn? request,
  }) : _rule = rule,
       _client = request == null
           ? GrainHttpClient(allowedHosts: allowedHosts)
           : null {
    _request =
        request ??
        (url, method, headers, body) => _client!.request(
          url: url,
          method: method,
          headers: headers,
          body: body,
        );
  }

  /// 从 JSON 文本装载规则。schema 必须为 1。
  factory RuleSource.fromJsonText(String text, {RuleRequestFn? request}) {
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      throw AbiError('rule', 'invalid rule JSON: $e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw AbiError('rule', 'rule root must be a JSON object');
    }
    return RuleSource.fromMap(decoded, request: request);
  }

  /// 从已解码 Map 装载规则。
  factory RuleSource.fromMap(
    Map<String, dynamic> raw, {
    RuleRequestFn? request,
  }) {
    final rule = Map<String, dynamic>.from(raw);
    final schema = rule['schema'];
    if (schema != 1) {
      throw AbiError(
        'rule',
        'unsupported rule schema: $schema',
        detail: 'expected schema: 1',
      );
    }

    final id = _requireString(rule, 'id');
    final name = _optionalString(rule, 'name') ?? id;
    final base = _requireString(rule, 'base');
    final baseUri = Uri.tryParse(base);
    if (baseUri == null || !baseUri.hasScheme || baseUri.host.isEmpty) {
      throw AbiError(id, 'invalid rule base: $base');
    }

    for (final op in const ['list', 'search', 'detail']) {
      final spec = rule[op];
      if (spec != null && spec is! Map) {
        throw AbiError(id, '$op rule must be an object');
      }
      if (spec is Map) _validateSpec(id, op, spec);
    }
    final watch = rule['watch'];
    if (watch != null && watch is! Map) {
      throw AbiError(id, 'watch rule must be an object');
    }

    final hosts = <String>{baseUri.host};
    final permissions = rule['permissions'];
    if (permissions is Map && permissions['net'] is List) {
      for (final entry in permissions['net'] as List) {
        if (entry is! String) continue;
        final uri = Uri.tryParse(entry);
        if (uri != null && uri.host.isNotEmpty) hosts.add(uri.host);
      }
    }

    final metadata = jsonEncode({
      'name': name,
      'version': _optionalString(rule, 'version') ?? '',
      'type': _optionalString(rule, 'type') ?? '',
      'package': _optionalString(rule, 'package') ?? id,
      'webSite': base,
      'lang': _optionalString(rule, 'lang') ?? '',
      'nsfw': rule['nsfw'] == true,
    });

    return RuleSource._(
      id: id,
      name: name,
      metadata: metadata,
      rule: rule,
      allowedHosts: hosts,
      request: request,
    );
  }

  /// 从文件路径装载。
  static Future<RuleSource> load(String path, {RuleRequestFn? request}) async {
    final text = await File(path).readAsString();
    return RuleSource.fromJsonText(text, request: request);
  }

  final String id;
  final Map<String, dynamic> _rule;
  final GrainHttpClient? _client;
  late final RuleRequestFn _request;
  bool _disposed = false;

  @override
  final String name;

  @override
  final String metadata;

  String get base => _rule['base'] as String;

  @override
  Future<String> callLatest(int page, {Duration? timeout}) {
    return _runOp('list', {'page': '$page'}, timeout: timeout);
  }

  @override
  Future<String> callSearch(String keyword, {Duration? timeout}) {
    return _runOp('search', {'keyword': keyword}, timeout: timeout);
  }

  @override
  Future<String> callDetail(String url, {Duration? timeout}) {
    return _runOp('detail', {'id': url, 'url': url}, timeout: timeout);
  }

  @override
  Future<String> callWatch(String url, {Duration? timeout}) async {
    final spec = _rule['watch'];
    if (spec is! Map || spec['direct'] != true) {
      throw AbiError(id, 'watch is only supported with {"direct": true}');
    }
    final headers = <String, dynamic>{};
    final watchHeaders = spec['headers'];
    if (watchHeaders is Map) {
      watchHeaders.forEach((k, v) {
        if (v != null) {
          headers['$k'] = _expand('$v', {'url': url}, encode: false);
        }
      });
    }
    return jsonEncode({'url': url, if (headers.isNotEmpty) 'headers': headers});
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _client?.close();
  }

  // ---------------------------------------------------------------------------
  // 执行
  // ---------------------------------------------------------------------------

  Future<String> _runOp(
    String op,
    Map<String, String> vars, {
    Duration? timeout,
  }) async {
    final spec = _rule[op];
    if (spec is! Map) {
      throw AbiError(id, 'no $op rule');
    }
    final budget = timeout ?? const Duration(seconds: 30);
    try {
      return await _execute(
        op,
        Map<String, dynamic>.from(spec),
        vars,
      ).timeout(budget);
    } on TimeoutException {
      throw TimeoutError(id, 'rule $op timed out after ${budget.inSeconds}s');
    } on GrainException {
      rethrow;
    } on HostNotAllowedException catch (e) {
      throw PermissionError(id, 'host not allowed: ${e.host}');
    } on DocLimitException catch (e) {
      throw SandboxError(id, e.message);
    } on DocWorkerException catch (e) {
      switch (e.code) {
        case 'fuel':
          throw SandboxError(id, e.message);
        case 'timeout':
          throw TimeoutError(id, e.message);
        default:
          throw AbiError(id, e.message);
      }
    } on DioException catch (e) {
      throw CapabilityError(
        id,
        e.toString(),
        httpStatus: e.response?.statusCode,
      );
    } on FormatException catch (e) {
      throw PluginLogicError(id, 'invalid response: $e');
    }
  }

  Future<String> _execute(
    String op,
    Map<String, dynamic> spec,
    Map<String, String> vars,
  ) async {
    final url = _buildUrl(_requireSpecString(spec, 'url'), vars);
    final method = (spec['method'] as String? ?? 'GET').toUpperCase();
    final headers = _headersFor(spec, vars);
    final body = spec['body'] == null
        ? null
        : _expand('${spec['body']}', vars, encode: false);

    final response = await _request(url, method, headers, body);
    final parser = spec['parser'] as String?;

    if (parser == 'maccms:list') {
      return jsonEncode(Maccms.listFromBody(response.body));
    }
    if (parser == 'maccms:detail') {
      return jsonEncode(
        Maccms.detailFromBody(response.body, fallbackId: vars['id'] ?? ''),
      );
    }

    final isHtmlDetail =
        op == 'detail' && (spec['title'] != null || spec['episodes'] != null);
    if (spec['items'] != null || isHtmlDetail) {
      if (op == 'detail') {
        return jsonEncode(await _extractHtmlDetail(spec, response.body, url));
      }
      final rows = await _extractHtmlRows(spec, response.body, url);
      return jsonEncode(rows);
    }

    throw AbiError(
      id,
      '$op rule needs a supported parser or items selector',
      detail: 'parser=$parser',
    );
  }

  Map<String, dynamic> _headersFor(
    Map<String, dynamic> spec,
    Map<String, String> vars,
  ) {
    final out = <String, dynamic>{};
    for (final source in [_rule['headers'], spec['headers']]) {
      if (source is! Map) continue;
      source.forEach((k, v) {
        if (v != null) out['$k'] = _expand('$v', vars, encode: false);
      });
    }
    return out;
  }

  Future<List<dynamic>> _extractHtmlRows(
    Map<String, dynamic> spec,
    String html,
    String baseUrl,
  ) async {
    final docId = await DocWorker.instance.open(html);
    try {
      final result = await DocWorker.instance.extract(docId, {
        'items': spec['items'],
        'fields': spec['fields'] ?? const <String, dynamic>{},
        if (spec['limit'] != null) 'limit': spec['limit'],
        if (spec['skip'] != null) 'skip': spec['skip'],
        'baseUrl': baseUrl,
      });
      return (result['rows'] as List?) ?? const [];
    } finally {
      await DocWorker.instance.close(docId);
    }
  }

  Future<Map<String, dynamic>> _extractHtmlDetail(
    Map<String, dynamic> spec,
    String html,
    String baseUrl,
  ) async {
    final docId = await DocWorker.instance.open(html);
    try {
      final singleFields = <String, dynamic>{};
      for (final key in const ['title', 'cover', 'description']) {
        final field = spec[key];
        if (field != null) singleFields[key] = field;
      }
      final result = await DocWorker.instance.extract(docId, {
        'items': spec['container'] ?? 'html',
        'fields': singleFields,
        'baseUrl': baseUrl,
        'limit': 1,
      });
      final rows = (result['rows'] as List?) ?? const [];
      final out = <String, dynamic>{
        'title': '',
        'cover': '',
        'description': '',
        if (rows.isNotEmpty && rows.first is Map)
          ...Map<String, dynamic>.from(rows.first as Map),
      };

      final episodesSpec = spec['episodes'];
      if (episodesSpec is Map) {
        final episodes = await DocWorker.instance.extract(docId, {
          'items': episodesSpec['items'],
          'fields': episodesSpec['fields'] ?? const <String, dynamic>{},
          if (episodesSpec['limit'] != null) 'limit': episodesSpec['limit'],
          'baseUrl': baseUrl,
        });
        out['episodes'] = (episodes['rows'] as List?) ?? const [];
      } else {
        out['episodes'] = const [];
      }
      return out;
    } finally {
      await DocWorker.instance.close(docId);
    }
  }

  // ---------------------------------------------------------------------------
  // 模板与校验
  // ---------------------------------------------------------------------------

  String _buildUrl(String template, Map<String, String> vars) {
    final expanded = _expand(template, vars);
    if (expanded.startsWith('http://') || expanded.startsWith('https://')) {
      return expanded;
    }
    final root = base.endsWith('/') ? base : '$base/';
    return Uri.parse(root).resolve(expanded).toString();
  }

  String _expand(String input, Map<String, String> vars, {bool encode = true}) {
    var out = input.replaceAll('{base}', base);
    for (final entry in vars.entries) {
      final value = encode ? Uri.encodeComponent(entry.value) : entry.value;
      out = out.replaceAll('{${entry.key}}', value);
    }
    return out;
  }

  static void _validateSpec(String id, String op, Map spec) {
    final parser = spec['parser'];
    if (parser != null &&
        parser != 'maccms:list' &&
        parser != 'maccms:detail') {
      throw AbiError(id, 'unsupported $op parser: $parser');
    }
    final isHtmlDetail =
        op == 'detail' && (spec['title'] != null || spec['episodes'] != null);
    if (parser == null && spec['items'] == null && !isHtmlDetail) {
      throw AbiError(id, '$op rule needs parser or items');
    }
    if (spec['url'] is! String || (spec['url'] as String).isEmpty) {
      throw AbiError(id, '$op rule is missing url');
    }
  }

  static String _requireString(Map<String, dynamic> rule, String key) {
    final value = rule[key];
    if (value is! String || value.isEmpty) {
      throw AbiError('rule', 'rule.$key must be a non-empty string');
    }
    return value;
  }

  static String? _optionalString(Map<String, dynamic> rule, String key) {
    final value = rule[key];
    return value is String ? value : null;
  }

  static String _requireSpecString(Map<String, dynamic> spec, String key) {
    final value = spec[key];
    if (value is! String || value.isEmpty) {
      throw AbiError('rule', 'rule operation.$key is required');
    }
    return value;
  }
}
