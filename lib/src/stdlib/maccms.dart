/// MacCMS 采集站标准解析器。
///
/// 覆盖三类事实标准格式：
/// - JSON 列表/详情：`api.php/provide/vod?ac=detail` 的 `list[].vod_*`
/// - 播放地址：`vod_play_url` 的 `源1$$$源2`、分集 `#`、`标题$地址`
///
/// 行为与 `pdk/rust/plugins/360zy/src/lib.rs` 的参考实现逐字段一致，
/// 供规则引擎（`parser: "maccms:list|detail"`）和宿主侧复用。
library;

import 'dart:convert';

class Maccms {
  Maccms._();

  /// 解析列表响应体，返回统一条目：
  /// `{"title","url","cover","update"}`。
  ///
  /// 缺 `vod_name` 或 `vod_id` 的条目跳过；`vod_id` 数字/字符串均可。
  static List<Map<String, String>> listFromBody(String body) {
    final decoded = jsonDecode(body);
    return listFromJson(decoded);
  }

  /// 同 [listFromBody]，入参为已解码 JSON（Map）。
  static List<Map<String, String>> listFromJson(Object? decoded) {
    final list = _firstList(decoded);
    if (list == null) return const [];

    final out = <Map<String, String>>[];
    for (final entry in list) {
      if (entry is! Map) continue;
      final title = _string(entry['vod_name']);
      final id = _vodId(entry['vod_id']);
      if (title.isEmpty || id.isEmpty) continue;
      out.add({
        'title': title,
        'url': id,
        'cover': _string(entry['vod_pic']),
        'update': _string(entry['vod_remarks']),
      });
    }
    return out;
  }

  /// 解析详情响应体，返回：
  /// `{"title","cover","description","episodes":[{"title","url"}]}`。
  ///
  /// [fallbackId] 仅在 `vod_name` 为空时用于生成 `vod <id>` 标题。
  static Map<String, Object?> detailFromBody(
    String body, {
    String fallbackId = '',
  }) {
    final decoded = jsonDecode(body);
    return detailFromJson(decoded, fallbackId: fallbackId);
  }

  /// 同 [detailFromBody]，入参为已解码 JSON（Map）。
  static Map<String, Object?> detailFromJson(
    Object? decoded, {
    String fallbackId = '',
  }) {
    final list = _firstList(decoded);
    final Map? entry = list != null && list.isNotEmpty && list.first is Map
        ? list.first as Map
        : null;

    String getStr(String key) => entry == null ? '' : _string(entry[key]);

    final content = getStr('vod_content');
    final description = content.trim().isNotEmpty
        ? content
        : getStr('vod_blurb');

    final name = getStr('vod_name');
    final title = name.isNotEmpty ? name : 'vod $fallbackId';

    final episodes = entry == null
        ? const <Map<String, String>>[]
        : parsePlayUrl(getStr('vod_play_url'));

    return {
      'title': title,
      'cover': getStr('vod_pic'),
      'description': description,
      'episodes': episodes,
    };
  }

  /// 解析 `vod_play_url`：取第一个播放源（`$$$` 之前），
  /// 按 `#` 分集，每集按第一个 `$` 拆标题与地址。
  ///
  /// 无标题的集按序号补 `第NN集`（两位补零，与 Rust 参考实现一致）。
  static List<Map<String, String>> parsePlayUrl(String raw) {
    final source = raw.split(r'$$$').first;
    final out = <Map<String, String>>[];
    var index = 0;

    for (final piece in source.split('#')) {
      final item = piece.trim();
      if (item.isEmpty) continue;

      var title = '';
      var url = item;
      final dollar = item.indexOf(r'$');
      if (dollar >= 0) {
        title = item.substring(0, dollar).trim();
        url = item.substring(dollar + 1).trim();
      }
      if (url.isEmpty) continue;

      index++;
      if (title.isEmpty) {
        title = '第${index.toString().padLeft(2, '0')}集';
      }
      out.add({'title': title, 'url': url});
    }
    return out;
  }

  static List? _firstList(Object? decoded) {
    if (decoded is Map && decoded['list'] is List) {
      return decoded['list'] as List;
    }
    return null;
  }

  /// maccms 的 id 可能是 JSON number 或 string；其他类型视为无效。
  static String _vodId(Object? value) {
    if (value is num) return value.toString();
    if (value is String) return value;
    return '';
  }

  /// 仅接受字符串；num/bool 等不当作展示文本（与参考实现 `as_str` 一致）。
  static String _string(Object? value) => value is String ? value : '';
}
