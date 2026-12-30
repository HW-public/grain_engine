/// 声明式规则源（schema: 1）。
///
/// 当前支持（Step 4a + 4b）：
/// - `maccms:list` / `maccms:detail` 解析器
/// - `items` + `fields` 的 HTML 列表/详情提取（复用 DocWorker），字段支持
///   `||` 回退（数组形式，按序取第一个非空值）
/// - HTML 详情的 `episodes.firstOfField`（只保留首个线路）/ `episodes.dedupeBy`
///   （按字段去重）后置过滤，二者可组合、默认关闭
/// - `watch.direct` 直链返回
/// - `watch` 提取管线：`url` + `extract`（regex / balancedJson / json 步骤，
///   正则与配平扫描全在 Worker isolate 执行）+ `acceptIf` + `fallback` 多线路
///   （`{n}` 展开）
/// - `{page}` / `{keyword}` / `{id}` / `{url}` / `{base}` 模板
/// - `permissions.net`：裸 host、`scheme://host:port` 三元组、`*.example.com` 通配符
/// - [RuleSource.reload]：从 `RuleSource.load` 的文件路径重新装载并原子替换
///
/// 超出本文件承诺的语法会在装载期报 [AbiError]，不会静默忽略。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import '../doc_worker.dart';
import '../exceptions.dart';
import '../http/grain_http_client.dart';
import '../protocol/accept_status.dart';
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
    required String name,
    required String metadata,
    required Map<String, dynamic> rule,
    required Set<AllowedOrigin> allowedOrigins,
    AcceptedStatuses? acceptStatus,
    String? sourcePath,
    RuleRequestFn? request,
  }) : _name = name,
       _metadata = metadata,
       _rule = rule,
       _allowedOrigins = allowedOrigins,
       _acceptStatus = acceptStatus,
       _sourcePath = sourcePath,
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
    final parsed = _parseFromText(text);
    return RuleSource._(
      id: parsed.id,
      name: parsed.name,
      metadata: parsed.metadata,
      rule: parsed.rule,
      allowedOrigins: parsed.origins,
      acceptStatus: parsed.acceptStatus,
      request: request,
    );
  }

  /// 从已解码 Map 装载规则。
  factory RuleSource.fromMap(
    Map<String, dynamic> raw, {
    RuleRequestFn? request,
  }) {
    final parsed = _parse(raw);
    return RuleSource._(
      id: parsed.id,
      name: parsed.name,
      metadata: parsed.metadata,
      rule: parsed.rule,
      allowedOrigins: parsed.origins,
      acceptStatus: parsed.acceptStatus,
      request: request,
    );
  }

  /// 解析并校验规则；[fromMap]/[load]/[reload] 共用同一入口。
  ///
  /// 返回结构化结果而不是直接构造 [RuleSource]，[reload] 才能先校验后替换。
  static _ParsedRule _parse(Map<String, dynamic> raw) {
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

    return _ParsedRule(
      id: id,
      name: name,
      metadata: metadata,
      rule: rule,
      origins: origins,
      acceptStatus: _acceptedStatuses(id, rule['acceptStatus']),
    );
  }

  /// 从文件路径装载；路径会被记住，供 [reload] 重新读取。
  static Future<RuleSource> load(String path, {RuleRequestFn? request}) async {
    final text = await File(path).readAsString();
    final parsed = _parseFromText(text);
    return RuleSource._(
      id: parsed.id,
      name: parsed.name,
      metadata: parsed.metadata,
      rule: parsed.rule,
      allowedOrigins: parsed.origins,
      acceptStatus: parsed.acceptStatus,
      sourcePath: path,
      request: request,
    );
  }

  static _ParsedRule _parseFromText(String text) {
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      throw AbiError('rule', 'invalid rule JSON: $e');
    }
    if (decoded is! Map<String, dynamic>) {
      throw AbiError('rule', 'rule root must be a JSON object');
    }
    return _parse(decoded);
  }

  final String id;
  final String? _sourcePath;

  /// 当前生效的规则。仅由 [reload] 在校验通过后整体替换；进行中的请求
  /// 持有自己捕获的 spec，不受替换影响。
  Map<String, dynamic> _rule;
  final Set<AllowedOrigin> _allowedOrigins;

  /// 规则声明的「正常响应」状态码；null = 默认 2xx/3xx。
  AcceptedStatuses? _acceptStatus;
  GrainHttpClient? _client;
  late final RuleRequestFn _request;
  bool _disposed = false;

  @override
  String get name => _name;
  String _name;

  @override
  String get metadata => _metadata;
  String _metadata;

  String get base => _rule['base'] as String;

  /// 解析 `acceptStatus`：缺省 = 2xx/3xx（既有行为）。
  ///
  /// 站点的「正常响应」不一定用 2xx 表达（反爬挑战页常用 850，有的站点用
  /// 200 之外的码表示正常数据）。约定放在规则里，引擎只执行约定，不认识
  /// 任何具体数字。
  static AcceptedStatuses? _acceptedStatuses(String id, Object? spec) {
    try {
      return parseAcceptStatus(spec, field: 'acceptStatus');
    } on AcceptStatusFormatException catch (e) {
      throw AbiError(id, e.message);
    }
  }

  /// 从 [load] 记住的源路径重新读取并原子替换规则。
  ///
  /// 返回 true 表示已切换到新规则；false 表示没有路径、读取失败（文件缺失/
  /// 不可读）或新规则校验失败——此时继续服务旧规则，且不抛异常。
  Future<bool> reload() async {
    final path = _sourcePath;
    if (path == null || _disposed) return false;
    final _ParsedRule parsed;
    try {
      final text = await File(path).readAsString();
      parsed = _parseFromText(text);
    } on AbiError {
      return false;
    } on FileSystemException {
      return false;
    }
    if (_disposed) return false;
    // 单字段整体替换，读侧看到的要么是旧规则要么是新规则；进行中的请求
    // 已捕获自己的 spec。
    _rule = parsed.rule;
    _name = parsed.name;
    _metadata = parsed.metadata;
    _acceptStatus = parsed.acceptStatus;
    // 权限集合变化时换新客户端；旧客户端延迟关闭，避免打断在途请求。
    final old = _client;
    if (old != null && !_sameOrigins(_allowedOrigins, parsed.origins)) {
      _allowedOrigins
        ..clear()
        ..addAll(parsed.origins);
      _client = GrainHttpClient(allowedOrigins: _allowedOrigins);
      Timer(const Duration(seconds: 30), old.close);
    }
    return true;
  }

  static bool _sameOrigins(Set<AllowedOrigin> a, Set<AllowedOrigin> b) =>
      a.length == b.length && a.containsAll(b);

  @override
  Future<String> callLatest(int page, {Duration? timeout}) {
    return _runOp('list', {'page': '$page'}, timeout: timeout);
  }

  @override
  Future<String> callSearch(String keyword, {Duration? timeout}) {
    return _runOp('search', {'keyword': keyword}, timeout: timeout);
  }

  /// 声明式规则源没有分类导出（分类入口仅 WASM 插件提供）。
  @override
  bool get supportsCategory => false;

  @override
  Future<String> callCategory(
    String category,
    int page, {
    Duration? timeout,
  }) {
    throw AbiError(id, 'category not supported');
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

  // ---------------------------------------------------------------------------
  // 传输
  // ---------------------------------------------------------------------------

  /// 发起请求，并按规则约定的「正常状态码」判定成功与否。
  ///
  /// 传输层（[GrainHttpClient]）对任何状态码都返回完整响应（含正文）；
  /// 哪些状态码算「取到了数据」由规则决定：缺省 2xx/3xx，规则可用
  /// `acceptStatus` 声明别的约定（例如站点用 850 表示正常挑战页/正常数据）。
  /// 不在约定内的状态视为能力层失败，带上 [CapabilityError.httpStatus]。
  Future<GrainHttpResponse> _fetch(
    String url,
    String method,
    Map<String, dynamic>? headers,
    String? body,
  ) async {
    final response = await _request(url, method, headers, body);
    final matcher = _acceptStatus;
    final accepted = matcher == null
        ? response.statusCode >= 200 && response.statusCode < 400
        : matcher.accepts(response.statusCode);
    if (!accepted) {
      throw CapabilityError(
        id,
        'HTTP ${response.statusCode}',
        httpStatus: response.statusCode,
      );
    }
    return response;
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

    final response = await _fetch(url, method, headers, body);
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
        out['episodes'] = _filterEpisodes(
          (episodes['rows'] as List?) ?? const [],
          episodesSpec,
        );
      } else {
        out['episodes'] = const [];
      }
      return out;
    } finally {
      await DocWorker.instance.close(docId);
    }
  }

  /// episodes 后置过滤（issue #24）：先 [firstOfField] 取首个线路，再
  /// [dedupeBy] 去重，均保序。二者都可省略；行内缺少该字段时保留该行
  /// （无法归属线路 / 无从去重），首个线路行缺值时不做线路过滤。
  static List<dynamic> _filterEpisodes(List<dynamic> rows, Map episodesSpec) {
    var out = rows;
    final firstOf = episodesSpec['firstOfField'];
    if (firstOf is String && out.isNotEmpty) {
      final anchor = out.first;
      if (anchor is Map) {
        final value = anchor[firstOf];
        if (value != null) {
          out = [
            for (final row in out)
              if (row is! Map || row[firstOf] == null || row[firstOf] == value)
                row,
          ];
        }
      }
    }
    final dedupeBy = episodesSpec['dedupeBy'];
    if (dedupeBy is String) {
      final seen = <Object?>{};
      out = [
        for (final row in out)
          if (row is! Map || row[dedupeBy] == null || seen.add(row[dedupeBy]))
            row,
      ];
    }
    return out;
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
    final response = await _fetch(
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
      case 'balancedJson':
        return DocWorker.instance.balancedJson(
          input,
          marker: map['marker'] as String?,
          open: map['open'] is String ? map['open'] as String : '{',
          close: map['close'] is String ? map['close'] as String : '}',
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
        case 'balancedJson':
          final marker = step['marker'];
          if (marker != null && (marker is! String || marker.isEmpty)) {
            throw AbiError(
              id,
              'watch.extract balancedJson marker must be a non-empty string',
            );
          }
          for (final key in const ['open', 'close']) {
            final v = step[key];
            if (v != null && (v is! String || v.length != 1)) {
              throw AbiError(
                id,
                'watch.extract balancedJson $key must be a single character',
              );
            }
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
    // 选择器装载期静态校验：库不支持的伪类/语法在此报错，而不是等请求期才炸。
    _validateSpecSelectors(id, op, spec);
    if (op == 'detail' && spec['episodes'] is Map) {
      _validateEpisodes(id, spec['episodes'] as Map);
    }
  }

  /// 校验一个 op 内所有 CSS 选择器（`items` / 字段 `sel` / episodes）。
  static void _validateSpecSelectors(String id, String op, Map spec) {
    void check(Object? sel, String where) {
      if (sel is! String || sel.isEmpty) return;
      try {
        validateSelector(sel, '$op.$where');
      } on DocWorkerException catch (e) {
        throw AbiError(id, e.message);
      }
    }

    check(spec['items'], 'items');
    final fields = spec['fields'];
    if (fields is Map) {
      fields.forEach(
        (name, rule) => _checkFieldSelectors(id, op, '$name', rule, check),
      );
    }
    final episodes = spec['episodes'];
    if (episodes is Map) {
      check(episodes['items'], 'episodes.items');
      final epFields = episodes['fields'];
      if (epFields is Map) {
        epFields.forEach(
          (name, rule) =>
              _checkFieldSelectors(id, op, 'episodes.$name', rule, check),
        );
      }
    }
    // detail 的单字段（title/cover/description）也可能带 sel。
    if (op == 'detail') {
      for (final key in const ['title', 'cover', 'description']) {
        if (spec[key] != null) {
          _checkFieldSelectors(id, op, key, spec[key], check);
        }
      }
    }
  }

  /// 字段规则可能是单个对象或对象数组（`||` 回退），逐个取 `sel` 校验。
  static void _checkFieldSelectors(
    String id,
    String op,
    String name,
    Object? rule,
    void Function(Object? sel, String where) check,
  ) {
    final entries = rule is List ? rule : [rule];
    for (final entry in entries) {
      if (entry is Map) check(entry['sel'], '$name.sel');
    }
  }

  /// `episodes.firstOfField` / `episodes.dedupeBy` 装载期校验：必须是
  /// `episodes.fields` 里已有的字段名。
  static void _validateEpisodes(String id, Map episodes) {
    final fields = episodes['fields'];
    for (final key in const ['firstOfField', 'dedupeBy']) {
      final value = episodes[key];
      if (value == null) continue;
      if (value is! String || value.isEmpty) {
        throw AbiError(id, 'detail.episodes.$key must be a non-empty string');
      }
      if (fields is! Map || !fields.containsKey(value)) {
        throw AbiError(
          id,
          'detail.episodes.$key names unknown field "$value"',
          detail: 'must be one of episodes.fields',
        );
      }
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

/// [_parse] 的产物：校验通过的规则及其派生值。
class _ParsedRule {
  const _ParsedRule({
    required this.id,
    required this.name,
    required this.metadata,
    required this.rule,
    required this.origins,
    required this.acceptStatus,
  });

  final String id;
  final String name;
  final String metadata;
  final Map<String, dynamic> rule;
  final Set<AllowedOrigin> origins;

  /// 规则约定的「正常响应」状态码；null = 宿主默认（2xx/3xx）。
  final AcceptedStatuses? acceptStatus;
}
