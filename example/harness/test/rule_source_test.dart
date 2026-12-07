import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

const _maccmsList = '''
{"code":1,"list":[
  {"vod_id":1001,"vod_name":"示例剧","vod_pic":"https://img/1.jpg","vod_remarks":"更新至12集"},
  {"vod_id":"1002","vod_name":"第二部","vod_pic":"","vod_remarks":"全10集"}
]}''';

const _maccmsDetail = '''
{"list":[{
  "vod_id":1001,"vod_name":"示例剧","vod_pic":"https://img/1.jpg",
  "vod_content":"简介","vod_play_url":"第01集\$https://cdn/1.m3u8#第02集\$https://cdn/2.m3u8"
}]}''';

GrainHttpResponse _resp(String body) => GrainHttpResponse(
  statusCode: 200,
  headers: const {'content-type': 'application/json; charset=utf-8'},
  body: body,
  charset: 'utf-8',
);

void main() {
  test('360zy rule: list/search/detail/watch through SourceProvider', () async {
    final urls = <String>[];
    final provider = RuleSource.fromJsonText(
      File('rules/360zy.json').readAsStringSync(),
      request: (url, method, headers, body) async {
        urls.add(url);
        if (url.contains('ids=')) return _resp(_maccmsDetail);
        return _resp(_maccmsList);
      },
    );
    addTearDown(provider.dispose);

    expect(provider, isA<SourceProvider>());
    final meta = jsonDecode(provider.metadata) as Map;
    expect(meta['package'], '360zy.com');
    expect(meta['webSite'], 'https://360zy.net');

    final latest = jsonDecode(await provider.callLatest(2)) as List;
    expect(latest, hasLength(2));
    expect(latest.first, {
      'title': '示例剧',
      'url': '1001',
      'cover': 'https://img/1.jpg',
      'update': '更新至12集',
    });
    expect(urls.last, contains('pg=2'));

    await provider.callSearch('孤独摇滚');
    expect(urls.last, contains('wd=%E5%AD%A4%E7%8B%AC%E6%91%87%E6%BB%9A'));

    final detail = jsonDecode(await provider.callDetail('1001')) as Map;
    expect(detail['title'], '示例剧');
    expect(detail['episodes'], hasLength(2));
    expect(urls.last, contains('ids=1001'));

    final watch =
        jsonDecode(await provider.callWatch('https://cdn/1.m3u8')) as Map;
    expect(watch['url'], 'https://cdn/1.m3u8');
  });

  test('rejects unsupported schema and parser', () {
    expect(
      () => RuleSource.fromMap({
        'schema': 2,
        'id': 'x',
        'name': 'x',
        'base': 'https://x.com',
      }),
      throwsA(isA<AbiError>()),
    );
    expect(
      () => RuleSource.fromMap({
        'schema': 1,
        'id': 'x',
        'base': 'https://x.com',
        'list': {'url': '/a', 'parser': 'js:evil'},
      }),
      throwsA(isA<AbiError>()),
    );
  });

  test('HTML list rule extracts rows and absolutizes links', () async {
    const html = '''<html><body>
      <div class="item">
        <a href="/d/1.html"><span class="t">One</span></a>
        <img data-original="/img/1.jpg">
      </div>
      <div class="item">
        <a href="/d/2.html"><span class="t">Two</span></a>
        <img data-original="/img/2.jpg">
      </div>
    </body></html>''';

    final source = RuleSource.fromMap({
      'schema': 1,
      'id': 'html.test',
      'base': 'https://html.test',
      'list': {
        'url': '/list',
        'items': 'div.item',
        'fields': {
          'title': {'sel': '.t', 'text': true},
          'link': {'sel': 'a', 'attr': 'href', 'absolute': true},
          'cover': {'sel': 'img', 'attr': 'data-original', 'absolute': true},
        },
      },
    }, request: (url, method, headers, body) async => _resp(html));

    final rows = jsonDecode(await source.callLatest(1)) as List;
    expect(rows, hasLength(2));
    expect(rows.first, {
      'title': 'One',
      'link': 'https://html.test/d/1.html',
      'cover': 'https://html.test/img/1.jpg',
    });
    source.dispose();
  });

  test('HTML detail rule extracts fields and episodes', () async {
    const html = '''<html><body>
      <h1><a title="剧名">剧名</a></h1>
      <img data-original="/cover.jpg">
      <div class="desc">简介文本</div>
      <a class="ep" href="/play/1">第01集</a>
      <a class="ep" href="/play/2">第02集</a>
    </body></html>''';

    final source = RuleSource.fromMap({
      'schema': 1,
      'id': 'html.test',
      'base': 'https://html.test',
      'detail': {
        'url': '/detail/{id}',
        'title': {'sel': 'h1 a', 'attr': 'title'},
        'cover': {'sel': 'img', 'attr': 'data-original', 'absolute': true},
        'description': {'sel': '.desc', 'text': true},
        'episodes': {
          'items': 'a.ep',
          'fields': {
            'title': {'text': true},
            'url': {'attr': 'href', 'absolute': true},
          },
        },
      },
    }, request: (url, method, headers, body) async => _resp(html));

    final detail = jsonDecode(await source.callDetail('42')) as Map;
    expect(detail['title'], '剧名');
    expect(detail['cover'], 'https://html.test/cover.jpg');
    expect(detail['description'], '简介文本');
    expect(detail['episodes'], hasLength(2));
    expect(detail['episodes'][0]['url'], 'https://html.test/play/1');
    source.dispose();
  });
}
