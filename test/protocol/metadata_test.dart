import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/src/protocol/abi_version.dart';
import 'package:grain_engine/src/protocol/metadata.dart';

String _json(Map<String, dynamic> value) => jsonEncode(value);

void main() {
  test('v1 metadata parses declared fields', () {
    final meta = GrainPluginMetadata.parse(
      _json({
        'name': 'demo',
        'version': '1.0',
        'abiVersion': 1,
        'capabilities': ['http', 'log'],
        'permissions': {
          'net': ['https://a.com:443'],
        },
        'maxMemoryBytes': 1024,
      }),
    );
    expect(meta.name, 'demo');
    expect(meta.abiVersion, 1);
    expect(meta.capabilities, ['http', 'log']);
    expect(meta.maxMemoryBytes, 1024);
  });

  test('missing abiVersion defaults to 0 and warns', () {
    final warnings = <String>[];
    final meta = GrainPluginMetadata.parse(
      _json({'name': 'old'}),
      onWarning: warnings.add,
    );
    expect(meta.abiVersion, 0);
    expect(warnings.single, contains('abiVersion'));
    expect(meta.maxMemoryBytes, GrainPluginMetadata.defaultMaxMemoryBytes);
  });

  test('newer abiVersion is rejected', () {
    expect(
      () => GrainPluginMetadata.parse(_json({'abiVersion': 2})),
      throwsA(isA<AbiVersionException>()),
    );
  });

  test('malformed shapes throw MetadataFormatException', () {
    expect(
      () => GrainPluginMetadata.parse('not json'),
      throwsA(isA<MetadataFormatException>()),
    );
    expect(
      () => GrainPluginMetadata.parse('[]'),
      throwsA(isA<MetadataFormatException>()),
    );
    expect(
      () => GrainPluginMetadata.parse(_json({'abiVersion': '1'})),
      throwsFormatException,
    );
    expect(
      () => GrainPluginMetadata.parse(_json({'capabilities': 'http'})),
      throwsA(isA<MetadataFormatException>()),
    );
    expect(
      () => GrainPluginMetadata.parse(_json({'maxMemoryBytes': 0})),
      throwsA(isA<MetadataFormatException>()),
    );
    expect(
      () => GrainPluginMetadata.parse(_json({'perCallFuel': 0})),
      throwsA(isA<MetadataFormatException>()),
    );
    expect(
      () => GrainPluginMetadata.parse(_json({'perCallFuel': 'much'})),
      throwsA(isA<MetadataFormatException>()),
    );
  });

  test('perCallFuel is optional and parsed when declared', () {
    expect(
      GrainPluginMetadata.parse(_json({'abiVersion': 1})).perCallFuel,
      isNull,
    );
    expect(
      GrainPluginMetadata.parse(
        _json({'abiVersion': 1, 'perCallFuel': 1500000000}),
      ).perCallFuel,
      1500000000,
    );
  });

  test('capabilitiesWithin intersects with host support, order-preserving', () {
    final meta = GrainPluginMetadata.parse(
      _json({
        'abiVersion': 1,
        'capabilities': ['http', 'bogus', 'http', 'doc'],
      }),
    );
    expect(meta.capabilitiesWithin(['http', 'doc', 'log']), ['http', 'doc']);
  });

  test('empty capabilities means legacy full-set pass-through', () {
    final meta = GrainPluginMetadata.parse(_json({'abiVersion': 1}));
    expect(meta.capabilitiesWithin(['http', 'log']), ['http', 'log']);
  });
}
