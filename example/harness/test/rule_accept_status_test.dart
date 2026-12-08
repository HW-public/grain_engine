// The rule may declare which status codes mean "the request succeeded".
//
// Default stays 2xx/3xx. Sites that express normal responses with other codes
// (850 for an anti-bot challenge page, or a data endpoint that answers 5xx
// while the body is still the payload) put the convention in the rule; the
// engine only executes the convention and knows no specific number.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

GrainHttpResponse _resp(int status, String body) => GrainHttpResponse(
  statusCode: status,
  headers: const {'content-type': 'application/json; charset=utf-8'},
  body: body,
  charset: 'utf-8',
);

const _listBody = '''
{"code":1,"list":[
  {"vod_id":1001,"vod_name":"示例剧","vod_pic":"https://img/1.jpg","vod_remarks":"更新至12集"}
]}''';

Map<String, dynamic> _rule({Object? acceptStatus}) => {
  'schema': 1,
  'id': 'accept.test',
  'base': 'https://accept.test',
  if (acceptStatus != null) 'acceptStatus': acceptStatus,
  'list': {
    'url': '/api.php/provide/vod?ac=detail&pg={page}',
    'parser': 'maccms:list',
  },
};

void main() {
  Future<List<dynamic>> load(Object? acceptStatus, int status) async {
    final source = RuleSource.fromMap(
      _rule(acceptStatus: acceptStatus),
      request: (url, method, headers, body) async => _resp(status, _listBody),
    );
    addTearDown(source.dispose);
    return jsonDecode(await source.callLatest(1)) as List<dynamic>;
  }

  test('no acceptStatus keeps the 2xx/3xx default', () async {
    expect(await load(null, 200), hasLength(1));
    await expectLater(
      load(null, 850),
      throwsA(
        isA<CapabilityError>().having((e) => e.httpStatus, 'httpStatus', 850),
      ),
    );
  });

  test('acceptStatus [850] makes 850 a normal response', () async {
    expect(await load([850], 850), hasLength(1));
    // Anything outside the declaration is still a failure.
    await expectLater(
      load([850], 404),
      throwsA(
        isA<CapabilityError>().having((e) => e.httpStatus, 'httpStatus', 404),
      ),
    );
  });

  test('a single int is accepted as shorthand', () async {
    expect(await load(850, 850), hasLength(1));
  });

  test('"8xx" expands the whole class', () async {
    expect(await load(['8xx'], 850), hasLength(1));
    expect(await load(['8xx'], 899), hasLength(1));
    await expectLater(load(['8xx'], 900), throwsA(isA<CapabilityError>()));
  });

  test('true accepts any status', () async {
    expect(await load(true, 503), hasLength(1));
  });

  test('malformed declarations are rejected at load time', () {
    for (final bad in <Object>[
      <Object>[],
      ['abc'],
      [99],
      ['10xx'],
      '850',
    ]) {
      expect(
        () => RuleSource.fromMap(_rule(acceptStatus: bad)),
        throwsA(isA<AbiError>()),
        reason: 'acceptStatus=$bad must be rejected',
      );
    }
  });
}
