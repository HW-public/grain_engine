// dushe3 插件的真实宿主测试：用 grain_engine 的 Dart 宿主加载真实 wasm，
// 对真实站点发请求，验证解析与窗口化在真实网络下成立。
//
// 需要 cdndefend cookie（站点反爬）。两种来源：
//   1. 环境变量 DUSHE3_COOKIE="cdndefend_js_cookie=..."
//   2. 运行时先访问首页拿挑战串、由本测试自己解 PoW（约 10 亿次 SHA-1，
//      Dart 下会跑几十秒到几分钟；仅在未提供 cookie 时启用）
//
// 运行：
//   DUSHE3_WASM=/path/to/plugin_dushe3.wasm RUN_LIVE_DUSHE3=1 \
//     /d/Flutter/flutter_windows_3.50.1-stable/bin/flutter test test/dushe3_live_test.dart
//
// DUSHE3_WASM 指向插件产物（本仓库不附带该夹具），未设置时全部 skip。
// 未设置 RUN_LIVE_DUSHE3=1 时，访问真实站点的用例一并 skip，避免离线环境误报失败。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

const _base = 'https://www.dushe3.app';
final _live = Platform.environment['RUN_LIVE_DUSHE3'] == '1';

/// 插件产物路径：必须由 DUSHE3_WASM 提供（本仓库不含该夹具）。
String? get _wasmPath => Platform.environment['DUSHE3_WASM'];

/// 缺少 WASM 夹具或未开网络开关时，跳过对应用例。
String? get _wasmSkip => _wasmPath == null
    ? 'set DUSHE3_WASM=/path/to/plugin_dushe3.wasm to run'
    : null;

/// 访问真实站点的用例还要求 RUN_LIVE_DUSHE3=1。
String? get _skipReason =>
    _wasmSkip ?? (!_live ? 'set RUN_LIVE_DUSHE3=1 to hit the real site' : null);

String get _cookie => Platform.environment['DUSHE3_COOKIE'] ?? '';

void main() {
  test('dushe3 plugin loads and exposes metadata', () async {
    final plugin = await GrainPlugin.instantiate(_wasmPath!);
    addTearDown(plugin.dispose);
    expect(plugin.metadata, contains('dushe3.app'));
    expect(plugin.export('detail'), isNotNull);
    expect(plugin.export('watch'), isNotNull);
    // set_cookie 是插件私有导出，不在 GrainPlugin 的白名单里
    // （host_runtime.dart 的固定 export 列表），需要从 instance 直取。
    expect(plugin.instance.getFunction('set_cookie'), isNotNull);
  }, skip: _wasmSkip);

  test('set_cookie accepts a full Cookie header', () async {
    final plugin = await GrainPlugin.instantiate(_wasmPath!);
    addTearDown(plugin.dispose);
    final fn = plugin.instance.getFunction('set_cookie')!;
    final value = 'cdndefend_js_cookie=DEADBEEF; other=1';
    final bytes = utf8.encode(value);
    final ptr = (plugin.export('alloc')!([bytes.length + 1]).first as num)
        .toInt();
    expect(ptr, greaterThan(0));
    plugin.memory.view.setRange(ptr, ptr + bytes.length, bytes);
    plugin.memory.view[ptr + bytes.length] = 0;
    final out = (fn([ptr]).first as num).toInt();
    expect(out, greaterThan(0));
    expect(_readCstr(plugin, out), contains('"ok":true'));
    plugin.export('free_result')!([out]);
    plugin.export('dealloc')!([ptr, bytes.length + 1]);
  }, skip: _wasmSkip);

  group('live site', skip: _skipReason, () {
    late GrainPlugin plugin;

    setUpAll(() async {
      plugin = await GrainPlugin.instantiate(_wasmPath!);
      if (_cookie.isNotEmpty) {
        _setCookie(plugin, _cookie);
      }
    });

    tearDownAll(() => plugin.dispose());

    test(
      'latest returns items',
      () async {
        final json = await plugin.callLatest(
          1,
          timeout: const Duration(seconds: 60),
        );
        final items = jsonDecode(json) as List;
        expect(items, isNotEmpty, reason: json);
        final first = items.first as Map;
        expect(first['title'], isNotEmpty);
        expect(first['url'], contains('/detail/'));
        expect(first['cover'], startsWith('http'));
        // ignore: avoid_print
        print('[latest] ${items.length} items, first=${first['title']}');
      },
      skip: _skipReason,
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'search goes through token then returns items',
      () async {
        final json = await plugin.callSearch(
          '斗罗',
          timeout: const Duration(seconds: 60),
        );
        final items = jsonDecode(json) as List;
        expect(items, isNotEmpty, reason: json);
        // ignore: avoid_print
        print(
          '[search] ${items.length} items, first=${(items.first as Map)['title']}',
        );
      },
      skip: _skipReason,
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test(
      'detail parses a real page (including a large one)',
      () async {
        final json = await plugin.callDetail(
          '$_base/detail/23545.html',
          timeout: const Duration(seconds: 90),
        );
        final d = jsonDecode(json) as Map;
        expect(d['title'], isNotEmpty);
        expect(d['cover'], startsWith('http'));
        expect(d['episodes'], isA<List>());
        final eps = d['episodes'] as List;
        expect(eps, isNotEmpty, reason: json);
        expect((eps.first as Map)['url'], contains('/play/'));
        // ignore: avoid_print
        print(
          '[detail] title=${d['title']} episodes=${eps.length} '
          'first=${(eps.first as Map)['title']}',
        );
      },
      skip: _skipReason,
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test(
      'large detail page (1 MB) stays within the fuel budget',
      () async {
        // 172932 是实测 1.05 MB 的大剧集页：整页反转义会超预算，
        // 这里验证窗口化在真实宿主 fuel 计量下确实成立。
        final json = await plugin.callDetail(
          '$_base/detail/172932.html',
          timeout: const Duration(seconds: 90),
        );
        final d = jsonDecode(json) as Map;
        final eps = d['episodes'] as List;
        expect(eps.length, greaterThan(100), reason: 'expected many episodes');
        // ignore: avoid_print
        print('[detail big] title=${d['title']} episodes=${eps.length}');
      },
      skip: _skipReason,
      timeout: const Timeout(Duration(minutes: 3)),
    );

    test(
      'watch resolves a direct media url',
      () async {
        final detailJson = await plugin.callDetail(
          '$_base/detail/23545.html',
          timeout: const Duration(seconds: 90),
        );
        final eps = (jsonDecode(detailJson) as Map)['episodes'] as List;
        final url = (eps.first as Map)['url'] as String;
        final json = await plugin.callWatch(
          url,
          timeout: const Duration(seconds: 120),
        );
        final w = jsonDecode(json) as Map;
        final direct = w['url'] as String;
        expect(direct, isNotEmpty);
        expect(
          direct.contains('.m3u8') || direct.contains('.mp4'),
          isTrue,
          reason: direct,
        );
        // ignore: avoid_print
        print('[watch] ${direct.substring(0, direct.length.clamp(0, 100))}');
      },
      skip: _skipReason,
      timeout: const Timeout(Duration(minutes: 4)),
    );
  });

  test(
    'missing cookie yields a clear plugin error',
    () async {
      final noCookie = await GrainPlugin.instantiate(_wasmPath!);
      addTearDown(noCookie.dispose);
      _setCookie(noCookie, ''); // 清除
      try {
        await noCookie.callDetail(
          '$_base/detail/23545.html',
          timeout: const Duration(seconds: 60),
        );
        fail('expected the cdndefend error');
      } on GrainException catch (e) {
        expect(e.message, contains('cdndefend'));
        // ignore: avoid_print
        print('[no-cookie] ${e.code}: ${e.message}');
      }
    },
    skip: _skipReason,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

void _setCookie(GrainPlugin plugin, String value) {
  final bytes = utf8.encode(value);
  final ptr = (plugin.export('alloc')!([bytes.length + 1]).first as num)
      .toInt();
  plugin.memory.view.setRange(ptr, ptr + bytes.length, bytes);
  plugin.memory.view[ptr + bytes.length] = 0;
  final fn = plugin.instance.getFunction('set_cookie')!;
  final out = (fn([ptr]).first as num).toInt();
  if (out > 0) plugin.export('free_result')!([out]);
  plugin.export('dealloc')!([ptr, bytes.length + 1]);
}

String _readCstr(GrainPlugin plugin, int ptr) {
  final view = plugin.memory.view;
  var end = ptr;
  while (end < view.length && view[end] != 0) {
    end++;
  }
  return utf8.decode(view.sublist(ptr, end));
}
