// S3：用真实站点验证 package:html 的 CSS 选择器兼容度，
// 以及「行 × 字段」提取在真实页面上的成功率。
import 'package:html/parser.dart' as html_parser;

import 'common.dart';

void main() async {
  final cases = <(String, String, Map<String, String>)>[
    (
      'vdm8 list (MacCMS HTML)',
      'https://www.vdm8.com/vod/show/id/23/page/1.html',
      {
        'items': 'li',
        'title': 'a.tcl-img@title',
        'link': 'a.tcl-img@href',
        'cover': 'div.tc_img@data-original',
      },
    ),
    (
      '360zy API (MacCMS JSON)',
      'https://360zy.net/api.php/provide/vod?ac=detail&pg=1',
      const {},
    ),
  ];

  for (final (name, url, sel) in cases) {
    print('');
    print('== $name ==');
    print('url: $url');
    final fr = await fetch(url);
    print(
      'bytes=${fr.bytes.length}, charset=${fr.charset} (from ${fr.sourceCharset})',
    );
    if (sel.isEmpty) {
      // JSON 站点：验证 JSON 路径可取（说明规则可直接吃）
      final text = fr.html;
      print('looks_like_json=${text.trimLeft().startsWith('{')}');
      print('first 200 chars: ${text.substring(0, text.length.clamp(0, 200))}');
      continue;
    }

    final doc = html_parser.parse(fr.html);
    final root = doc.documentElement!;
    for (final entry in sel.entries) {
      final q = entry.value;
      late int count;
      String sample;
      if (q.contains('@')) {
        final parts = q.split('@');
        final sel0 = parts[0];
        final attr = parts[1];
        final nodes = root.querySelectorAll(sel0);
        count = nodes.length;
        sample = nodes.isEmpty
            ? '(none)'
            : (nodes.first.attributes[attr] ?? '(attr missing)');
      } else {
        final nodes = root.querySelectorAll(q);
        count = nodes.length;
        sample = nodes.isEmpty ? '(none)' : nodes.first.text.trim();
      }
      print(
        '${entry.key.padRight(8)} sel=$q -> count=$count sample=${sample.length > 80 ? '${sample.substring(0, 80)}…' : sample}',
      );
    }
  }
}
