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

  test(
    'rule with mixed permissions.net entries loads and requests work',
    () async {
      final urls = <String>[];
      final provider = RuleSource.fromMap(
        {
          'schema': 1,
          'id': 'perm.test',
          'base': 'https://perm.test',
          'permissions': {
            'net': [
              'https://cdn.perm.test:443', // 三元组
              'http://img.perm.test', // 三元组，省略端口取默认 80
              'static.perm.test', // 裸 host
              42, // 非字符串，跳过
              '://bad', // 无效条目，跳过
              '', // 空条目，跳过
            ],
          },
          'list': {'url': '/list', 'parser': 'maccms:list'},
        },
        request: (url, method, headers, body) async {
          urls.add(url);
          return _resp(_maccmsList);
        },
      );
      addTearDown(provider.dispose);

      final rows = jsonDecode(await provider.callLatest(1)) as List;
      expect(rows, hasLength(2));
      expect(urls.single, 'https://perm.test/list');
    },
  );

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

  test(
    'episodes firstOfField/dedupeBy: sid 1 only, duplicate urls dropped',
    () async {
      const html = '''<html><body>
      <h1>剧名</h1>
      <div class="eps">
        <a class="ep" data-sid="1" href="/play/1/1">第01集</a>
        <a class="ep" data-sid="1" href="/play/1/2">第02集</a>
        <a class="ep" data-sid="2" href="/play/2/1">第01集</a>
        <a class="ep" data-sid="2" href="/play/2/2">第02集</a>
        <a class="ep" data-sid="1" href="/play/1/2">第02集</a>
        <a class="ep" data-sid="3" href="/play/3/1">第01集</a>
      </div>
    </body></html>''';

      Map<String, dynamic> rule(Map<String, dynamic> episodes) => {
        'schema': 1,
        'id': 'eps.test',
        'base': 'https://eps.test',
        'detail': {
          'url': '{url}',
          'title': {'sel': 'h1', 'text': true},
          'episodes': {
            'items': 'a.ep',
            'fields': {
              'title': {'text': true},
              'url': {'attr': 'href', 'absolute': true},
              'sid': {'attr': 'data-sid'},
            },
            ...episodes,
          },
        },
      };

      Future<List<dynamic>> episodesOf(Map<String, dynamic> episodes) async {
        final source = RuleSource.fromMap(
          rule(episodes),
          request: (url, method, headers, body) async => _resp(html),
        );
        addTearDown(source.dispose);
        final detail = jsonDecode(await source.callDetail('1')) as Map;
        return detail['episodes'] as List;
      }

      // 默认关闭：既有规则行为不变，全部 6 行原样返回。
      expect(await episodesOf(const {}), hasLength(6));

      // firstOfField：只保留首个出现的 sid=1。
      final firstOf = await episodesOf({'firstOfField': 'sid'});
      expect(firstOf, hasLength(3));
      expect(firstOf.map((e) => e['sid']), ['1', '1', '1']);

      // dedupeBy：按 url 保序去重（sid 1 重复的第 2 集被丢弃）。
      final deduped = await episodesOf({'dedupeBy': 'url'});
      expect(deduped, hasLength(5));
      expect(deduped.map((e) => e['url']), [
        'https://eps.test/play/1/1',
        'https://eps.test/play/1/2',
        'https://eps.test/play/2/1',
        'https://eps.test/play/2/2',
        'https://eps.test/play/3/1',
      ]);

      // 组合：先线路过滤再去重，结果与 vdm8 期望一致。
      final both = await episodesOf({'firstOfField': 'sid', 'dedupeBy': 'url'});
      expect(both, hasLength(2));
      expect(both.map((e) => e['url']), [
        'https://eps.test/play/1/1',
        'https://eps.test/play/1/2',
      ]);
    },
  );

  test('rejects malformed episodes firstOfField/dedupeBy at load time', () {
    Map<String, dynamic> rule(Object? episodes) => {
      'schema': 1,
      'id': 'eps.bad',
      'base': 'https://eps.bad',
      'detail': {'url': '/d/{id}', 'episodes': episodes},
    };
    Map<String, dynamic> episodes(Map<String, dynamic> extra) => {
      'items': 'a.ep',
      'fields': {
        'url': {'attr': 'href'},
      },
      ...extra,
    };

    // 值必须是字符串。
    expect(
      () => RuleSource.fromMap(rule(episodes({'firstOfField': 1}))),
      throwsA(isA<AbiError>()),
    );
    // 必须引用 episodes.fields 中已存在的字段。
    expect(
      () => RuleSource.fromMap(rule(episodes({'dedupeBy': 'nope'}))),
      throwsA(isA<AbiError>()),
    );
    // 合法形态可装载。
    expect(
      () => RuleSource.fromMap(
        rule(episodes({'dedupeBy': 'url', 'firstOfField': 'url'})),
      ),
      returnsNormally,
    );
  });

  test(
    'reload(): swaps valid rule, keeps old on invalid/missing source',
    () async {
      final dir = Directory.systemTemp.createTempSync('grain_rule_reload');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/rule.json');

      Map<String, dynamic> rule(String name) => {
        'schema': 1,
        'id': 'reload.test',
        'name': name,
        'base': 'https://reload.test',
        'list': {'url': '/list', 'parser': 'maccms:list'},
      };

      file.writeAsStringSync(jsonEncode(rule('v1')));
      final source = await RuleSource.load(file.path);
      addTearDown(source.dispose);
      expect(source.name, 'v1');
      expect((jsonDecode(source.metadata) as Map)['name'], 'v1');

      // 合法的新版本：name 切换，metadata 同步。
      file.writeAsStringSync(jsonEncode(rule('v2')));
      expect(await source.reload(), isTrue);
      expect(source.name, 'v2');
      expect((jsonDecode(source.metadata) as Map)['name'], 'v2');

      // 无效 JSON：reload 返回 false，旧规则继续服务。
      file.writeAsStringSync('{not json');
      expect(await source.reload(), isFalse);
      expect(source.name, 'v2');

      // schema 不合法同样拒绝。
      file.writeAsStringSync(jsonEncode({...rule('v3'), 'schema': 2}));
      expect(await source.reload(), isFalse);
      expect(source.name, 'v2');

      // 文件缺失：不抛异常，返回 false。
      file.deleteSync();
      expect(await source.reload(), isFalse);
      expect(source.name, 'v2');
    },
  );

  test('reload() on pathless sources returns false', () async {
    final source = RuleSource.fromMap({
      'schema': 1,
      'id': 'nopath.test',
      'base': 'https://nopath.test',
      'watch': {'direct': true},
    });
    addTearDown(source.dispose);
    expect(await source.reload(), isFalse);

    final fromText = RuleSource.fromJsonText(
      jsonEncode({
        'schema': 1,
        'id': 'nopath2.test',
        'base': 'https://nopath2.test',
        'watch': {'direct': true},
      }),
    );
    addTearDown(fromText.dispose);
    expect(await fromText.reload(), isFalse);
  });

  test('field fallback list (||) picks first non-empty value', () async {
    const html = '''<html><body>
      <div class="item"><img data-original="/a.jpg"><span class="t">One</span></div>
      <div class="item"><img src="/b.jpg"><span class="t">Two</span></div>
    </body></html>''';

    final source = RuleSource.fromMap({
      'schema': 1,
      'id': 'fb.test',
      'base': 'https://fb.test',
      'list': {
        'url': '/list',
        'items': 'div.item',
        'fields': {
          'cover': [
            {'sel': 'img', 'attr': 'data-original', 'absolute': true},
            {'sel': 'img', 'attr': 'src', 'absolute': true},
          ],
          'title': {'sel': '.t', 'text': true},
        },
      },
    }, request: (url, method, headers, body) async => _resp(html));

    final rows = jsonDecode(await source.callLatest(1)) as List;
    expect(rows, hasLength(2));
    expect(rows[0]['cover'], 'https://fb.test/a.jpg');
    expect(rows[1]['cover'], 'https://fb.test/b.jpg');
    source.dispose();
  });

  // ---------------------------------------------------------------------------
  // Step 4b：watch 提取管线
  // ---------------------------------------------------------------------------

  test('watch pipeline: regex + json extract with acceptIf and result', () async {
    const page =
        '<html><script>var player_aaaa={"url":"https://cdn.example.com/v/1.m3u8"};</script></html>';
    final requested = <String>[];
    final source = RuleSource.fromMap(
      {
        'schema': 1,
        'id': 'watch.test',
        'base': 'https://watch.test',
        'watch': {
          'url': '{url}',
          'extract': [
            {'type': 'regex', 'pattern': r'player_aaaa=(\{.*?\});'},
            {'type': 'json', 'path': r'$.url'},
          ],
          'acceptIf': r'url =~ \.m3u8',
          'result': {
            'url': r'$',
            'headers': {'Referer': '{base}/'},
          },
        },
      },
      request: (url, method, headers, body) async {
        requested.add(url);
        return _resp(page);
      },
    );

    final watch =
        jsonDecode(await source.callWatch('https://watch.test/play/1.html'))
            as Map;
    expect(watch['url'], 'https://cdn.example.com/v/1.m3u8');
    expect(watch['headers'], {'Referer': 'https://watch.test/'});
    // {url} 原样替换，不做 URL 编码。
    expect(requested, ['https://watch.test/play/1.html']);
    source.dispose();
  });

  test('watch pipeline: balancedJson handles braces inside strings', () async {
    // 字符串值里含花括号：regex 的 \{.*?\} 会截断，balancedJson 能取全。
    const page =
        '<html><script>var player_aaaa='
        '{"url":"https://cdn.example.com/v/1.m3u8","note":"a}b{c"};</script></html>';
    final source = RuleSource.fromMap({
      'schema': 1,
      'id': 'balanced.test',
      'base': 'https://balanced.test',
      'watch': {
        'url': '{url}',
        'extract': [
          {'type': 'balancedJson', 'marker': 'player_aaaa='},
          {'type': 'json', 'path': r'$.url'},
        ],
        'acceptIf': r'url =~ \.m3u8',
      },
    }, request: (url, method, headers, body) async => _resp(page));

    final watch =
        jsonDecode(await source.callWatch('https://balanced.test/p/1')) as Map;
    expect(watch['url'], 'https://cdn.example.com/v/1.m3u8');
    source.dispose();
  });

  test('watch fallback tries candidates until one is accepted', () async {
    final requested = <String>[];
    final source = RuleSource.fromMap(
      {
        'schema': 1,
        'id': 'vdm8.test',
        'base': 'https://vdm8.test',
        'watch': {
          'url': '{url}',
          'extract': [
            {'type': 'regex', 'pattern': r'"url":"(.*?)"'},
          ],
          'acceptIf': r'url =~ \.m3u8',
          'fallback': {
            'mutate': 'url',
            'replace': [
              {'pattern': r'/sid/(\d+)/', 'with': '/sid/{n}/'},
            ],
            'range': [1, 3],
          },
        },
      },
      request: (url, method, headers, body) async {
        requested.add(url);
        if (url.contains('/sid/3/')) {
          return _resp(
            '<script>var c={"url":"https://cdn3.test/v.m3u8"}</script>',
          );
        }
        if (url.contains('/sid/2/')) {
          // 提取成功但 acceptIf 拒绝（不是 m3u8）。
          return _resp(
            '<script>var c={"url":"https://cdn2.test/v.html"}</script>',
          );
        }
        // sid 1：管线第一步就无匹配。
        return _resp('<html>no player</html>');
      },
    );

    final watch =
        jsonDecode(
              await source.callWatch('https://vdm8.test/play/sid/1/nid/5.html'),
            )
            as Map;
    expect(watch['url'], 'https://cdn3.test/v.m3u8');
    expect(requested, [
      'https://vdm8.test/play/sid/1/nid/5.html',
      'https://vdm8.test/play/sid/2/nid/5.html',
      'https://vdm8.test/play/sid/3/nid/5.html',
    ]);
    source.dispose();
  });

  test('watch pipeline throws PluginLogicError when nothing is accepted', () {
    final source = RuleSource.fromMap({
      'schema': 1,
      'id': 'watch.fail',
      'base': 'https://watch.fail',
      'watch': {
        'url': '{url}',
        'extract': [
          {'type': 'regex', 'pattern': r'"url":"(.*?)"'},
        ],
        'acceptIf': r'url =~ \.m3u8',
      },
    }, request: (url, method, headers, body) async => _resp('<html></html>'));

    expect(
      () => source.callWatch('https://watch.fail/p/1'),
      throwsA(isA<PluginLogicError>()),
    );
    source.dispose();
  });

  test('rejects malformed watch rules at load time', () {
    Map<String, dynamic> rule(Map<String, dynamic> watch) => {
      'schema': 1,
      'id': 'x',
      'base': 'https://x.com',
      'watch': watch,
    };
    // 既非 direct 也非 url+extract。
    expect(
      () => RuleSource.fromMap(rule({'url': '/p'})),
      throwsA(isA<AbiError>()),
    );
    // 未知 extract 步骤类型。
    expect(
      () => RuleSource.fromMap(
        rule({
          'url': '/p',
          'extract': [
            {'type': 'xpath'},
          ],
        }),
      ),
      throwsA(isA<AbiError>()),
    );
    // 正则语法错误装载期即拒。
    expect(
      () => RuleSource.fromMap(
        rule({
          'url': '/p',
          'extract': [
            {'type': 'regex', 'pattern': '('},
          ],
        }),
      ),
      throwsA(isA<AbiError>()),
    );
    // acceptIf 只接受 "url =~ ..."。
    expect(
      () => RuleSource.fromMap(
        rule({
          'url': '/p',
          'extract': [
            {'type': 'regex', 'pattern': 'a'},
          ],
          'acceptIf': 'title =~ a',
        }),
      ),
      throwsA(isA<AbiError>()),
    );
    // acceptIf 数字等非字符串/非对象形态装载期拒绝。
    expect(
      () => RuleSource.fromMap(
        rule({
          'url': '/p',
          'extract': [
            {'type': 'regex', 'pattern': 'a'},
          ],
          'acceptIf': 1,
        }),
      ),
      throwsA(isA<AbiError>()),
    );
    // acceptIf 对象形态缺少 pattern 装载期拒绝。
    expect(
      () => RuleSource.fromMap(
        rule({
          'url': '/p',
          'extract': [
            {'type': 'regex', 'pattern': 'a'},
          ],
          'acceptIf': {'ignoreCase': true},
        }),
      ),
      throwsA(isA<AbiError>()),
    );
    // 合法对象形态（pattern + ignoreCase）可装载。
    expect(
      () => RuleSource.fromMap(
        rule({
          'url': '/p',
          'extract': [
            {'type': 'regex', 'pattern': 'a', 'ignoreCase': true},
          ],
          'acceptIf': {'pattern': r'\.M3U8', 'ignoreCase': true},
        }),
      ),
      returnsNormally,
    );
    // fallback range 超限。
    expect(
      () => RuleSource.fromMap(
        rule({
          'url': '/p',
          'extract': [
            {'type': 'regex', 'pattern': 'a'},
          ],
          'fallback': {
            'mutate': 'url',
            'replace': [
              {'pattern': r'/sid/(\d+)/', 'with': '/sid/{n}/'},
            ],
            'range': [1, 99],
          },
        }),
      ),
      throwsA(isA<AbiError>()),
    );
  });
}
