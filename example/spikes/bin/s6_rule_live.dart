// S6：用真实站点跑一遍 360zy / vdm8 两条规则，验证 list/search/detail/watch。
//
// 走的是 lib/ 里的真实链路：RuleSource 不注入 request 函数，因此网络、字符集
// 解码、Worker 内选择器提取全部是线上代码路径。任何一次调用失败都不终止整个
// spike，逐条记录，最后给出「哪些操作真的拿到了真实数据」的判定。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:grain_engine/grain_engine.dart';

const _timeout = Duration(seconds: 30);
const _previewChars = 300;

/// 站点配置：规则文件 + 搜索关键词。
class Site {
  const Site(this.label, this.rulePath, this.keyword);
  final String label;
  final String rulePath;
  final String keyword;
}

const _sites = [
  Site('360zy', 'example/harness/rules/360zy.json', '海贼王'),
  Site('vdm8', 'example/harness/rules/vdm8.json', '海贼王'),
];

class CallResult {
  CallResult(this.site, this.op);
  final String site;
  final String op;
  bool ok = false;
  int elapsedMs = 0;
  String error = '';
  int count = 0;
  String countLabel = '';
  String preview = '';
  String raw = '';
  String diagnose = '';

  String get status => ok ? 'ok' : 'FAIL';
}

/// 截断到 ~[max] 字符的单行 JSON。
String _truncate(String text, [int max = _previewChars]) {
  final oneLine = text.replaceAll(RegExp(r'\s+'), ' ');
  return oneLine.length <= max ? oneLine : '${oneLine.substring(0, max)}...';
}

String _describeError(Object e) {
  if (e is GrainException) {
    final status = e is CapabilityError && e.httpStatus != null
        ? ' httpStatus=${e.httpStatus}'
        : '';
    return '${e.code}: ${e.message}$status';
  }
  if (e is DocWorkerException) return '${e.code}: ${e.message}';
  if (e is DocLimitException) return 'fuel: ${e.message}';
  if (e is TimeoutException) return 'timeout: ${e.message ?? e}';
  return '${e.runtimeType}: $e';
}

/// 执行一次操作并计时；异常在内部消化成 [CallResult.error]。
Future<CallResult> _run(
  String site,
  String op,
  Future<String> Function() body,
  int Function(Object? decoded) count, {
  required String countLabel,
}) async {
  final r = CallResult(site, op);
  final sw = Stopwatch()..start();
  try {
    final raw = await body();
    r.elapsedMs = sw.elapsedMilliseconds;
    final Object? decoded = jsonDecode(raw);
    r.count = count(decoded);
    r.countLabel = countLabel;
    r.raw = raw;
    r.preview = _truncate(raw);
    r.ok = true;
  } catch (e) {
    r.elapsedMs = sw.elapsedMilliseconds;
    r.error = _describeError(e);
  }
  return r;
}

int _listCount(Object? decoded) => decoded is List ? decoded.length : 0;

int _episodeCount(Object? decoded) =>
    decoded is Map && decoded['episodes'] is List
    ? (decoded['episodes'] as List).length
    : 0;

/// 从 list 结果里取第一条的 url；供 detail 使用。取不到返回 null。
String? _firstUrl(String raw) {
  final decoded = jsonDecode(raw);
  if (decoded is! List || decoded.isEmpty) return null;
  final first = decoded.first;
  if (first is! Map) return null;
  final url = first['url'];
  return url is String && url.isNotEmpty ? url : null;
}

/// 从 detail 结果里取第一集的 url；供 watch 使用。
String? _firstEpisodeUrl(String raw) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map) return null;
  final episodes = decoded['episodes'];
  if (episodes is! List || episodes.isEmpty) return null;
  final first = episodes.first;
  if (first is! Map) return null;
  final url = first['url'];
  return url is String && url.isNotEmpty ? url : null;
}

/// watch 失败时取证：只对 HTML 型站点（vdm8）重抓播放页，抽 `player_aaaa=`
/// 那段，判断是「规则正则漂移」还是「站点不再提供播放地址」。纯诊断，不改规则。
Future<String> _diagnoseWatch(String url) async {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 15),
      validateStatus: (_) => true,
      headers: const {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36',
        'Referer': 'https://www.vdm8.com/',
      },
    ),
  );
  try {
    final resp = await dio.get<String>(
      url,
      options: Options(responseType: ResponseType.plain),
    );
    final body = resp.data ?? '';
    final idx = body.indexOf('player_aaaa=');
    if (idx < 0) {
      return 'page http=${resp.statusCode} has no player_aaaa marker';
    }
    // 规则用的是非贪婪 (\{.*?\})，在第一个 `}` 就截断——这里复现该截断。
    final ruleMatch = RegExp(
      r'player_aaaa=(\{.*?\})',
      dotAll: true,
    ).firstMatch(body);
    final ruleGroup = ruleMatch?.group(1) ?? '';
    final ruleValid = _jsonValid(ruleGroup);
    // 页面真实 JSON 对象一直延伸到 `</script>` 之前。
    final end = body.indexOf('</script>', idx);
    final span = end < 0
        ? body.substring(idx)
        : body.substring(idx, end).replaceFirst('player_aaaa=', '');
    final realValid = _jsonValid(span);
    final buf = StringBuffer();
    buf.write('page http=${resp.statusCode} ');
    buf.write('ruleRegex(non-greedy) matched=${ruleMatch != null} ');
    buf.write('len=${ruleGroup.length} jsonValid=$ruleValid; ');
    buf.write('page JSON (to </script>) len=${span.length} ');
    buf.write('jsonValid=$realValid');
    if (realValid) {
      final decoded = jsonDecode(span);
      if (decoded is Map && decoded['url'] is String) {
        buf.write('; real url=${decoded['url']}');
      }
    }
    return buf.toString();
  } on Object catch (e) {
    return 'diagnose failed: ${_describeError(e)}';
  } finally {
    dio.close();
  }
}

bool _jsonValid(String text) {
  try {
    jsonDecode(text);
    return true;
  } on FormatException {
    return false;
  }
}

Future<List<CallResult>> _runSite(Site site, String root) async {
  final path = '$root/${site.rulePath}';
  final results = <CallResult>[];

  RuleSource? rule;
  try {
    rule = await RuleSource.load(path);
  } on Object catch (e) {
    final r = CallResult(site.label, 'load')..error = _describeError(e);
    results.add(r);
    return results;
  }

  final latest = await _run(
    site.label,
    'latest(1)',
    () => rule!.callLatest(1, timeout: _timeout),
    _listCount,
    countLabel: 'items',
  );
  results.add(latest);

  results.add(
    await _run(
      site.label,
      'search("${site.keyword}")',
      () => rule!.callSearch(site.keyword, timeout: _timeout),
      _listCount,
      countLabel: 'items',
    ),
  );

  // latest 成功才谈得上 detail；否则记录跳过原因。
  String? detailUrl = latest.ok ? _firstUrl(latest.raw) : null;
  if (!latest.ok) {
    results.add(
      CallResult(site.label, 'detail(first latest)')
        ..error = 'skipped: latest did not return data',
    );
    results.add(
      CallResult(site.label, 'watch(first episode)')
        ..error = 'skipped: latest did not return data',
    );
    return results;
  }
  if (detailUrl == null) {
    results.add(
      CallResult(site.label, 'detail(first latest)')
        ..error = 'skipped: first latest item has no url',
    );
    results.add(
      CallResult(site.label, 'watch(first episode)')
        ..error = 'skipped: no detail url',
    );
    return results;
  }

  final detail = await _run(
    site.label,
    'detail(${_truncate(detailUrl, 40)})',
    () => rule!.callDetail(detailUrl, timeout: _timeout),
    _episodeCount,
    countLabel: 'episodes',
  );
  results.add(detail);

  final episodeUrl = detail.ok ? _firstEpisodeUrl(detail.raw) : null;
  if (episodeUrl == null) {
    results.add(
      CallResult(site.label, 'watch(first episode)')
        ..error = detail.ok
            ? 'skipped: detail has no episodes'
            : 'skipped: detail failed',
    );
    return results;
  }

  results.add(
    await _run(
      site.label,
      'watch(${_truncate(episodeUrl, 40)})',
      () => rule!.callWatch(episodeUrl, timeout: _timeout),
      (_) => 1,
      countLabel: 'watch',
    ),
  );
  final watchResult = results.last;
  if (!watchResult.ok) {
    watchResult.diagnose = await _diagnoseWatch(episodeUrl);
  }
  return results;
}

void _printResult(CallResult r) {
  print('');
  print('[${r.site}] ${r.op}');
  print('  status=${r.status} elapsed=${r.elapsedMs}ms');
  if (r.ok) {
    print('  ${r.countLabel}=${r.count}');
    print('  first: ${r.preview}');
  } else {
    print('  error: ${r.error}');
    if (r.diagnose.isNotEmpty) print('  diagnose: ${r.diagnose}');
  }
}

void main() async {
  final root = Directory.current.parent.parent.path; // example/spikes -> repo
  final all = <CallResult>[];

  for (final site in _sites) {
    print('');
    print('=== ${site.label} (${site.rulePath}) ===');
    final results = await _runSite(site, root);
    for (final r in results) {
      _printResult(r);
    }
    all.addAll(results);
  }

  print('');
  print('== S6 summary (real network) ==');
  print(
    '${'site'.padRight(8)} ${'operation'.padRight(34)} '
    '${'status'.padRight(6)} ${'ms'.padLeft(7)} ${'count'.padLeft(6)}',
  );
  for (final r in all) {
    final count = r.ok ? '${r.count}' : '-';
    print(
      '${r.site.padRight(8)} ${r.op.padRight(34)} '
      '${r.status.padRight(6)} ${'${r.elapsedMs}'.padLeft(7)} '
      '${count.padLeft(6)}',
    );
  }

  print('');
  print('-- VERDICT --');
  for (final site in _sites) {
    final mine = all.where((r) => r.site == site.label).toList();
    final ops = <String>[];
    if (mine.any((r) => r.op.startsWith('latest') && r.ok)) {
      ops.add('latest');
    }
    if (mine.any((r) => r.op.startsWith('search') && r.ok)) ops.add('search');
    if (mine.any((r) => r.op.startsWith('detail') && r.ok)) ops.add('detail');
    if (mine.any((r) => r.op.startsWith('watch') && r.ok)) ops.add('watch');
    if (ops.isEmpty) {
      print('${site.label}: NO OPERATION produced real data');
    } else {
      print(
        '${site.label}: real data from ${ops.join(', ')} (${ops.length}/4)',
      );
    }
  }
  final failed = all.where((r) => !r.ok && !r.error.startsWith('skipped'));
  if (failed.isNotEmpty) {
    print('');
    print('-- FAILURES (not skipped) --');
    for (final r in failed) {
      print('${r.site} / ${r.op}: ${r.error}');
      if (r.diagnose.isNotEmpty) print('  diagnose: ${r.diagnose}');
    }
  }

  // DocWorker 是常驻 isolate，不关会拖着 VM 不退出（表现为跑完挂住）。
  await DocWorker.instance.shutdown();
}
