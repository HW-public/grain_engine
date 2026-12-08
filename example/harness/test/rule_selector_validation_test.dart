// 规则里写错选择器（库不支持的伪类）应在**装载期**就报 abi，而不是等第一次
// 请求才炸。这里验证 RuleSource.fromMap 走的是同一套选择器校验。

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

Map<String, dynamic> _rule(Map<String, dynamic> list) => {
  'schema': 1,
  'id': 'selector.test',
  'base': 'https://selector.test',
  'list': list,
};

void main() {
  test('items with an unsupported pseudo-class is rejected at load', () {
    expect(
      () => RuleSource.fromMap(
        _rule({
          'url': '/list?p={page}',
          'items': 'li:first-of-type',
          'fields': {
            'title': {'sel': 'a', 'text': true},
          },
        }),
      ),
      throwsA(
        isA<AbiError>().having(
          (e) => e.message,
          'message',
          contains(':first-of-type'),
        ),
      ),
    );
  });

  test('field sel with :nth-child is rejected at load', () {
    expect(
      () => RuleSource.fromMap(
        _rule({
          'url': '/list?p={page}',
          'items': 'li',
          'fields': {
            'title': {'sel': 'a:nth-child(1)', 'text': true},
          },
        }),
      ),
      throwsA(
        isA<AbiError>().having(
          (e) => e.message,
          'message',
          contains(':nth-child'),
        ),
      ),
    );
  });

  test('fallback field list is checked entry by entry', () {
    expect(
      () => RuleSource.fromMap(
        _rule({
          'url': '/list?p={page}',
          'items': 'li',
          'fields': {
            'title': [
              {'sel': 'a', 'text': true},
              {'sel': 'b:hover', 'text': true},
            ],
          },
        }),
      ),
      throwsA(isA<AbiError>()),
    );
  });

  test('detail and episodes selectors are validated too', () {
    expect(
      () => RuleSource.fromMap({
        'schema': 1,
        'id': 'selector.detail',
        'base': 'https://selector.test',
        'detail': {
          'url': '/d/{id}',
          'title': {'sel': 'h1:first-of-type', 'text': true},
        },
      }),
      throwsA(isA<AbiError>()),
    );
    expect(
      () => RuleSource.fromMap({
        'schema': 1,
        'id': 'selector.detail',
        'base': 'https://selector.test',
        'detail': {
          'url': '/d/{id}',
          'title': {'sel': 'h1', 'text': true},
          'episodes': {
            'items': 'li:nth-of-type(2)',
            'fields': {
              'title': {'sel': 'a', 'text': true},
              'url': {'sel': 'a', 'attr': 'href'},
            },
          },
        },
      }),
      throwsA(isA<AbiError>()),
    );
  });

  test('supported selectors including :not() load fine', () {
    final source = RuleSource.fromMap(
      _rule({
        'url': '/list?p={page}',
        'items': 'li.item',
        'fields': {
          'title': {'sel': '.title:not([style])', 'text': true},
          'url': {'sel': 'a', 'attr': 'href', 'absolute': true},
        },
      }),
    );
    expect(source.id, 'selector.test');
  });
}
