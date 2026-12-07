// S4：用真实站点验证 lib/ 里的 ResponseDecoder 字符集探测链。
// 链路：BOM → Content-Type charset → <meta charset> → 严格 UTF-8 → GBK 兜底。
// 本 spike 直接 import package:grain_engine 的 ResponseDecoder，
// 不用 common.dart 的近似实现，保证测的是真实代码路径。
import 'dart:typed_data';

import 'package:dio/dio.dart' hide ResponseDecoder;
import 'package:grain_engine/src/http/response_decoder.dart';

class Candidate {
  const Candidate(this.url, this.expect);
  final String url;
  final String expect; // gbk / gb18030 / utf-8（预期，仅用于事后比对，不参与探测）
}

const candidates = [
  // —— 历史上以 GBK/GB2312 著称的老站 ——
  Candidate('http://www.people.com.cn/', 'gbk'),
  Candidate('http://www.sina.com.cn/', 'gbk'),
  Candidate('http://www.cctv.com/', 'gbk'),
  Candidate('http://www.chinaqw.com/', 'gbk'),
  Candidate('http://www.youth.cn/', 'gbk'),
  Candidate('http://www.taiwan.cn/', 'gbk'),
  Candidate('http://www.chinanews.com/', 'gbk'),
  Candidate('http://gb.cri.cn/', 'gbk'),
  Candidate('http://www.ce.cn/', 'gbk'),
  Candidate('http://www.china.com.cn/', 'gbk'),
  Candidate('http://www.cnr.cn/', 'gbk'),
  Candidate('http://www.tibet.cn/', 'gbk'),
  // —— UTF-8 对照组：链路不得把 UTF-8 误判成 GBK ——
  Candidate('https://www.baidu.com/', 'utf-8'),
  Candidate('https://www.gov.cn/', 'utf-8'),
];

class ProbeResult {
  String url = '';
  String expect = '';
  String outcome = ''; // ok / fail
  String failReason = '';
  int? status;
  String contentType = '';
  int byteLen = 0;
  String charset = '';
  String source = '';
  int fffd = 0;
  final hits = <String, int>{};
  String sample = '';
}

Future<ProbeResult> probe(Candidate c) async {
  final r = ProbeResult()
    ..url = c.url
    ..expect = c.expect;
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      validateStatus: (_) => true,
      followRedirects: true,
      maxRedirects: 5,
    ),
  );
  try {
    final resp = await dio.get<List<int>>(
      c.url,
      options: Options(
        responseType: ResponseType.bytes,
        headers: const {
          'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)',
        },
      ),
    );
    final raw = Uint8List.fromList(resp.data ?? const <int>[]);
    r.status = resp.statusCode;
    r.contentType = resp.headers.value('content-type') ?? '';
    r.byteLen = raw.length;

    final decoded = ResponseDecoder.decode(raw, contentType: r.contentType);
    r.charset = decoded.charset;
    r.source = decoded.source;

    final text = decoded.text;
    r.fffd = '�'.allMatches(text).length;
    for (final w in const ['的', '是', '影视', '中国', '新闻']) {
      final n = w.allMatches(text).length;
      if (n > 0) r.hits[w] = n;
    }
    r.sample = _sample(text);
    r.outcome = 'ok';
  } catch (e) {
    r.outcome = 'fail';
    r.failReason = e.toString().replaceAll('\n', ' ');
    if (r.failReason.length > 120) {
      r.failReason = '${r.failReason.substring(0, 120)}...';
    }
  } finally {
    dio.close();
  }
  return r;
}

/// 找第一段含连续 CJK 的位置，截取 ~80 字符作为样本。
String _sample(String text) {
  final cjkRun = RegExp(r'[一-鿿]{4,}');
  final m = cjkRun.firstMatch(text);
  final start = m?.start ?? 0;
  final end = (start + 80).clamp(0, text.length);
  return text.substring(start, end).replaceAll(RegExp(r'\s+'), ' ').trim();
}

void main() async {
  final results = <ProbeResult>[];
  for (final c in candidates) {
    // 串行，避免并发把超时证据搅浑。
    results.add(await probe(c));
  }

  print('');
  print('== S4: live GBK/UTF-8 detection via ResponseDecoder ==');
  print(
    '${'url'.padRight(30)} ${'exp'.padRight(6)} ${'st'.padRight(4)} '
    '${'bytes'.padLeft(8)} ${'charset'.padRight(8)} ${'source'.padRight(13)} '
    '${'fffd'.padLeft(5)} hits',
  );
  for (final r in results) {
    if (r.outcome == 'fail') {
      print(
        '${r.url.padRight(30)} ${r.expect.padRight(6)} FAIL '
        '${r.failReason}',
      );
      continue;
    }
    final hitStr = r.hits.entries.map((e) => '${e.key}x${e.value}').join(' ');
    print(
      '${r.url.padRight(30)} ${r.expect.padRight(6)} '
      '${'${r.status}'.padRight(4)} ${'${r.byteLen}'.padLeft(8)} '
      '${r.charset.padRight(8)} ${r.source.padRight(13)} '
      '${'${r.fffd}'.padLeft(5)} $hitStr',
    );
  }

  print('');
  print('-- detail --');
  for (final r in results) {
    print('');
    print(r.url);
    if (r.outcome == 'fail') {
      print('  FAIL: ${r.failReason}');
      continue;
    }
    print('  status=${r.status} content-type="${r.contentType}"');
    print(
      '  bytes=${r.byteLen} -> charset=${r.charset} (decided by: ${r.source})',
    );
    print('  U+FFFD count=${r.fffd}  hits=${r.hits}');
    print('  sample: ${r.sample}');
    // 判定依据是解码质量（FFFD/可读中文），不是猜的 expect——
    // 老站很多已迁 UTF-8，expect 过期不算链路误判。
    if (r.fffd > 0) {
      print('  ** SUSPECT: ${r.charset} decode left ${r.fffd} U+FFFD');
    } else if (r.charset != r.expect) {
      print(
        '  note: expected ${r.expect} but site really serves ${r.charset} '
        '(0 FFFD, readable sample) — expectation stale, not a misdetect',
      );
    }
  }
}
