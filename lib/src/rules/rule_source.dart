/// 声明式规则源（schema: 1）。
///
/// 当前支持（Step 4a + 4b）：
/// - `maccms:list` / `maccms:detail` 解析器
/// - `items` + `fields` 的 HTML 列表/详情提取（复用 DocWorker），字段支持
///   `||` 回退（数组形式，按序取第一个非空值）
/// - `watch.direct` 直链返回
/// - `watch` 提取管线：`url` + `extract`（regex/json 步骤，正则全在 Worker
///   isolate 执行）+ `acceptIf` + `fallback` 多线路（`{n}` 展开）
/// - `{page}` / `{keyword}` / `{id}` / `{url}` / `{base}` 模板
///
/// 尚未实现：`permissions.net` 通配符、规则热更新。超出本文件承诺的语法会在
/// 装载期报 [AbiError]，不会静默忽略。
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
    required Set<AllowedOrigin> allowedOrigins,
    RuleRequestFn? request,
  }) : _rule = rule,
       _client = request == null
           ? GrainHttpClient(allowedOrigins: allowedOrigins)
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
    if (watch is Map) _validateWatch(id, watch);

    // base 的 host 按裸 host 放行（任意 scheme/端口，兼容旧行为）；
    // permissions.net 条目带 scheme 的解析为三元组，裸 host 原样放行，
    // 无效条目跳过。
    final origins = <AllowedOrigin>{AllowedOrigin.host(baseUri.host)};
    final permissions = rule['permissions'];
    if (permissions is Map && permissions['net'] is List) {
      for (final entry in permissions['net'] as List) {
        if (entry is! String) continue;
        if (entry.contains('://')) {
          final origin = AllowedOrigin.tryParse(entry);
          if (origin != null) origins.add(origin);
        } else {
          final host = entry.trim();
          if (host.isNotEmpty && !host.contains('/')) {
            origins.add(AllowedOrigin.host(host));
          }
        }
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
      allowedOrigins: origins,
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
  Future<String> callWatch(String url, {Duration? timeout}) {
    final raw = _rule['watch'];
    if (raw is! Map) {
      throw AbiError(id, 'no watch rule');
    }
    final spec = Map<String, dynamic>.from(raw);
    final budget = timeout ?? const Duration(seconds: 60);
    return _guardErrors(() async {
      try {
        if (spec['url'] is String && spec['extract'] is List) {
          return await _executeWatch(spec, url).timeout(budget);
        }
        if (spec['direct'] == true) {
          return _directWatch(spec, url);
        }
        throw AbiError(
          id,
          'watch needs {"direct": true} or url+extract pipeline',
        );
      } on TimeoutException {
        throw TimeoutError(
          id,
          'rule watch timed out after ${budget.inSeconds}s',
        );
      }
    });
  }

  String _directWatch(Map<String, dynamic> spec, String url) {
    return jsonEncode({
      'url': url,
      if (_watchHeaders(spec, url).isNotEmpty)
        'headers': _watchHeaders(spec, url),
    });
  }

  Map<String, dynamic> _watchHeaders(Map<String, dynamic> spec, String url) {
    final headers = <String, dynamic>{};
    final watchHeaders = spec['headers'];
    if (watchHeaders is Map) {
      watchHeaders.forEach((k, v) {
        if (v != null) {
          headers['$k'] = _expand('$v', {'url': url}, encode: false);
        }
      });
    }
    return headers;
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
    return _guardErrors(() async {
      try {
        return await _execute(
          op,
          Map<String, dynamic>.from(spec),
          vars,
        ).timeout(budget);
      } on TimeoutException {
        throw TimeoutError(id, 'rule $op timed out after ${budget.inSeconds}s');
      }
    });
  }

  /// 统一把底层异常映射为 grain_engine 类型化异常。
  Future<T> _guardErrors<T>(Future<T> Function() body) async {
    try {
      return await body();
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
  // watch 管线（Step 4b）
  // ---------------------------------------------------------------------------

  /// 多候选（fallback 展开）× 提取管线 × acceptIf，第一个被接受的候选胜出。
  Future<String> _executeWatch(Map<String, dynamic> spec, String url) async {
    final candidates = await _watchCandidates(spec, url);
    Object? lastError;
    for (final candidate in candidates) {
      final String? extracted;
      try {
        extracted = await _watchAttempt(spec, candidate);
      } on Exception catch (e) {
        // 单候选失败（网络错/解析错）不终止，尝试下一线路。
        lastError = e;
        continue;
      }
      if (extracted == null || extracted.isEmpty) continue;
      if (!await _watchAccepted(spec, extracted)) continue;
      return jsonEncode(_watchResult(spec, candidate, extracted));
    }
    throw PluginLogicError(
      id,
      'watch: no candidate produced an accepted url'
      '${lastError != null ? ' (last error: $lastError)' : ''}',
    );
  }

  /// 展开候选 URL：无 fallback 时只有原 URL；有 fallback 时先试原始 URL，
  /// 再按 range × replace 生成线路候选（replace 的正则替换在 Worker 内执行）。
  Future<List<String>> _watchCandidates(
    Map<String, dynamic> spec,
    String url,
  ) async {
    final fallback = spec['fallback'];
    if (fallback is! Map) return [url];

    var start = 1;
    var end = 1;
    final range = fallback['range'];
    if (range is List && range.length == 2) {
      start = range[0] as int;
      end = range[1] as int;
    }
    final replaces = (fallback['replace'] as List).cast<Map<String, dynamic>>();

    final out = <String>[url];
    for (var n = start; n <= end; n++) {
      var mutated = url;
      for (final entry in replaces) {
        final replacement = (entry['with'] as String).replaceAll('{n}', '$n');
        mutated = await DocWorker.instance.regexReplace(
          mutated,
          entry['pattern'] as String,
          replacement,
        );
      }
      out.add(mutated);
    }
    // 原 URL 通常等于某个 range 候选（或 replace 未命中时全部相同），
    // 去重保序：原 URL 永远排第一。
    return out.toSet().toList(growable: false);
  }

  /// 单候选：请求 → extract 管线。管线任一步无结果返回 null。
  Future<String?> _watchAttempt(
    Map<String, dynamic> spec,
    String candidate,
  ) async {
    final vars = {'url': candidate};
    final requestUrl = _buildUrl(
      _requireSpecString(spec, 'url'),
      vars,
      encode: false,
    );
    final method = (spec['method'] as String? ?? 'GET').toUpperCase();
    final response = await _request(
      requestUrl,
      method,
      _headersFor(spec, vars),
      null,
    );

    var value = response.body;
    for (final step in spec['extract'] as List) {
      final next = await _watchStep(step, value);
      if (next == null || next.isEmpty) return null;
      value = next;
    }
    return value;
  }

  Future<String?> _watchStep(Object? step, String input) async {
    final map = step as Map<String, dynamic>;
    switch (map['type']) {
      case 'regex':
        return DocWorker.instance.regex(
          input,
          map['pattern'] as String,
          group: map['group'] is int ? map['group'] as int : 1,
          ignoreCase: map['ignoreCase'] == true,
        );
      case 'json':
        final Object? decoded;
        try {
          decoded = jsonDecode(input);
        } on FormatException {
          return null;
        }
        final value = _jsonPath(decoded, map['path'] as String);
        if (value == null) return null;
        return value is String ? value : jsonEncode(value);
      default:
        throw AbiError(id, 'unsupported watch.extract step: ${map['type']}');
    }
  }

  /// `$.a.b[0].c` 形式的受限 JSON 路径；走不通返回 null。
  static Object? _jsonPath(Object? root, String path) {
    if (!path.startsWith(r'$')) return null;
    var rest = path.substring(1);
    Object? current = root;
    while (rest.isNotEmpty) {
      if (rest.startsWith('.')) {
        rest = rest.substring(1);
        final stop = rest.indexOf(RegExp(r'[.\[]'));
        final key = stop < 0 ? rest : rest.substring(0, stop);
        rest = stop < 0 ? '' : rest.substring(stop);
        if (key.isEmpty || current is! Map) return null;
        current = current[key];
      } else if (rest.startsWith('[')) {
        final stop = rest.indexOf(']');
        if (stop < 0) return null;
        final index = int.tryParse(rest.substring(1, stop));
        rest = rest.substring(stop + 1);
        if (index == null || current is! List) return null;
        if (index < 0 || index >= current.length) return null;
        current = current[index];
      } else {
        return null;
      }
    }
    return current;
  }

  /// `acceptIf`：字符串 `"url =~ <regex>"`，或对象
  /// `{"pattern": "<regex>", "ignoreCase": true}`；省略即接受。
  /// 匹配在 Worker 内执行。
  Future<bool> _watchAccepted(Map<String, dynamic> spec, String value) async {
    final acceptIf = spec['acceptIf'];
    if (acceptIf == null) return true;
    final String pattern;
    final bool ignoreCase;
    if (acceptIf is Map) {
      pattern = acceptIf['pattern'] as String;
      ignoreCase = acceptIf['ignoreCase'] == true;
    } else {
      pattern = (acceptIf as String)
          .substring(acceptIf.indexOf('=~') + 2)
          .trim();
      ignoreCase = false;
    }
    return await DocWorker.instance.regex(
          value,
          pattern,
          group: 0,
          ignoreCase: ignoreCase,
        ) !=
        null;
  }

  /// 组装 watch 结果：`"$"` = 管线产出；其余字符串按 `{url}`/`{base}` 展开。
  Map<String, dynamic> _watchResult(
    Map<String, dynamic> spec,
    String candidate,
    String value,
  ) {
    final out = <String, dynamic>{};
    final raw = spec['result'];
    if (raw is Map) {
      raw.forEach((k, v) {
        if (v is String) {
          out['$k'] = v == r'$'
              ? value
              : _expand(v, {'url': candidate}, encode: false);
        } else if (v is Map) {
          out['$k'] = {
            for (final e in v.entries)
              '${e.key}': _expand('${e.value}', {
                'url': candidate,
              }, encode: false),
          };
        }
      });
    }
    out.putIfAbsent('url', () => value);
    return out;
  }

  // ---------------------------------------------------------------------------
  // 模板与校验
  // ---------------------------------------------------------------------------

  String _buildUrl(
    String template,
    Map<String, String> vars, {
    bool encode = true,
  }) {
    final expanded = _expand(template, vars, encode: encode);
    if (expanded.startsWith('http://') || expanded.startsWith('https://')) {
      return expanded;
    }
    final root = base.endsWith('/') ? base : '$base/';
    return Uri.parse(root).resolve(expanded).toString();
  }

  String _expand(String input, Map<String, String> vars, {bool encode = true}) {
    var out = input.replaceAll('{base}', base);
    for (final entry in vars.entries) {
      // {url} 语义上是完整 URL / 站内路径（detail/watch 的入参），永远原样
      // 替换——编码它会破坏 list→detail 的 URL 传递；其余变量（keyword/id/
      // page）按 encode 决定是否 URL 编码。
      final raw = !encode || entry.key == 'url';
      final value = raw ? entry.value : Uri.encodeComponent(entry.value);
      out = out.replaceAll('{${entry.key}}', value);
    }
    return out;
  }

  /// watch 装载期校验：形态（direct / url+extract）、extract 步骤、
  /// fallback 与 acceptIf 的形状与正则合法性。运行期代码依赖这里的形状保证。
  static void _validateWatch(String id, Map watch) {
    if (watch['direct'] == true) return;
    if (watch['url'] is! String || watch['extract'] is! List) {
      throw AbiError(
        id,
        'watch needs {"direct": true} or url+extract pipeline',
      );
    }
    for (final step in watch['extract'] as List) {
      if (step is! Map) {
        throw AbiError(id, 'watch.extract steps must be objects');
      }
      switch (step['type']) {
        case 'regex':
          _requirePattern(id, step['pattern'], 'watch.extract regex');
          if (step['group'] != null && step['group'] is! int) {
            throw AbiError(id, 'watch.extract regex group must be an integer');
          }
          if (step['ignoreCase'] != null && step['ignoreCase'] is! bool) {
            throw AbiError(
              id,
              'watch.extract regex ignoreCase must be a boolean',
            );
          }
        case 'json':
          final path = step['path'];
          if (path is! String || !path.startsWith(r'$')) {
            throw AbiError(id, r'watch.extract json path must start with $');
          }
        default:
          throw AbiError(id, 'unsupported watch.extract step: ${step['type']}');
      }
    }

    final fallback = watch['fallback'];
    if (fallback != null) {
      if (fallback is! Map) {
        throw AbiError(id, 'watch.fallback must be an object');
      }
      if (fallback['mutate'] != 'url') {
        throw AbiError(id, 'watch.fallback.mutate must be "url"');
      }
      final replaces = fallback['replace'];
      if (replaces is! List || replaces.isEmpty) {
        throw AbiError(id, 'watch.fallback.replace must be a non-empty list');
      }
      for (final entry in replaces) {
        if (entry is! Map || entry['with'] is! String) {
          throw AbiError(
            id,
            'watch.fallback.replace entries need pattern/with',
          );
        }
        _requirePattern(id, entry['pattern'], 'watch.fallback.replace');
      }
      final range = fallback['range'];
      if (range != null) {
        if (range is! List ||
            range.length != 2 ||
            range.any((e) => e is! int)) {
          throw AbiError(id, 'watch.fallback.range must be [start, end]');
        }
        final start = range[0] as int;
        final end = range[1] as int;
        if (end < start || end - start > 32) {
          throw AbiError(
            id,
            'watch.fallback.range out of bounds (max 33 candidates)',
          );
        }
      }
    }

    final acceptIf = watch['acceptIf'];
    if (acceptIf != null) {
      if (acceptIf is Map) {
        // 对象形态：{"pattern": "...", "ignoreCase": true}
        _requirePattern(id, acceptIf['pattern'], 'watch.acceptIf');
        if (acceptIf['ignoreCase'] != null && acceptIf['ignoreCase'] is! bool) {
          throw AbiError(id, 'watch.acceptIf.ignoreCase must be a boolean');
        }
      } else if (acceptIf is String) {
        final sep = acceptIf.indexOf('=~');
        if (sep < 0 || acceptIf.substring(0, sep).trim() != 'url') {
          throw AbiError(
            id,
            'watch.acceptIf must be of the form "url =~ <regex>"',
          );
        }
        _requirePattern(
          id,
          acceptIf.substring(sep + 2).trim(),
          'watch.acceptIf',
        );
      } else {
        throw AbiError(
          id,
          'watch.acceptIf must be a string or {"pattern": ..., "ignoreCase": ...}',
        );
      }
    }
  }

  /// 编译期校验正则合法性（匹配本身在 Worker 内执行，这里只挡语法错误）。
  static void _requirePattern(String id, Object? pattern, String context) {
    if (pattern is! String || pattern.isEmpty) {
      throw AbiError(id, '$context needs a non-empty pattern');
    }
    try {
      RegExp(pattern);
    } on FormatException catch (e) {
      throw AbiError(id, '$context invalid regex: $e');
    }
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
