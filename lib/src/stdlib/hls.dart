/// HLS 主播放列表（master playlist）解析器。
///
/// 解析 `#EXT-X-STREAM-INF` 变体行，提取 BANDWIDTH、RESOLUTION、
/// CODECS 等属性以及紧随其后的媒体列表 URI，供播放器选路使用。
///
/// 行为约定：
/// - 只识别 `#EXT-X-STREAM-INF`，忽略 `#EXT-X-I-FRAME-STREAM-INF`
///   （后者没有跟随的 URI 行）；
/// - URI 缺失的条目整条丢弃；BANDWIDTH 非整数时该字段置 null 但保留条目；
/// - 对畸形输入绝不抛异常，最多返回空列表。
library;

/// 单个码率变体。
class HlsVariant {
  const HlsVariant({
    required this.url,
    this.bandwidth,
    this.averageBandwidth,
    this.resolution,
    this.codecs,
    this.name,
  });

  /// 变体播放列表地址（可能已按 baseUrl 解析为绝对地址）。
  final String url;

  /// `BANDWIDTH` 属性；非整数时置 null。
  final int? bandwidth;

  /// `AVERAGE-BANDWIDTH` 属性；非整数时置 null。
  final int? averageBandwidth;

  /// `RESOLUTION` 属性原样保留（如 `1920x1080`）。
  final String? resolution;

  /// `CODECS` 属性原样保留（可含逗号，如 `avc1.64001f,mp4a.40.2`）。
  final String? codecs;

  /// `NAME` 属性。
  final String? name;

  Map<String, Object?> toJson() => {
    'url': url,
    'bandwidth': bandwidth,
    'averageBandwidth': averageBandwidth,
    'resolution': resolution,
    'codecs': codecs,
    'name': name,
  };
}

/// HLS 播放列表工具。
class Hls {
  Hls._();

  static const _streamInfPrefix = '#EXT-X-STREAM-INF:';

  /// 是否为 master playlist：任意一行以 `#EXT-X-STREAM-INF` 开头即为真。
  static bool isMasterPlaylist(String playlist) {
    for (final line in playlist.split('\n')) {
      if (line.trimLeft().startsWith(_streamInfPrefix)) return true;
    }
    return false;
  }

  /// 解析 master playlist 中的全部变体。
  ///
  /// [baseUrl] 提供时，用 `Uri.resolve` 把相对 URI 解析为绝对地址；
  /// 不传或解析失败则保留原始 URI 文本。
  ///
  /// 畸形输入（空行、缺 URI、BANDWIDTH 非整数）不会抛异常：
  /// 缺 URI 的条目丢弃，BANDWIDTH 非整数的条目以 null 字段保留。
  static List<HlsVariant> variantsFromMaster(
    String playlist, {
    String? baseUrl,
  }) {
    final lines = playlist.split('\n');
    final out = <HlsVariant>[];

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (!line.startsWith(_streamInfPrefix)) continue;

      final attrs = _parseAttributes(line.substring(_streamInfPrefix.length));

      // 紧随其后的第一个非空、非注释行为 URI。
      String? uri;
      for (var j = i + 1; j < lines.length; j++) {
        final candidate = lines[j].trim();
        if (candidate.isEmpty || candidate.startsWith('#')) continue;
        uri = candidate;
        break;
      }
      if (uri == null) continue;

      out.add(
        HlsVariant(
          url: _resolveUri(uri, baseUrl),
          bandwidth: _intAttr(attrs['BANDWIDTH']),
          averageBandwidth: _intAttr(attrs['AVERAGE-BANDWIDTH']),
          resolution: _strAttr(attrs['RESOLUTION']),
          codecs: _strAttr(attrs['CODECS']),
          name: _strAttr(attrs['NAME']),
        ),
      );
    }
    return out;
  }

  /// 解析逗号分隔的属性列表，引号内的逗号不作分隔符。
  static Map<String, String> _parseAttributes(String text) {
    final attrs = <String, String>{};
    var i = 0;
    while (i < text.length) {
      final eq = text.indexOf('=', i);
      if (eq < 0) break;
      final key = text.substring(i, eq).trim();
      i = eq + 1;

      String value;
      if (i < text.length && text[i] == '"') {
        final end = text.indexOf('"', i + 1);
        if (end < 0) {
          value = text.substring(i + 1);
          i = text.length;
        } else {
          value = text.substring(i + 1, end);
          i = end + 1;
        }
      } else {
        final comma = text.indexOf(',', i);
        if (comma < 0) {
          value = text.substring(i);
          i = text.length;
        } else {
          value = text.substring(i, comma);
          i = comma + 1;
        }
      }
      if (key.isNotEmpty) attrs[key] = value;
      // 跳过逗号分隔符
      if (i < text.length && text[i] == ',') i++;
    }
    return attrs;
  }

  static int? _intAttr(String? value) {
    if (value == null) return null;
    return int.tryParse(value.trim());
  }

  static String? _strAttr(String? value) =>
      (value == null || value.isEmpty) ? null : value;

  static String _resolveUri(String uri, String? baseUrl) {
    if (baseUrl == null || baseUrl.isEmpty) return uri;
    try {
      return Uri.parse(baseUrl).resolve(uri).toString();
    } on FormatException {
      return uri;
    }
  }
}
