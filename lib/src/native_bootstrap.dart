import 'dart:convert';
import 'dart:io';

import 'package:grain_engine/src/grain_wasm/grain_wasm.dart';

/// grain_wasm 官方 DLL 查找顺序（ffi/io.dart 实证）：
/// 1. 环境变量 `GRAIN_WASM_DART_DYNAMIC_LIBRARY`
/// 2. 裸名加载（依赖 PATH）
/// 3. `{项目根}/.dart_tool/grain_wasm/grain_wasm_dart.dll` ← 本文件利用的落点
///
/// 本引导把包内 `native/windows-x64/` 内嵌的 DLL 拷贝到该目录，
/// 使消费方无需运行 grain_wasm 官方 setup 命令、无需下载。
/// grain_wasm 0.2.0 移除了懒初始化，所有平台都必须在首次使用前显式调用
/// [GrainWasmLibrary.setUp]：Android 用裸名加载 APK 内的 `.so`，其余平台
/// 走 grain_wasm 默认查找（环境变量 / 官方落点 / PATH）。
Future<void> ensureBundledGrainWasmNative() async {
  if (_done) return;
  _done = true;

  if (Platform.isAndroid) {
    await _setUpGrainWasm(androidLibName: 'libgrain_wasm_dart.so');
    return;
  }
  if (!Platform.isWindows) return;

  // 用户显式指定了库路径时尊重指定值（跳过内嵌 DLL 拷贝）。
  if (!Platform.environment.containsKey('GRAIN_WASM_DART_DYNAMIC_LIBRARY')) {
    try {
      final bundled = await _locateBundledDll();
      if (bundled != null && bundled.existsSync()) {
        final root = _projectRoot(Directory.current.uri);
        if (root != null) {
          final dest = File.fromUri(
            root.resolve('.dart_tool/grain_wasm/grain_wasm_dart.dll'),
          );
          if (!(dest.existsSync() &&
              dest.lengthSync() == bundled.lengthSync())) {
            dest.createSync(recursive: true);
            await bundled.copy(dest.path);
          }
        }
      }
    } catch (_) {
      // 拷贝失败不致命：grain_wasm 仍可按自身顺序查找（环境变量 / PATH）。
    }
  }

  // grain_wasm 0.2.0 移除了懒初始化：使用任何 API 前必须显式 setUp。
  await _setUpGrainWasm();
}

/// 显式初始化 grain_wasm 原生库。
///
/// grain_wasm 0.2.0 的 [createLibraryImpl] 在 Android 上会先尝试裸名
/// `libgrain_wasm_dart.so`，失败后调用 [getDesktopLibName] 抛出
/// `Unsupported desktop platform: android`。Android 走裸名显式加载，
/// 其余平台交给 grain_wasm 默认查找（环境变量 / 官方落点 / PATH）。
Future<void> _setUpGrainWasm({String? androidLibName}) async {
  final envSet = Platform.environment.containsKey(
    'GRAIN_WASM_DART_DYNAMIC_LIBRARY',
  );
  if (androidLibName != null && !envSet) {
    try {
      final lib = ExternalLibrary.open(androidLibName);
      await GrainWasmLibrary.setUp(lib: lib);
      return;
    } catch (e) {
      // ignore: avoid_print
      print('[grain_engine] open $androidLibName failed: $e');
    }
  }

  try {
    await GrainWasmLibrary.setUp();
  } catch (e) {
    // 初始化失败不致命：插件装载会返回明确错误，宿主日志可查。
    // ignore: avoid_print
    print('[grain_engine] GrainWasmLibrary.setUp failed: $e');
  }
}

bool _done = false;

const _pkgConfigFile = '.dart_tool/package_config.json';
const _bundledRelPath = 'native/windows-x64/grain_wasm_dart.dll';

/// 从项目根的 package_config.json 反查本包（grain_engine）的根目录。
/// 不能用 `Isolate.resolvePackageUri`：package: URI 一律映射到 `lib/` 下，
/// 而 DLL 按 pub 惯例放在包根的 `native/`，须直接读 package_config 的
/// rootUri（path / git / pub 缓存三种引用方式均适用）。
Future<File?> _locateBundledDll() async {
  var dir = Directory.current.uri;
  File? cfg;
  do {
    final f = File.fromUri(dir.resolve(_pkgConfigFile));
    if (f.existsSync()) {
      cfg = f;
      break;
    }
    // ignore: parameter_assignments
  } while (dir != (dir = dir.resolve('../')));
  if (cfg == null) return null;

  final json = jsonDecode(await cfg.readAsString());
  if (json is! Map || json['packages'] is! List) return null;
  for (final p in json['packages'] as List) {
    if (p is Map && p['name'] == 'grain_engine' && p['rootUri'] is String) {
      var root = cfg.uri.resolve(p['rootUri'] as String);
      // path 依赖的 rootUri 常无尾斜杠（如 "../../grain_engine"），
      // Uri.resolve 会把末段当文件名吃掉——补斜杠后再拼相对路径。
      if (!root.path.endsWith('/')) {
        root = root.replace(path: '${root.path}/');
      }
      return File.fromUri(root.resolve(_bundledRelPath));
    }
  }
  return null;
}

/// 自 [start] 向上寻找含 package_config.json 的项目根（与 grain_wasm
/// libBuildOutDir 同算法，保证拷贝到 grain_wasm 实际查找的目录）。
Uri? _projectRoot(Uri start) {
  var root = start;
  do {
    if (FileSystemEntity.isFileSync(
      root.resolve(_pkgConfigFile).toFilePath(),
    )) {
      return root;
    }
    // ignore: parameter_assignments
  } while (root != (root = root.resolve('../')));
  return null;
}
