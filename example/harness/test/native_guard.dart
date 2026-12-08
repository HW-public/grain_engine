// 真 wasm 测试的「原生库可用性」守卫。
//
// 这些测试要通过 grain_wasm 的 frb 绑定真正装载 wasm 模块，必须有可加载的
// 原生库：Windows 是 native/windows-x64/grain_wasm_dart.dll，Android 是随包
// 的 .so。仓库**不**带 Linux / macOS 的原生库，所以在 GitHub Actions 的
// ubuntu-latest 上它们必然加载失败。
//
// 以前 CI 用 `flutter test test/` 跑全部测试，于是这些真 wasm 测试在 Linux
// 上全红（fb891ee 起）。正确做法是让它们在「无原生库」的平台上干净 skip，
// 而不是 fail——纯 Dart 测试（doc_worker / response_decoder / http_session /
// maccms / rule 等）仍然照跑。
//
// 用法：
//   import 'native_guard.dart';
//   test('...', () async { ... }, skip: nativeSkipReason);

import 'dart:io';

/// 传 `test(skip:)` 的原因串；原生库可用的平台返回 null（不 skip）。
///
/// 平台级判定即可覆盖 CI 场景，且能在 `test(skip:)` 里同步使用（`skip:` 在
/// `main()` 收集用例时求值，不能 await）。真加载失败时测试仍会给出明确错误。
String? get nativeSkipReason {
  if (Platform.isWindows || Platform.isAndroid) return null;
  return 'needs the grain_wasm native library (only Windows/Android ship it; '
      'this platform has none)';
}
