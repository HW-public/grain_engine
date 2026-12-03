package com.grain.engine;

import io.flutter.embedding.engine.plugins.FlutterPlugin;

/**
 * 空插件注册类。
 *
 * <p>本插件模块的职责只有一条：把 WASM 运行时的原生库
 * （src/main/jniLibs/<abi>/libgrain_wasm_dart.so）交给 Flutter 的插件打包链路，
 * App 端无需再维护自己的 jniLibs。
 */
public class GrainEnginePlugin implements FlutterPlugin {

  @Override
  public void onAttachedToEngine(FlutterPluginBinding binding) {
    // 无运行时注册逻辑；原生库由系统按裸名加载。
  }

  @Override
  public void onDetachedFromEngine(FlutterPluginBinding binding) {
  }
}
