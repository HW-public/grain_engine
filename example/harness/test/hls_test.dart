import 'package:flutter_test/flutter_test.dart';
import 'package:grain_engine/grain_engine.dart';

void main() {
  group('Hls.isMasterPlaylist', () {
    test('true when a STREAM-INF line exists', () {
      expect(
        Hls.isMasterPlaylist(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\na.m3u8\n',
        ),
        isTrue,
      );
    });

    test('false for a media playlist', () {
      const media =
          '#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10.0,\nseg1.ts\n';
      expect(Hls.isMasterPlaylist(media), isFalse);
      expect(Hls.variantsFromMaster(media), isEmpty);
    });

    test('false for empty or garbage input', () {
      expect(Hls.isMasterPlaylist(''), isFalse);
      expect(Hls.variantsFromMaster(''), isEmpty);
      expect(Hls.variantsFromMaster('not a playlist at all'), isEmpty);
    });
  });

  group('Hls.variantsFromMaster', () {
    const master = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-STREAM-INF:BANDWIDTH=800000,AVERAGE-BANDWIDTH=700000,RESOLUTION=640x360,NAME="360p"
360/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,NAME="720p"
720/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000000,CODECS="avc1.64001f,mp4a.40.2",NAME="1080p"
https://cdn.example.com/1080/index.m3u8
''';

    test(
      'parses three variants and resolves relative URLs against baseUrl',
      () {
        final variants = Hls.variantsFromMaster(
          master,
          baseUrl: 'https://cdn.example.com/live/master.m3u8',
        );
        expect(variants, hasLength(3));

        expect(variants[0].url, 'https://cdn.example.com/live/360/index.m3u8');
        expect(variants[0].bandwidth, 800000);
        expect(variants[0].averageBandwidth, 700000);
        expect(variants[0].resolution, '640x360');
        expect(variants[0].name, '360p');

        expect(variants[1].url, 'https://cdn.example.com/live/720/index.m3u8');
        expect(variants[1].bandwidth, 2000000);
        expect(variants[1].averageBandwidth, isNull);

        // 绝对地址原样保留
        expect(variants[2].url, 'https://cdn.example.com/1080/index.m3u8');
      },
    );

    test('keeps quoted comma inside CODECS', () {
      final variants = Hls.variantsFromMaster(master);
      expect(variants[2].codecs, 'avc1.64001f,mp4a.40.2');
      expect(variants[0].codecs, isNull);
    });

    test('keeps relative URLs when no baseUrl is given', () {
      final variants = Hls.variantsFromMaster(master);
      expect(variants[0].url, '360/index.m3u8');
    });

    test('ignores I-FRAME-STREAM-INF entries', () {
      const playlist = '''
#EXTM3U
#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=100000,URI="iframes/index.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=800000
video/index.m3u8
''';
      expect(Hls.isMasterPlaylist(playlist), isTrue);
      final variants = Hls.variantsFromMaster(playlist);
      expect(variants, hasLength(1));
      expect(variants.single.url, 'video/index.m3u8');
    });

    test(
      'drops entries without URI and keeps non-integer BANDWIDTH as null',
      () {
        const playlist = '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=notanumber
a.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=600000
b.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=500000
''';
        final variants = Hls.variantsFromMaster(playlist);
        // 第一个条目 BANDWIDTH 非整数 → null 保留；
        // 末尾条目后面没有任何 URI 行 → 整条丢弃。
        expect(variants, hasLength(2));
        expect(variants[0].url, 'a.m3u8');
        expect(variants[0].bandwidth, isNull);
        expect(variants[1].url, 'b.m3u8');
        expect(variants[1].bandwidth, 600000);
      },
    );

    test('malformed lines never throw', () {
      const playlist = '''
random garbage
#EXT-X-STREAM-INF:
#EXT-X-STREAM-INF:BANDWIDTH=1000
''';
      expect(() => Hls.variantsFromMaster(playlist), returnsNormally);
      // 第一个条目有属性但 URI 被下一个 STREAM-INF 行顶掉？——URI 缺失，丢弃；
      // 第二个条目同样无 URI，丢弃。
      expect(Hls.variantsFromMaster(playlist), isEmpty);
    });

    test('toJson exposes all fields', () {
      final variant = Hls.variantsFromMaster(master).first;
      expect(variant.toJson(), {
        'url': '360/index.m3u8',
        'bandwidth': 800000,
        'averageBandwidth': 700000,
        'resolution': '640x360',
        'codecs': null,
        'name': '360p',
      });
    });
  });
}
