// M0 Spike 公共工具：抓页面（带 GBK 探测）、造合成大页面。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html_parser;

/// 简易字符集探测：Content-Type → <meta charset> → 严格 UTF-8 → GB18030。
/// 这只是 spike 的近似实现，用来说明「缺这一层会怎样」。
class FetchResult {
  FetchResult(this.bytes, this.charset, this.html, this.sourceCharset);
  final Uint8List bytes;
  final String charset; // 最终采用的编码名
  final String html; // 解码后的文本
  final String sourceCharset; // 探测来源描述
}

Future<FetchResult> fetch(String url, {int maxBytes = 4 * 1024 * 1024}) async {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 40),
      validateStatus: (_) => true,
    ),
  );
  try {
    final resp = await dio.get<List<int>>(
      url,
      options: Options(
        responseType: ResponseType.bytes,
        headers: const {
          'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)',
        },
      ),
    );
    final raw = Uint8List.fromList(resp.data ?? const <int>[]);
    if (raw.length > maxBytes) {
      throw StateError('page too large: ${raw.length} bytes');
    }
    return decodeHtml(raw, resp.headers.value('content-type'));
  } finally {
    dio.close();
  }
}

FetchResult decodeHtml(Uint8List raw, String? contentType) {
  // 1. Content-Type
  String? charset;
  var source = 'none';
  final ct = contentType?.toLowerCase() ?? '';
  final ctMatch = RegExp(r'charset=([a-z0-9_-]+)').firstMatch(ct);
  if (ctMatch != null) {
    charset = ctMatch.group(1);
    source = 'content-type';
  }

  // 2. <meta charset> / http-equiv（只扫前 4KB）
  if (charset == null) {
    final head = latin1.decode(raw.sublist(0, raw.length.clamp(0, 4096)));
    final metaCharset = RegExp(
      r'<meta[^>]+charset=["'
      "'"
      r']?([a-z0-9_-]+)',
      caseSensitive: false,
    ).firstMatch(head);
    if (metaCharset != null) {
      charset = metaCharset.group(1);
      source = 'meta';
    }
  }

  // 3. 严格 UTF-8 试探
  final normalized = _normalize(charset);
  if (normalized == null) {
    try {
      final text = utf8.decode(raw); // 严格模式，非法序列会抛
      return FetchResult(raw, 'utf-8', text, 'utf8-strict');
    } on FormatException {
      charset = 'gb18030';
      source = 'utf8-failed-fallback';
    }
  }

  final enc = normalized ?? 'gb18030';
  final text = _decodeWith(enc, raw);
  return FetchResult(raw, enc, text, source);
}

String? _normalize(String? name) {
  if (name == null) return null;
  final n = name.toLowerCase().trim();
  if (n == 'utf-8' || n == 'utf8') return 'utf-8';
  if (n == 'gbk' || n == 'gb2312' || n == 'gb18030' || n == 'x-gbk') {
    return 'gb18030';
  }
  return n; // 交给 latin1 兜底
}

String _decodeWith(String enc, Uint8List raw) {
  if (enc == 'utf-8') return utf8.decode(raw, allowMalformed: true);
  if (enc == 'gb18030') {
    // Dart 核心无 GBK 编解码；spike 里用 latin1 保持字节可见，
    // 仅用于「解析是否成立」的比较，不做乱码正确性判断。
    return latin1.decode(raw);
  }
  return latin1.decode(raw);
}

/// 合成一个接近真实列表页规模的大页面（用于 S1 体积/耗时的可控测量）。
String synthListPage({int items = 500}) {
  final b = StringBuffer('<html><body><div class="list">');
  for (var i = 0; i < items; i++) {
    b.write('''
<div class="module-item">
  <div class="v-item-title"><div class="ad">广告</div><div class="v-title">第 $i 部作品</div></div>
  <a href="/detail/$i.html"><div class="v-item-cover"><img id="noneCoverImg" src="/no.png"><img data-original="https://img.example.com/$i.jpg"></div></a>
  <div class="v-item-bottom">更新至 ${i % 20 + 1} 集</div></div>''');
  }
  b.write('</div></body></html>');
  return b.toString();
}

/// 直接打开已下载的 HTML（spike 二次分析用）。
String openLocal(String path) => File(path).readAsStringSync();

String parseText(String html) =>
    html_parser.parse(html).documentElement?.text ?? '';
