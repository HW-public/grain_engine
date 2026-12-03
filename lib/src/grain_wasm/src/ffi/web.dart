// ignore_for_file: deprecated_member_use
import 'dart:js_interop' as js_util;
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:grain_engine/src/grain_wasm/src/ffi.dart';
import 'package:web/web.dart' as web;

Future<GrainWasmDart> createWrapperImpl(ExternalLibrary module) =>
    throw UnimplementedError();

ExternalLibrary localTestingLibraryImpl() => throw UnimplementedError();

ExternalLibrary createLibraryImpl() {
  // TODO add web support. See:
  // https://github.com/fzyzcjy/flutter_rust_bridge/blob/master/frb_example/with_flutter/lib/ffi.web.dart
  throw UnsupportedError('Web support is not provided yet.');
}

Future<void> setUpLibraryImpl({required bool features, required bool wasi}) {
  return Future.wait([
    if (features) _setUpWasmFeatureDetect(),
    if (wasi) _setUpBrowserWasiShim(),
  ]);
}

Future<void>? _setUpFeatureDetectFuture;
Future<void>? _setUpBrowserWasiShimFuture;

Future<void> _setUpWasmFeatureDetect() {
  if (js_util.globalContext.has('wasmFeatureDetect')) {
    return Future.value();
  }
  return _setUpFeatureDetectFuture ??= _injectSrcScript(
    kIsFlutter
        ? './assets/packages/grain_engine/lib/assets/wasm-feature-detect.js'
        : './packages/grain_engine/assets/wasm-feature-detect.js',
  );
}

Future<void> _setUpBrowserWasiShim() {
  if (js_util.globalContext.has('browser_wasi_shim')) {
    return Future.value();
  }
  return _setUpBrowserWasiShimFuture ??= _injectSrcScript(
    kIsFlutter
        ? './assets/packages/grain_engine/lib/assets/browser_wasi_shim.js'
        : './packages/grain_engine/assets/browser_wasi_shim.js',
    type: 'module',
  );
}

/// Injects a `script` with a `src` dynamically into the
/// head of the current html document.
Future<void> _injectSrcScript(
  String src, {
  String type = 'application/javascript',
}) {
  final script = web.document.createElement('script');
  script['type'] = type.toJS;
  script['src'] = src.toJS;
  script['defer'] = true.toJS;
  // script.async = true;
  assert(web.document.head != null, 'web.document.head is null');
  web.document.head!.append(script);
  return script.onLoad.first;
}

Future<Uint8List> getUriBodyBytesImpl(Uri uri) async {
  final req = await web.HttpRequest.request(
    uri.toString(),
    responseType: 'arraybuffer',
  );
  final response = req.response;
  if (!response.isA<js_util.JSArrayBuffer>()) {
    throw Exception('Failed to fetch $uri: ${req.status}');
  }
  return (response! as js_util.JSArrayBuffer).toDart.asUint8List();
}
