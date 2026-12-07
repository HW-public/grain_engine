/// 统一的影视源接口：WASM 插件与声明式规则源都实现它，
/// App 侧的调用方无需关心底层是沙箱还是 JSON 规则。
abstract class SourceProvider {
  /// 源实例名（插件文件名或规则 id）。
  String get name;

  /// 元数据 JSON 字符串（name/version/type/package/webSite/lang/nsfw）。
  String get metadata;

  Future<String> callLatest(int page, {Duration? timeout});

  Future<String> callSearch(String keyword, {Duration? timeout});

  Future<String> callDetail(String url, {Duration? timeout});

  Future<String> callWatch(String url, {Duration? timeout});

  void dispose();
}
