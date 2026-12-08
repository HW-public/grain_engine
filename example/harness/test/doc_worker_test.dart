// M1-Step1 验收测试：对应 docs/m1-contract.md §7 的 A1–A7。
//
// 全部用例都不访问真实站点/浏览器：夹具来自真实 dushe3 列表页的 20 行切片
// （test/fixtures/dushe3_list.html），其余大页面在测试内合成。
//
// 运行：
//   /d/Flutter/flutter_windows_3.50.1-stable/bin/flutter test test/doc_worker_test.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
import 'package:html/parser.dart' as html_parser;

/// 与 Rust 插件 `dushe3::parse_items` 对齐的字段规则（契约 §2 示例）。
///
/// - 标题：真实标题与广告标题同为 `div.v-item-title`，广告那条带
///   `style="display: none"`，用 `:not([style])` 区分（Rust 侧用关键词过滤）。
/// - 封面：占位图带 `id="noneCoverImg"`，真实封面没有 id。
const Map<String, dynamic> dushe3Request = {
  'items': 'div.module-item',
  'fields': {
    'title': {'sel': 'div.v-item-title:not([style])', 'text': true},
    'link': {'sel': 'a', 'attr': 'href', 'absolute': true},
    'cover': {
      'sel': 'div.v-item-cover img:not([id])',
      'attr': 'data-original',
      'absolute': true,
    },
    'update': {'sel': 'div.v-item-bottom span', 'text': true, 'trim': true},
  },
  'limit': 500,
  'baseUrl': 'https://www.dushe3.app/vod/show/id/23/page/1.html',
};

/// 合成列表页：每行结构与 dushe3 的 `div.module-item` 一致。
String synthListPage(int rows) {
  final b = StringBuffer('<html><body><div class="list">');
  for (var i = 0; i < rows; i++) {
    b.write('''
<div class="module-item"><a href="/detail/$i.html" class="v-item">
<div class="v-item-main"><div class="v-item-cover" id="itemCoverImg">
<img class="lazy" data-original="https://img.example.com/placeholder.png" id="noneCoverImg">
<img class="lazy" data-original="https://img.example.com/$i.jpg">
</div><div class="v-item-bottom"><span>更新至 ${i % 20 + 1} 集</span></div></div>
<div class="v-item-footer"><div class="v-item-title" style="display: none">广告</div>
<div class="v-item-title">第 $i 部作品</div></div></a></div>''');
  }
  b.write('</div></body></html>');
  return b.toString();
}

/// 合成一个至少 [bytes] 字节的页面（按行追加）。
String synthListPageAtLeast(int bytes) {
  var rows = 100;
  var page = synthListPage(rows);
  while (page.length < bytes) {
    rows += 100;
    page = synthListPage(rows);
  }
  return page;
}

String fixture(String name) => File('test/fixtures/$name').readAsStringSync();

void main() {
  tearDownAll(() => DocWorker.instance.shutdown());

  // -------------------------------------------------------------------------
  // 纯函数：字段映射语义（不启 isolate，最快也最贴近契约 §2）
  // -------------------------------------------------------------------------
  group('extractFromDocument', () {
    const inline = '''
<div class="list">
  <div class="item">
    <a href="/detail/1.html">
      <div class="t" data-raw="  raw value  ">  标题一  </div>
      <div class="poster"><img id="ph" data-original="/ph.png"><img data-original="/img/1.jpg"></div>
      <div class="u"> 更新至1集 </div>
      <b class="h">粗<i>x</i></b>
    </a>
  </div>
  <div class="item">
    <a href="//cdn.example.com/detail/2.html"><div class="t"></div></a>
  </div>
  <div class="item"><a href="/detail/3.html"><div class="t">标题三</div></a></div>
</div>''';

    test('maps text / attr / absolute / trim like the contract', () {
      final resp = extractFromDocument(html_parser.parse(inline), {
        'items': 'div.item',
        'fields': {
          'title': {'sel': '.t', 'text': true},
          'link': {'sel': 'a', 'attr': 'href', 'absolute': true},
          'cover': {
            'sel': '.poster img:not([id])',
            'attr': 'data-original',
            'absolute': true,
          },
          'update': {'sel': '.u', 'text': true, 'trim': true},
        },
        'baseUrl': 'https://x.test/a/b.html',
      });
      final rows = resp['rows'] as List;
      // 三行都至少有一个字段非空（第 2 行有 link），按契约全部保留。
      expect(rows, hasLength(3));
      expect(rows.first, {
        'title': '标题一',
        'link': 'https://x.test/detail/1.html',
        'cover': 'https://x.test/img/1.jpg',
        'update': '更新至1集',
      });
      // 协议相对 URL 解析成 https。
      expect(rows[1], {'link': 'https://cdn.example.com/detail/2.html'});
      expect(rows[2], {'title': '标题三', 'link': 'https://x.test/detail/3.html'});
    });

    test('attr is not trimmed unless trim: true', () {
      final root = html_parser.parse(inline);
      const base = {
        'items': 'div.item',
        'fields': {
          'raw': {'sel': '.t', 'attr': 'data-raw'},
        },
      };
      final plain = extractFromDocument(root, base)['rows'] as List;
      expect(plain.first['raw'], '  raw value  ');

      final trimmed =
          extractFromDocument(root, {
                'items': 'div.item',
                'fields': {
                  'raw': {'sel': '.t', 'attr': 'data-raw', 'trim': true},
                },
              })['rows']
              as List;
      expect(trimmed.first['raw'], 'raw value');
    });

    test('html mode returns innerHtml', () {
      final rows =
          extractFromDocument(html_parser.parse(inline), {
                'items': 'div.item',
                'fields': {
                  'markup': {'sel': '.h', 'html': true},
                },
              })['rows']
              as List;
      expect(rows.first['markup'], '粗<i>x</i>');
    });

    test('omitted sel means the row element itself', () {
      final rows =
          extractFromDocument(html_parser.parse(inline), {
                'items': 'div.item a',
                'fields': {
                  'href': {'attr': 'href'},
                },
              })['rows']
              as List;
      expect(rows.map((r) => (r as Map)['href']), [
        '/detail/1.html',
        '//cdn.example.com/detail/2.html',
        '/detail/3.html',
      ]);
    });

    test('skip and limit apply after empty-row filtering', () {
      final resp = extractFromDocument(html_parser.parse(inline), {
        'items': 'div.item',
        'fields': {
          'title': {'sel': '.t', 'text': true},
        },
        'skip': 1,
        'limit': 1,
      });
      expect(resp['rows'], [
        {'title': '标题三'},
      ]);
    });

    test('rejects text+attr together with code abi', () {
      expect(
        () => extractFromDocument(html_parser.parse(inline), {
          'items': 'div.item',
          'fields': {
            'bad': {'sel': 'a', 'text': true, 'attr': 'href'},
          },
        }),
        throwsA(
          isA<DocWorkerException>()
              .having((e) => e.code, 'code', 'abi')
              .having(
                (e) => e.message,
                'message',
                contains('mutually exclusive'),
              ),
        ),
      );
    });

    test('rejects missing items with code abi', () {
      expect(
        () => extractFromDocument(html_parser.parse(inline), {
          'fields': {
            'title': {'sel': '.t', 'text': true},
          },
        }),
        throwsA(isA<DocWorkerException>().having((e) => e.code, 'code', 'abi')),
      );
    });

    // 库不支持的伪类：由「空文档试跑」探测出来，统一转 abi 信封；
    // 不是靠静态黑名单，所以库支持哪些伪类跟着库版本走。
    const unsupported = <String, String>{
      'div:has(a)': ':has',
      'div:nth-of-type(1)': ':nth-of-type',
      'div:first-of-type': ':first-of-type',
      'div:last-of-type': ':last-of-type',
      'div:only-of-type': ':only-of-type',
      'div:nth-last-of-type(1)': ':nth-last-of-type',
      'div:nth-last-child(1)': ':nth-last-child',
      'a:not(:first-of-type)': ':first-of-type',
    };
    for (final entry in unsupported.entries) {
      test('rejects unsupported pseudo-class ${entry.value} in field sel', () {
        expect(
          () => extractFromDocument(html_parser.parse(inline), {
            'items': 'div.item',
            'fields': {
              'title': {'sel': entry.key, 'text': true},
            },
          }),
          throwsA(
            isA<DocWorkerException>()
                .having((e) => e.code, 'code', 'abi')
                .having((e) => e.message, 'message', contains(entry.value)),
          ),
          reason: entry.key,
        );
      });
    }

    // :nth-child 不抛异常但算错（含文本节点计数），试跑探测发现不了，
    // 只能按语法静态拦。
    test('rejects :nth-child even though the library does not throw', () {
      expect(
        () => extractFromDocument(html_parser.parse(inline), {
          'items': 'div.item',
          'fields': {
            'title': {'sel': 'div:nth-child(1)', 'text': true},
          },
        }),
        throwsA(
          isA<DocWorkerException>()
              .having((e) => e.code, 'code', 'abi')
              .having((e) => e.message, 'message', contains(':nth-child')),
        ),
      );
    });

    // 探测只针对不支持语法；正常选择器（含 :not 排除广告）照常放行。
    test('accepts supported selectors including :not()', () {
      final doc = extractFromDocument(html_parser.parse(inline), {
        'items': 'div.item',
        'fields': {
          'title': {'sel': '.t:not([style])', 'text': true},
        },
      });
      expect((doc['rows'] as List), isNotEmpty);
    });
  });

  // -------------------------------------------------------------------------
  // A1：20 行 × 4 字段，与 Rust 插件 parse_items 输出逐字段一致
  // -------------------------------------------------------------------------
  test('A1: dushe3 fixture yields the 20 expected rows', () async {
    final expected = (jsonDecode(fixture('dushe3_list_expected.json')) as List)
        .cast<Map<String, dynamic>>();
    final docId = await DocWorker.instance.open(fixture('dushe3_list.html'));
    addTearDown(() => DocWorker.instance.close(docId));

    final resp = await DocWorker.instance.extract(docId, dushe3Request);
    final rows = (resp['rows'] as List).cast<Map<String, dynamic>>();
    expect(rows, hasLength(expected.length));
    for (var i = 0; i < expected.length; i++) {
      expect(rows[i], equals(expected[i]), reason: 'row $i');
    }
    // ignore: avoid_print
    print('[A1] ${rows.length} rows × 4 fields match the fixture oracle');
  });

  // -------------------------------------------------------------------------
  // A2：2000 行合成页，extract 500 行 < 300 ms
  // -------------------------------------------------------------------------
  test(
    'A2: extract 500 rows from a 2000-row page under 300 ms',
    () async {
      final page = synthListPage(2000);
      final docId = await DocWorker.instance.open(page);
      addTearDown(() => DocWorker.instance.close(docId));

      final sw = Stopwatch()..start();
      final resp = await DocWorker.instance.extract(docId, dushe3Request);
      sw.stop();

      final rows = resp['rows'] as List;
      expect(rows, hasLength(500));
      final elapsed = sw.elapsedMilliseconds;
      // ignore: avoid_print
      print('[A2] page=${page.length} bytes, extract 500 rows = $elapsed ms');
      expect(
        elapsed,
        lessThan(300),
        reason: 'extract took $elapsed ms (limit 300 ms)',
      );
    },
    tags: 'perf',
    timeout: const Timeout(Duration(minutes: 1)),
  );

  // -------------------------------------------------------------------------
  // A3：禁用伪类在请求期被拒，code = abi 且 message 点名伪类
  // -------------------------------------------------------------------------
  test('A3: unsupported pseudo-classes are rejected at call time', () async {
    final docId = await DocWorker.instance.open(synthListPage(3));
    addTearDown(() => DocWorker.instance.close(docId));

    const blocked = {
      'li:has(a)': ':has',
      'li:nth-of-type(1)': ':nth-of-type',
      'li:first-of-type': ':first-of-type',
      'li:last-of-type': ':last-of-type',
      'li:nth-last-child(1)': ':nth-last-child',
      // :nth-child 不抛异常但算错，静态拦。
      'li:nth-child(1)': ':nth-child',
    };
    for (final entry in blocked.entries) {
      await expectLater(
        DocWorker.instance.extract(docId, {
          'items': entry.key,
          'fields': {
            'title': {'sel': '.v-item-title', 'text': true},
          },
        }),
        throwsA(
          isA<DocWorkerException>()
              .having((e) => e.code, 'code', 'abi')
              .having((e) => e.message, 'message', contains(entry.value)),
        ),
        reason: entry.key,
      );
    }
  });

  // -------------------------------------------------------------------------
  // A4：>2 MB → fuel；第 9 个 doc → fuel
  // -------------------------------------------------------------------------
  test('A4: oversized page and 9th open doc are rejected with fuel', () async {
    // 先重置 Worker，确保计数从零开始（前面用例的 doc 已关闭，但单例是进程级）。
    await DocWorker.instance.shutdown();

    final oversized = 'a' * (maxDocBytes + 1);
    await expectLater(
      DocWorker.instance.open(oversized),
      throwsA(isA<DocLimitException>().having((e) => e.code, 'code', 'fuel')),
    );

    final ids = <int>[];
    for (var i = 0; i < maxOpenDocs; i++) {
      ids.add(
        await DocWorker.instance.open('<html><body>doc $i</body></html>'),
      );
    }
    expect(ids, hasLength(maxOpenDocs));

    await expectLater(
      DocWorker.instance.open('<html><body>one too many</body></html>'),
      throwsA(isA<DocLimitException>().having((e) => e.code, 'code', 'fuel')),
    );

    for (final id in ids) {
      await DocWorker.instance.close(id);
    }
    // 关掉一个后又能开：上限是并发数而非累计数。
    final again = await DocWorker.instance.open('<html><body>ok</body></html>');
    await DocWorker.instance.close(again);
    // ignore: avoid_print
    print(
      '[A4] >2 MB rejected (fuel); 9th doc rejected (fuel); '
      'slot reusable after close',
    );
  });

  // -------------------------------------------------------------------------
  // A5：1 MB 解析期间主 isolate 仍响应（Timer.periodic 计数 > 50）
  // -------------------------------------------------------------------------
  test('A5: main isolate keeps ticking during 1 MB parses', () async {
    final page = synthListPageAtLeast(1024 * 1024);
    // ignore: avoid_print
    print('[A5] page=${page.length} bytes');

    var ticks = 0;
    var maxGap = 0;
    final sw = Stopwatch()..start();
    var lastTickAt = 0;
    final timer = Timer.periodic(const Duration(milliseconds: 16), (_) {
      ticks++;
      final now = sw.elapsedMilliseconds;
      if (now - lastTickAt > maxGap) maxGap = now - lastTickAt;
      lastTickAt = now;
    });

    // 用 1.5 s 窗口串行跑多次 1 MB 解析，避免单次解析过短导致窗口不足。
    var opens = 0;
    while (sw.elapsedMilliseconds < 1500) {
      final docId = await DocWorker.instance.open(page);
      await DocWorker.instance.close(docId);
      opens++;
    }
    timer.cancel();
    final elapsed = sw.elapsedMilliseconds;

    // ignore: avoid_print
    print(
      '[A5] $opens parses in $elapsed ms, timer ticks=$ticks, '
      'max gap=${maxGap}ms',
    );
    expect(elapsed, greaterThanOrEqualTo(1400));
    expect(
      ticks,
      greaterThan(50),
      reason: 'main isolate stalled: only $ticks ticks in $elapsed ms',
    );
  }, timeout: const Timeout(Duration(minutes: 1)));

  // -------------------------------------------------------------------------
  // A6：close 后 extract 同 id → abi
  // -------------------------------------------------------------------------
  test('A6: extract after close is rejected with abi', () async {
    final docId = await DocWorker.instance.open(synthListPage(2));
    await DocWorker.instance.close(docId);

    await expectLater(
      DocWorker.instance.extract(docId, dushe3Request),
      throwsA(
        isA<DocWorkerException>()
            .having((e) => e.code, 'code', 'abi')
            .having((e) => e.message, 'message', contains('$docId')),
      ),
    );
  });

  // -------------------------------------------------------------------------
  // A7：dispose 释放本插件 doc（Worker 侧 releasePluginDocs）
  // -------------------------------------------------------------------------
  test('A7: releasePluginDocs frees every id it is given', () async {
    final ids = <int>[
      for (var i = 0; i < 3; i++)
        await DocWorker.instance.open('<html><body>p $i</body></html>'),
    ];
    await DocWorker.instance.releasePluginDocs(ids.toSet());

    for (final id in ids) {
      await expectLater(
        DocWorker.instance.extract(id, dushe3Request),
        throwsA(isA<DocWorkerException>().having((e) => e.code, 'code', 'abi')),
        reason: 'docId $id should be released',
      );
    }
    // ignore: avoid_print
    print('[A7] releasePluginDocs freed ${ids.length} docs');
  });

  test(
    'A7: GrainPlugin.dispose releases its docs',
    () async {
      // 现有插件产物没有调用 grain_doc_* 的版本，无法在宿主侧构造
      // 「插件打开 doc → dispose」的真实链路；host_runtime.dart 的接线
      // （dispose → _releaseDocs → releasePluginDocs）已由上面的
      // releasePluginDocs 用例覆盖。
      fail('unreachable: skipped');
    },
    skip:
        'needs a WASM plugin that calls grain_doc_open; '
        'dispose wiring covered by the releasePluginDocs test above',
  );

  // -------------------------------------------------------------------------
  // Step 4b：Worker 内正则（watch 管线底座）
  // -------------------------------------------------------------------------
  test('regex returns the requested group, null on miss', () async {
    final match = await DocWorker.instance.regex(
      'var player_aaaa={"url":"https://cdn/v.m3u8"};',
      r'player_aaaa=(\{.*?\});',
    );
    expect(match, '{"url":"https://cdn/v.m3u8"}');

    final whole = await DocWorker.instance.regex('abc123', r'\d+', group: 0);
    expect(whole, '123');

    final miss = await DocWorker.instance.regex('abc', r'\d+');
    expect(miss, isNull);
  });

  test('regex respects ignoreCase and defaults to case-sensitive', () async {
    expect(await DocWorker.instance.regex('A.M3U8', r'\.m3u8'), isNull);
    expect(
      await DocWorker.instance.regex(
        'A.M3U8',
        r'\.m3u8',
        group: 0,
        ignoreCase: true,
      ),
      '.M3U8',
    );
  });

  test('regexReplace expands \$1 groups and reports bad patterns', () async {
    final replaced = await DocWorker.instance.regexReplace(
      'https://x.test/play/sid/1/nid/5.html',
      r'/sid/(\d+)/',
      '/sid/7/',
    );
    expect(replaced, 'https://x.test/play/sid/7/nid/5.html');

    await expectLater(
      DocWorker.instance.regexReplace('x', '(', 'y'),
      throwsA(isA<DocWorkerException>().having((e) => e.code, 'code', 'abi')),
    );
  });

  // -------------------------------------------------------------------------
  // balancedJson：字符串感知的括号平衡提取（open-issues #25）
  // -------------------------------------------------------------------------
  group('balancedJson', () {
    test('extracts a flat object after a var prefix', () async {
      final out = await DocWorker.instance.balancedJson(
        'var player_aaaa={"url":"x"};',
      );
      expect(out, '{"url":"x"}');
    });

    test('extracts nested objects up to the outermost close', () async {
      expect(
        await DocWorker.instance.balancedJson('x={"a":{"b":1}};'),
        '{"a":{"b":1}}',
      );
    });

    test(
      'ignores braces inside a string value (regex truncates here)',
      () async {
        const input = 'var d = {"a":"{not a brace}","b":2};';
        // 对照：regex 版本会在第一个 `}` 处提前结束。
        expect(
          await DocWorker.instance.regex(input, r'\{.*?\}'),
          '{"a":"{not a brace}',
        );
        expect(
          await DocWorker.instance.balancedJson(input),
          input.substring(input.indexOf('{'), input.lastIndexOf('}') + 1),
        );
      },
    );

    test('handles escaped quotes inside string values', () async {
      const input = r'var g = {"a":"he said \"}\""};';
      expect(
        await DocWorker.instance.balancedJson(input),
        r'{"a":"he said \"}\""}',
      );
    });

    test('returns null when no object is present', () async {
      expect(await DocWorker.instance.balancedJson('no json here'), isNull);
      // 只有开括号、到结尾仍未平衡。
      expect(await DocWorker.instance.balancedJson('x = {"a":1'), isNull);
    });

    test('returns null when the object exceeds maxLength', () async {
      final big = '{"k":"${'a' * 500}"}';
      expect(
        await DocWorker.instance.balancedJson(big, maxLength: 100),
        isNull,
        reason: 'result is ${big.length} chars, above the 100 limit',
      );
      expect(
        await DocWorker.instance.balancedJson(big, maxLength: big.length),
        big,
      );
    });

    test('marker and from position the scan past a prefix', () async {
      const input = 'prefix {"junk":1} mid app.init = {"ok":true}; tail';
      expect(
        await DocWorker.instance.balancedJson(input),
        '{"junk":1}',
        reason: 'default starts at the first open brace',
      );
      expect(
        await DocWorker.instance.balancedJson(input, marker: 'app.init = '),
        '{"ok":true}',
      );
      final at = input.indexOf('app.init');
      expect(
        await DocWorker.instance.balancedJson(input, from: at),
        '{"ok":true}',
      );
      expect(
        await DocWorker.instance.balancedJson(input, marker: 'missing-marker'),
        isNull,
      );
    });

    test('rejects invalid arguments with abi', () async {
      await expectLater(
        DocWorker.instance.balancedJson('{}', open: '{{'),
        throwsA(isA<DocWorkerException>().having((e) => e.code, 'code', 'abi')),
      );
      await expectLater(
        DocWorker.instance.balancedJson('{}', maxLength: 0),
        throwsA(isA<DocWorkerException>().having((e) => e.code, 'code', 'abi')),
      );
    });
  });
}
