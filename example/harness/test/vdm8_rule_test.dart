import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

/// 与真实站点同构的最新列表页：每部作品一个 <li>，内含 div.show_play；
/// 混入了不含 show_play 的导航 <li>，规则按 div.show_play 取行应将其排除。
const _listHtml = '''
<html><body>
<ul class="show_list">
  <li><a href="/vod/type/id/24.html">电视剧</a></li>
  <li>
    <div class="show_play">
      <a href="/vod/detail/id/gjqt.html" class="tcl-img" title="古剑奇谭">
        <div class="tc_img img_wrapper lazyload" data-original="/upload/vod/gjqt.jpg"></div>
        <p class="tc_wz">更新至12集</p>
      </a>
    </div>
    <div class="name"><a href="/vod/detail/id/gjqt.html">古剑奇谭</a></div>
  </li>
  <li>
    <div class="show_play">
      <a href="https://www.vdm8.com/vod/detail/id/qrq.html" class="tcl-img" title="犬夜叉">
        <div class="tc_img img_wrapper lazyload" data-original="//img.vdm8.com/qrq.jpg"></div>
        <p class="tc_wz">全167集</p>
      </a>
    </div>
    <div class="name"><a href="/vod/detail/id/qrq.html">犬夜叉</a></div>
  </li>
</ul>
</body></html>''';

/// 搜索页：div.result_list 块；result_title 锚点内带 <em> 高亮标签。
const _searchHtml = '''
<html><body>
<div class="result_list">
  <div class="result_img">
    <a href="/vod/detail/id/hyrz.html" title="火影忍者">
      <img data-original="/upload/vod/hyrz.jpg">
    </a>
  </div>
  <div class="result_title">
    <a href="/vod/detail/id/hyrz.html"><em>火影</em>忍者：佐助VS鸣人</a>
  </div>
  <li>状态：<span>HD全集</span></li>
</div>
</body></html>''';

/// 详情页：h1 锚点 title、meta description、data-original 封面、
/// 两条线路（sid 1/2）的播放锚点；sid 2 的锚点无文本、靠 title 属性回退。
const _detailHtml = '''
<html><head>
<meta name="description" content="背负著斩妖除魔命运的少年与少女的冒险物语。">
</head><body>
<h1 class="l"><a href="/vod/detail/id/gjqt.html" title="古剑奇谭">古剑奇谭</a></h1>
<div class="pic"><img data-original="/upload/vod/gjqt.jpg"></div>
<div class="play_list">
  <a href="/vod/play/id/gjqt/sid/1/nid/1.html">第01集</a>
  <a href="/vod/play/id/gjqt/sid/1/nid/2.html">第02集</a>
  <a href="/vod/play/id/gjqt/sid/2/nid/1.html" title="线路2 第01集"></a>
</div>
</body></html>''';

String _watchHtml(String url) =>
    '<html><body><script>var player_aaaa='
    '{"flag":"1","encrypt":0,"url":"$url","parse":0};</script></body></html>';

/// 真实站点形状：player_aaaa 内含嵌套对象 `vod_data`，且字符串值里有花括号。
/// 曾用非贪婪正则 `\{.*?\}` 时会在内层 `}` 处截断（840 字节 vs 真实 1090），
/// jsonDecode 失败 → watch 全部候选失效。balancedJson 修复后应能取全。
String _nestedWatchHtml(String url) =>
    '<html><body><script>var player_aaaa='
    '{"flag":"1","from":"ffzy","vod_data":{"sid":2,"note":"a}b{c"},'
    '"url":"$url","parse":0};</script></body></html>';

GrainHttpResponse _resp(String body) => GrainHttpResponse(
  statusCode: 200,
  headers: const {'content-type': 'text/html'},
  body: body,
  charset: 'utf-8',
);

RuleSource _source(
  Future<GrainHttpResponse> Function(String url, Map<String, dynamic>? headers)
  handler,
) {
  return RuleSource.fromJsonText(
    File('rules/vdm8.json').readAsStringSync(),
    request: (url, method, headers, body) => handler(url, headers),
  );
}

void main() {
  test('vdm8 rule: metadata and base', () {
    final source = _source((url, headers) async => _resp(''));
    addTearDown(source.dispose);
    final meta = jsonDecode(source.metadata) as Map;
    expect(meta['name'], 'V动漫');
    expect(meta['package'], 'vdm8.com');
    expect(meta['webSite'], 'https://www.vdm8.com');
    expect(meta['type'], 'bangumi');
  });

  test('latest: rows scoped to show_play, fields absolutized', () async {
    final urls = <String>[];
    final seenHeaders = <Map<String, dynamic>?>[];
    final source = _source((url, headers) async {
      urls.add(url);
      seenHeaders.add(headers);
      return _resp(_listHtml);
    });
    addTearDown(source.dispose);

    final rows = jsonDecode(await source.callLatest(2)) as List;
    expect(urls.single, 'https://www.vdm8.com/vod/show/id/23/page/2.html');
    // 顶层 headers：桌面 UA + Referer。
    expect(seenHeaders.single?['User-Agent'], _ua);
    expect(seenHeaders.single?['Referer'], 'https://www.vdm8.com/');

    // 导航 <li> 被排除，只余两个 show_play 块。
    expect(rows, hasLength(2));
    expect(rows[0], {
      'title': '古剑奇谭',
      'url': 'https://www.vdm8.com/vod/detail/id/gjqt.html',
      'cover': 'https://www.vdm8.com/upload/vod/gjqt.jpg',
      'update': '更新至12集',
    });
    // 协议相对封面 //img... 按 base scheme 补全。
    expect(rows[1], {
      'title': '犬夜叉',
      'url': 'https://www.vdm8.com/vod/detail/id/qrq.html',
      'cover': 'https://img.vdm8.com/qrq.jpg',
      'update': '全167集',
    });
  });

  test('search: keyword URL-encoded, rows from result_list', () async {
    final urls = <String>[];
    final source = _source((url, headers) async {
      urls.add(url);
      return _resp(_searchHtml);
    });
    addTearDown(source.dispose);

    final rows = jsonDecode(await source.callSearch('火影忍者')) as List;
    expect(
      urls.single,
      'https://www.vdm8.com/vod/search.html?wd=%E7%81%AB%E5%BD%B1%E5%BF%8D%E8%80%85',
    );
    expect(rows, hasLength(1));
    // <em> 高亮标签被剥掉，文本拼接完整。
    expect(rows[0], {
      'title': '火影忍者：佐助VS鸣人',
      'url': 'https://www.vdm8.com/vod/detail/id/hyrz.html',
      'cover': 'https://www.vdm8.com/upload/vod/hyrz.jpg',
      'update': 'HD全集',
    });
  });

  test('detail: title/cover/description/episodes', () async {
    final urls = <String>[];
    final source = _source((url, headers) async {
      urls.add(url);
      return _resp(_detailHtml);
    });
    addTearDown(source.dispose);

    // detail 模板是 "{url}"（原样替换）：list/search 产出的绝对 URL 直接回喂。
    const detailUrl = 'https://www.vdm8.com/vod/detail/id/gjqt.html';
    final detail = jsonDecode(await source.callDetail(detailUrl)) as Map;
    expect(urls.single, detailUrl);
    expect(detail['title'], '古剑奇谭');
    expect(detail['cover'], 'https://www.vdm8.com/upload/vod/gjqt.jpg');
    expect(detail['description'], '背负著斩妖除魔命运的少年与少女的冒险物语。');

    final episodes = detail['episodes'] as List;
    // 规则未实现 TS 的「只取第一个 sid」过滤，两条线路全部返回（见任务偏差说明）。
    expect(episodes, hasLength(3));
    expect(episodes[0], {
      'title': '第01集',
      'url': 'https://www.vdm8.com/vod/play/id/gjqt/sid/1/nid/1.html',
    });
    // 锚点无文本时回退 title 属性。
    expect(episodes[2], {
      'title': '线路2 第01集',
      'url': 'https://www.vdm8.com/vod/play/id/gjqt/sid/2/nid/1.html',
    });
  });

  test(
    'watch: happy path extracts player_aaaa url with result headers',
    () async {
      final urls = <String>[];
      final source = _source((url, headers) async {
        urls.add(url);
        return _resp(_watchHtml('https://cdn.ppqrrs.com/hls/1/index.m3u8'));
      });
      addTearDown(source.dispose);

      const episode = 'https://www.vdm8.com/vod/play/id/gjqt/sid/1/nid/1.html';
      final watch = jsonDecode(await source.callWatch(episode)) as Map;
      expect(watch['url'], 'https://cdn.ppqrrs.com/hls/1/index.m3u8');
      expect(watch['headers'], {
        'User-Agent': _ua,
        'Referer': 'https://www.vdm8.com/',
      });
      // {url} 原样替换不编码；首个候选即被接受，只请求一次。
      expect(urls, [episode]);
    },
  );

  test('watch: nested player_aaaa (real page shape) still extracts', () async {
    final source = _source((url, headers) async {
      return _resp(_nestedWatchHtml('https://cdn.ppqrrs.com/hls/9/index.m3u8'));
    });
    addTearDown(source.dispose);

    // 回归：非贪婪正则会截断在内层 }，balancedJson 才能取到完整对象。
    final watch =
        jsonDecode(
              await source.callWatch(
                'https://www.vdm8.com/vod/play/id/gjqt/sid/2/nid/1.html',
              ),
            )
            as Map;
    expect(watch['url'], 'https://cdn.ppqrrs.com/hls/9/index.m3u8');
  });

  test('watch: fallback walks sid range until acceptIf passes', () async {
    final urls = <String>[];
    final source = _source((url, headers) async {
      urls.add(url);
      if (url.contains('/sid/1/')) {
        // 提取失败：页面没有 player_aaaa。
        return _resp('<html><body>no player</body></html>');
      }
      if (url.contains('/sid/2/')) {
        // 提取成功但 acceptIf 拒绝（分享页不是媒体直链）。
        return _resp(_watchHtml('https://vip.ffzy-plays.com/share/abc123'));
      }
      if (url.contains('/sid/3/')) {
        // 大写扩展名：acceptIf 的 ignoreCase 放行。
        return _resp(_watchHtml('https://cdn3.example.com/v/3.M3U8'));
      }
      return _resp(_watchHtml('https://cdn3.example.com/v/3.m3u8'));
    });
    addTearDown(source.dispose);

    final watch =
        jsonDecode(
              await source.callWatch(
                'https://www.vdm8.com/vod/play/id/gjqt/sid/2/nid/5.html',
              ),
            )
            as Map;
    expect(watch['url'], 'https://cdn3.example.com/v/3.M3U8');
    // 先试原始 URL（sid=2，acceptIf 拒绝），再按 range 展开 sid 1..8
    // （sid 2 已试过被去重），提取失败/校验拒绝不终止。
    expect(urls, [
      'https://www.vdm8.com/vod/play/id/gjqt/sid/2/nid/5.html',
      'https://www.vdm8.com/vod/play/id/gjqt/sid/1/nid/5.html',
      'https://www.vdm8.com/vod/play/id/gjqt/sid/3/nid/5.html',
    ]);
  });

  test('watch: throws PluginLogicError when every candidate fails', () {
    final source = _source(
      (url, headers) async =>
          _resp(_watchHtml('https://vip.ffzy-plays.com/share/abc123')),
    );
    addTearDown(source.dispose);

    expect(
      () => source.callWatch(
        'https://www.vdm8.com/vod/play/id/gjqt/sid/1/nid/1.html',
      ),
      throwsA(isA<PluginLogicError>()),
    );
  });
}
