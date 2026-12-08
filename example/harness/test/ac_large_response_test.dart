// 响应体超过 guest 初始 event_wait 缓冲（64 KiB）时必须完整送达。
//
// 背景：off-main 路径的 `grain_event_wait` 在原生层应答。旧实现在判容量之前
// 就把响应从 `EVENT_RESPONSES` 里 remove 了，于是容量不足返回 -1 时响应已丢，
// guest 按约定翻倍缓冲重试只拿到"未完成"（None→0），pump 查不到在途宿主工作，
// 最终挂到超时。所有 >64 KiB 的响应都中招——不是某个站点特有。
//
// 这里用 WAT 写一个**真正遵守 -1 翻倍协议**的 guest（与 PDK / dushe3 的
// rawhttp.rs 同款：64 KiB 起、收到 -1 就翻倍）。共享的 acProbeWasm fixture
// 的 poll() 不处理 -1，测不了这条链路，故不复用。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';
import 'package:grain_engine/src/grain_wasm/src/rust/api.dart' as api;
import 'package:grain_engine/src/native_bootstrap.dart'
    show ensureBundledGrainWasmNative;

import 'native_guard.dart';

// 内存 40 页 = 2.5 MiB。结果缓冲在 8192，请求 JSON 在 256，alloc 返回 512。
// take_result 在单个 poll 内循环 event_wait：n>0 写入并返回；n==-1 翻倍后重试；
// n==0 pending；其它（-2…）写 abi 信封返回。这与 PDK 的翻倍语义一致。
const _wat = r'''
(module
  (import "grain" "grain_http_request" (func $req (param i32 i32) (result i32)))
  (import "grain" "grain_event_wait" (func $wait (param i32 i32 i32) (result i32)))
  (memory (export "memory") 40)
  (global $h (mut i32) (i32.const 0))
  (data (i32.const 256) "{\"url\":\"")
  (data (i32.const 512) "URLHERE")
  (data (i32.const 1200) "\",\"method\":\"GET\"}")
  (data (i32.const 900000) "{\"code\":\"abi\",\"message\":\"wa buf\"}")

  ;; 把 NUL 结尾的 src 拷到 dst，返回 dst 结束位置。
  (func $copyz (param $dst i32) (param $src i32) (result i32)
    (local $c i32)
    (block $done (loop $l
      (local.set $c (i32.load8_u (local.get $src)))
      (br_if $done (i32.eqz (local.get $c)))
      (i32.store8 (local.get $dst) (local.get $c))
      (local.set $dst (i32.add (local.get $dst) (i32.const 1)))
      (local.set $src (i32.add (local.get $src) (i32.const 1)))
      (br $l)))
    (local.get $dst))

  (func (export "alloc") (param i32) (result i32) (i32.const 512))
  (func (export "dealloc") (param i32 i32))
  (func (export "free_result") (param i32))

  (func (export "search") (param $kw i32) (result i32)
    (local $p i32)
    ;; 请求 JSON：前缀 + URL + 后缀
    (local.set $p (call $copyz (i32.const 256) (i32.const 256)))  ;; 前缀自带起点
    (local.set $p (call $copyz (local.get $p) (local.get $kw)))    ;; URL 来自宿主写入
    (local.set $p (call $copyz (local.get $p) (i32.const 1200)))   ;; 后缀
    (global.set $h (call $req (i32.const 256) (i32.sub (local.get $p) (i32.const 256))))
    (i32.const 1))

  (func (export "take_result") (param $hh i32) (result i32)
    (local $cap i32)
    (local $n i32)
    (local.set $cap (i32.const 65536))
    (block $out (loop $l
      (local.set $n (call $wait (global.get $h) (i32.const 8192) (local.get $cap)))
      ;; n > 0：写入成功，NUL 结尾后返回缓冲指针
      (if (i32.gt_s (local.get $n) (i32.const 0))
        (then
          (i32.store8 (i32.add (i32.const 8192) (local.get $n)) (i32.const 0))
          (return (i32.const 8192))))
      ;; n == -1：翻倍重试
      (if (i32.eq (local.get $n) (i32.const -1))
        (then
          (local.set $cap (i32.mul (local.get $cap) (i32.const 2)))
          (if (i32.gt_u (i32.add (local.get $cap) (i32.const 8192)) (i32.const 2621440))
            (then (return (i32.const 900000))))
          (br $l)))
      ;; n == 0：pending
      (if (i32.eqz (local.get $n)) (then (return (i32.const 0))))
      ;; 其它（-2 等）：abi 错误
      (return (i32.const 900000))))
    (i32.const 0))

  (func (export "last_error") (result i32) (i32.const 0)))
''';

void main() {
  late HttpServer server;

  setUpAll(ensureBundledGrainWasmNative);

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      final kb = switch (path) {
        '/kb1' => 1,
        '/kb250' => 250,
        '/kb1024' => 1024,
        _ => 0,
      };
      if (kb == 0) {
        req.response.statusCode = HttpStatus.notFound;
        req.response.write('nope');
      } else {
        req.response.write('x' * (kb * 1024));
      }
      await req.response.close();
    });
  });

  tearDown(() => server.close(force: true));

  Future<String> fetch(String path) async {
    final url = 'http://127.0.0.1:${server.port}$path';
    final bytes = await api.parseWatFormat(
      wat: _wat.replaceAll('URLHERE', url),
    );
    final file = File('${Directory.systemTemp.path}/ac_large_$pid.wasm')
      ..writeAsBytesSync(bytes);
    final plugin = await GrainPlugin.instantiate(
      file.path,
      allowPrivateNetwork: true,
    );
    try {
      return await plugin.callSearch(url, timeout: const Duration(seconds: 20));
    } finally {
      plugin.dispose();
      if (file.existsSync()) file.deleteSync();
    }
  }

  for (final (path, size) in const [
    ('/kb1', 1024),
    ('/kb250', 250 * 1024),
    ('/kb1024', 1024 * 1024),
  ]) {
    test(
      'off-main delivers a $size-byte body intact',
      () async {
        final raw = await fetch(path);
        final env = jsonDecode(raw) as Map;
        expect(env['status'], 200);
        expect((env['body'] as String).length, size);
      },
      timeout: const Timeout(Duration(seconds: 60)),
      skip: nativeSkipReason,
    );
  }
}
