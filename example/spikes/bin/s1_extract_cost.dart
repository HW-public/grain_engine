// S1：1 MB 级 HTML 解析 + 一次「行 × 字段」提取的耗时。
// 决定 doc 体积上限、以及是否需要换解析器。
import 'dart:convert';

import 'package:html/dom.dart';
import 'package:html/parser.dart' as html_parser;

import 'common.dart';

typedef Row = Map<String, String>;

/// 参考实现：一次解析，一次 extract 返回 N 行 × 4 字段（对应 D1 的语义）。
List<Row> extract(Element root, String itemsSel) {
  final items = root.querySelectorAll(itemsSel);
  final out = <Row>[];
  for (final item in items) {
    final title = item
        .querySelectorAll('div.v-item-title')
        .map((e) => _clean(e.text))
        .firstWhere(
          (t) => t.isNotEmpty && t != '广告' && !t.contains('可可'),
          orElse: () => '',
        );
    final link = item.querySelector('a')?.attributes['href'] ?? '';
    final img = item
        .querySelectorAll('div.v-item-cover img')
        .lastWhere(
          (e) => (e.attributes['data-original'] ?? '').isNotEmpty,
          orElse: () => Element.tag('img'),
        );
    final cover = img.attributes['data-original'] ?? '';
    final update = _clean(item.querySelector('div.v-item-bottom')?.text ?? '');
    if (title.isEmpty || link.isEmpty) continue;
    out.add({'title': title, 'link': link, 'cover': cover, 'update': update});
  }
  return out;
}

String _clean(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

/// 旧形态：每次取一个字段都重新 parse（现状 xpath_query 的模式）。
int legacyRepeatedParse(String html, int fieldsPerRow, int rows) {
  var found = 0;
  final doc = html_parser.parse(html);
  // 先数行
  final n = doc.querySelectorAll('div.module-item').length.clamp(0, rows);
  for (var i = 0; i < n; i++) {
    for (var f = 0; f < fieldsPerRow; f++) {
      // 每次字段提取都重新解析整页（模拟 host 的 HtmlXPath.html(html)）
      final d = html_parser.parse(html);
      final r = d.querySelectorAll('div.module-item');
      if (i < r.length) found++;
    }
  }
  return found;
}

int _bytes(String s) => utf8.encode(s).length;

void main() async {
  const sizes = [100, 300, 500, 1000, 2000];
  print('== S1: parse + bulk extract (items x 4 fields) ==');
  print('items\tbytes\tparse_ms\textract_ms\ttotal_ms\trows');
  for (final n in sizes) {
    final html = synthListPage(items: n);
    final b = _bytes(html);

    final sw = Stopwatch()..start();
    final doc = html_parser.parse(html);
    final parseMs = sw.elapsedMicroseconds / 1000;

    sw.reset();
    final rows = extract(doc.documentElement!, 'div.module-item');
    final extractMs = sw.elapsedMicroseconds / 1000;

    print(
      '$n\t$b\t${parseMs.toStringAsFixed(1)}\t${extractMs.toStringAsFixed(1)}\t'
      '${(parseMs + extractMs).toStringAsFixed(1)}\t${rows.length}',
    );
  }

  // 对照：旧形态（每次字段重解析）在 500 行 × 4 字段下的代价
  final html500 = synthListPage(items: 500);
  final sw = Stopwatch()..start();
  final found = legacyRepeatedParse(html500, 4, 500);
  final legacyMs = sw.elapsedMicroseconds / 1000;
  print('');
  print(
    'legacy (500 rows x 4 fields, re-parse per field): '
    '${legacyMs.toStringAsFixed(0)} ms, found=$found',
  );
  print('  -> 说明现状 xpath_query 形态在列表场景不可用的量级');
}
