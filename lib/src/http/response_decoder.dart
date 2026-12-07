import 'dart:convert';

import 'package:enough_convert/big5.dart';
import 'package:enough_convert/gbk.dart';

class DecodedText {
  final String text;
  final String charset;
  final String source;

  const DecodedText(this.text, this.charset, this.source);
}

abstract class ResponseDecoder {
  static final _contentTypeCharset = RegExp(
    r'''charset\s*=\s*(?:"([^"]*)"|'([^']*)'|([^;\s,]+))''',
    caseSensitive: false,
  );
  static final _metaCharset = RegExp(
    r'''<meta\b[^>]*?\bcharset\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s;>'"]+))''',
    caseSensitive: false,
  );
  static const _gbk = GbkCodec(allowInvalid: true);
  static const _big5 = Big5Codec(allowInvalid: true);

  static DecodedText decode(List<int> bytes, {String? contentType}) {
    if (bytes.isEmpty) {
      return const DecodedText('', 'utf-8', 'utf8-strict');
    }

    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      return DecodedText(
        utf8.decode(bytes.sublist(3), allowMalformed: true),
        'utf-8',
        'bom',
      );
    }

    final headerMatch = contentType == null
        ? null
        : _contentTypeCharset.firstMatch(contentType);
    final headerCharset = _matchedCharset(headerMatch);
    if (headerCharset != null) {
      return _decodeDeclared(bytes, headerCharset, 'content-type');
    }

    final metaEnd = bytes.length < 4096 ? bytes.length : 4096;
    final metaText = latin1.decode(bytes.sublist(0, metaEnd));
    final metaCharset = _matchedCharset(_metaCharset.firstMatch(metaText));
    if (metaCharset != null) {
      return _decodeDeclared(bytes, metaCharset, 'meta');
    }

    try {
      return DecodedText(utf8.decode(bytes), 'utf-8', 'utf8-strict');
    } on FormatException {
      return DecodedText(_gbk.decode(bytes), 'gbk', 'fallback');
    }
  }

  static String? _matchedCharset(RegExpMatch? match) {
    if (match == null) return null;
    final value = match.group(1) ?? match.group(2) ?? match.group(3);
    return value?.trim();
  }

  static DecodedText _decodeDeclared(
    List<int> bytes,
    String charset,
    String source,
  ) {
    switch (charset.toLowerCase()) {
      case 'utf8':
      case 'utf-8':
        // 声明为 UTF-8 时保持旧行为：畸形字节用替换字符而非整请求失败。
        return DecodedText(
          utf8.decode(bytes, allowMalformed: true),
          'utf-8',
          source,
        );
      case 'gbk':
      case 'gb2312':
      case 'gb18030':
      case 'x-gbk':
      case 'cp936':
        return DecodedText(_gbk.decode(bytes), 'gbk', source);
      case 'big5':
      case 'big-5':
        return DecodedText(_big5.decode(bytes), 'big5', source);
      default:
        return DecodedText(latin1.decode(bytes), 'latin1', source);
    }
  }
}
