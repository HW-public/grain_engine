/// 统一的影视源接口：WASM 插件与声明式规则源都实现它，
/// App 侧的调用方无需关心底层是沙箱还是 JSON 规则。
abstract class SourceProvider {
  /// 源实例名（插件文件名或规则 id）。
  String get name;

  /// 元数据 JSON 字符串（name/version/type/package/webSite/lang/nsfw）。
  String get metadata;

  Future<String> callLatest(int page, {Duration? timeout});

  Future<String> callSearch(String keyword, {Duration? timeout});

  /// 分类列表（可选导出；插件未实现 category 时抛 AbiError）。
  Future<String> callCategory(String category, int page, {Duration? timeout});

  /// 是否实现了分类入口（`category` 导出 / 规则源无此能力）。
  bool get supportsCategory => true;

  Future<String> callDetail(String url, {Duration? timeout});

  Future<String> callWatch(String url, {Duration? timeout});

  void dispose();
}
