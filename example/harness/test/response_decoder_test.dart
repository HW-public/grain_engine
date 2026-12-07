import 'dart:convert';

// enough_convert is a dependency of grain_engine and builds codec fixtures here.
// ignore: depend_on_referenced_packages
import 'package:enough_convert/big5.dart';
// ignore: depend_on_referenced_packages
import 'package:enough_convert/gbk.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/src/http/response_decoder.dart';

void main() {
  test('strips a UTF-8 BOM', () {
    final bytes = <int>[0xEF, 0xBB, 0xBF, ...utf8.encode('中文')];

    final result = ResponseDecoder.decode(bytes);

    expect(result.text, '中文');
    expect(result.charset, 'utf-8');
    expect(result.source, 'bom');
  });

  test('decodes GBK from the Content-Type charset', () {
    final bytes = GbkCodec().encode('中文测试');

    final result = ResponseDecoder.decode(
      bytes,
      contentType: 'text/html; charset=gbk',
    );

    expect(result.text, '中文测试');
    expect(result.charset, 'gbk');
    expect(result.source, 'content-type');
  });

  test('detects <meta charset="gbk">', () {
    final bytes = <int>[
      ...ascii.encode('<html><head><meta charset="gbk"></head><body>'),
      ...GbkCodec().encode('中文测试'),
    ];

    final result = ResponseDecoder.decode(bytes);

    expect(result.text, contains('中文测试'));
    expect(result.charset, 'gbk');
    expect(result.source, 'meta');
  });

  test('detects charset in http-equiv Content-Type', () {
    final bytes = <int>[
      ...ascii.encode(
        '<meta http-equiv="Content-Type" '
        'content="text/html; charset=gb2312">',
      ),
      ...GbkCodec().encode('中文测试'),
    ];

    final result = ResponseDecoder.decode(bytes);

    expect(result.text, contains('中文测试'));
    expect(result.charset, 'gbk');
    expect(result.source, 'meta');
  });

  test('uses strict UTF-8 when no charset is declared', () {
    final result = ResponseDecoder.decode(utf8.encode('中文测试'));

    expect(result.text, '中文测试');
    expect(result.charset, 'utf-8');
    expect(result.source, 'utf8-strict');
  });

  test('falls back to GBK when strict UTF-8 fails', () {
    final bytes = GbkCodec().encode('中文测试');
    expect(() => utf8.decode(bytes), throwsFormatException);

    final result = ResponseDecoder.decode(bytes);

    expect(result.text, '中文测试');
    expect(result.charset, 'gbk');
    expect(result.source, 'fallback');
  });

  test('decodes explicit Big5', () {
    final bytes = Big5Codec().encode('中文測試');

    final result = ResponseDecoder.decode(
      bytes,
      contentType: 'text/html; charset=big5',
    );

    expect(result.text, '中文測試');
    expect(result.charset, 'big5');
    expect(result.source, 'content-type');
  });

  test('decodes an unknown explicit charset as latin1', () {
    final bytes = [0x41, 0x80, 0xFF];

    final result = ResponseDecoder.decode(
      bytes,
      contentType: 'text/plain; charset=x-unknown',
    );

    expect(result.text, latin1.decode(bytes));
    expect(result.charset, 'latin1');
    expect(result.source, 'content-type');
  });

  test('prefers Content-Type charset over meta', () {
    final bytes = ascii.encode('<meta charset="big5">');

    final result = ResponseDecoder.decode(
      bytes,
      contentType: 'text/html; charset = "gbk"',
    );

    expect(result.text, '<meta charset="big5">');
    expect(result.charset, 'gbk');
    expect(result.source, 'content-type');
  });

  test('returns UTF-8 metadata for empty input', () {
    final result = ResponseDecoder.decode([]);

    expect(result.text, '');
    expect(result.charset, 'utf-8');
    expect(result.source, 'utf8-strict');
  });
}
