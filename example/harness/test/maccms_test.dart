import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

void main() {
  group('Maccms.listFromJson', () {
    test('maps vod fields and accepts num/string ids', () {
      final rows = Maccms.listFromJson({
        'code': 1,
        'list': [
          {
            'vod_id': 1001,
            'vod_name': '示例剧',
            'vod_pic': 'https://img/1.jpg',
            'vod_remarks': '更新至12集',
          },
          {
            'vod_id': '1002',
            'vod_name': '第二部',
            'vod_pic': '',
            'vod_remarks': '全10集',
          },
        ],
      });
      expect(rows, [
        {
          'title': '示例剧',
          'url': '1001',
          'cover': 'https://img/1.jpg',
          'update': '更新至12集',
        },
        {'title': '第二部', 'url': '1002', 'cover': '', 'update': '全10集'},
      ]);
    });

    test('skips entries without title or id and ignores non-string fields', () {
      final rows = Maccms.listFromJson({
        'list': [
          {'vod_id': 1, 'vod_name': ''},
          {'vod_id': null, 'vod_name': '无 id'},
          {'vod_id': 2, 'vod_name': 123},
          {'vod_id': 3, 'vod_name': '正常', 'vod_pic': 9},
        ],
      });
      expect(rows, [
        {'title': '正常', 'url': '3', 'cover': '', 'update': ''},
      ]);
    });

    test('missing list yields empty', () {
      expect(Maccms.listFromJson({'code': 1}), isEmpty);
    });
  });

  group('Maccms.parsePlayUrl', () {
    test('takes the first source and splits titles/urls', () {
      final eps = Maccms.parsePlayUrl(
        '第01集\$https://cdn/1.m3u8#第02集\$https://cdn/2.m3u8'
        '\$\$\$第01集\$https://other/1.m3u8',
      );
      expect(eps, [
        {'title': '第01集', 'url': 'https://cdn/1.m3u8'},
        {'title': '第02集', 'url': 'https://cdn/2.m3u8'},
      ]);
    });

    test('generates zero-padded titles and drops empty urls', () {
      final eps = Maccms.parsePlayUrl(
        'https://cdn/a.m3u8#第02集\$https://cdn/b.m3u8#空标题\$',
      );
      expect(eps, [
        {'title': '第01集', 'url': 'https://cdn/a.m3u8'},
        {'title': '第02集', 'url': 'https://cdn/b.m3u8'},
      ]);
    });

    test('empty input yields empty', () {
      expect(Maccms.parsePlayUrl(''), isEmpty);
    });
  });

  group('Maccms.detailFromJson', () {
    test('maps detail, prefers vod_content and parses episodes', () {
      final detail = Maccms.detailFromJson({
        'list': [
          {
            'vod_id': 1001,
            'vod_name': '示例剧',
            'vod_pic': 'https://img/1.jpg',
            'vod_content': '<p>完整简介</p>',
            'vod_blurb': '短简介',
            'vod_play_url': '第01集\$https://cdn/1.m3u8#第02集\$https://cdn/2.m3u8',
          },
        ],
      }, fallbackId: '1001');

      expect(detail['title'], '示例剧');
      expect(detail['cover'], 'https://img/1.jpg');
      expect(detail['description'], '<p>完整简介</p>');
      expect(detail['episodes'], [
        {'title': '第01集', 'url': 'https://cdn/1.m3u8'},
        {'title': '第02集', 'url': 'https://cdn/2.m3u8'},
      ]);
    });

    test('falls back to blurb and vod <id> title', () {
      final detail = Maccms.detailFromJson({
        'list': [
          {
            'vod_name': '',
            'vod_content': '   ',
            'vod_blurb': '短简介',
            'vod_play_url': '',
          },
        ],
      }, fallbackId: '42');
      expect(detail['title'], 'vod 42');
      expect(detail['description'], '短简介');
      expect(detail['episodes'], isEmpty);
    });

    test('missing entry yields empty detail with fallback title', () {
      final detail = Maccms.detailFromJson({
        'list': <Object?>[],
      }, fallbackId: '7');
      expect(detail['title'], 'vod 7');
      expect(detail['cover'], '');
      expect(detail['description'], '');
      expect(detail['episodes'], isEmpty);
    });
  });

  test('listFromBody decodes JSON text', () {
    final rows = Maccms.listFromBody(
      jsonEncode({
        'list': [
          {'vod_id': 1, 'vod_name': 'A'},
        ],
      }),
    );
    expect(rows.single['title'], 'A');
  });
}
