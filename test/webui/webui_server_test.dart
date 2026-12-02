import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yesplaymusic/music/models.dart';
import 'package:yesplaymusic/music/source.dart';
import 'package:yesplaymusic/state.dart';
import 'package:yesplaymusic/webui/config.dart';
import 'package:yesplaymusic/webui/webui_server.dart';

class _FakeSource extends Source {
  _FakeSource(this.audioFile);
  final File audioFile;
  int streamCalls = 0;

  @override
  SourceInfo get info => const SourceInfo(id: 'fake', name: 'Fake Source');

  @override
  Set<String> get ops => {Op.search, Op.stream, Op.lyrics};

  @override
  Future<SearchResult> search(
    String query,
    SearchKind kind, {
    int offset = 0,
  }) async => SearchResult(
    tracks: [
      Track(
        id: 't1',
        name: 'Song for $query',
        artists: const [Artist(id: 'a1', name: 'Artist 1')],
        album: const Album(id: 'al1', name: 'Album 1'),
        duration: 180000,
        source: 'fake',
      ),
    ],
    total: 1,
  );

  @override
  Future<Lyrics> lyrics(String id) async =>
      const Lyrics(lrc: '[00:00.00]Hello world');

  @override
  Future<AudioStream> stream(String id, {String quality = 'high'}) async {
    streamCalls++;
    return AudioStream(url: audioFile.uri.toString(), type: 'mp3');
  }
}

Future<int> _freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

void main() {
  test('WebUiConfig round-trips JSON and clamps ports', () {
    final cfg = WebUiConfig.fromJson({
      'enabled': true,
      'port': 99999,
      'allowLan': true,
      'token': 'abc123',
    });
    expect(cfg.enabled, isTrue);
    expect(cfg.port, 65535);
    expect(cfg.allowLan, isTrue);
    expect(cfg.token, 'abc123');
    expect(cfg.localUrl, 'http://127.0.0.1:65535/');
    expect(
      cfg.lanUrl('192.168.1.10'),
      'http://192.168.1.10:65535/?token=abc123',
    );
    expect(WebUiConfig.fromJson(cfg.toJson()).port, 65535);
    expect(WebUiConfig.generateToken().length, 24);
  });

  test(
    'WebUiServer serves bootstrap, source ops, and Range audio streams',
    () async {
      final tmp = await Directory.systemTemp.createTemp('ypm_webui_test_');
      final audioFile = File('${tmp.path}/sample.mp3')
        ..writeAsBytesSync(List<int>.generate(100, (i) => i));
      final webDir = Directory('${tmp.path}/web')..createSync();
      File('${webDir.path}/index.html').writeAsStringSync('<html>OK</html>');
      File('${webDir.path}/main.dart.js')
          .writeAsStringSync('console.log("yesplaymusic");' * 64);

      final fakeSource = _FakeSource(audioFile);
      final app = AppState(safeMode: true);
      app.sources.add(fakeSource);
      app.setSource('fake');

      final port = await _freePort();
      final srv = WebUiServer(app, webDirOverride: webDir.path);
      await srv.applyConfig(WebUiConfig(enabled: true, port: port));
      expect(srv.running, isTrue);
      expect(srv.hasWebBundle, isTrue);

      final client = HttpClient();
      try {
        // 1. Static index.html
        final idxReq = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/'),
        );
        final idxRes = await idxReq.close();
        expect(idxRes.statusCode, 200);
        expect(await utf8.decoder.bind(idxRes).join(), '<html>OK</html>');

        // 2. Bootstrap
        final bootReq = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/api/bootstrap'),
        );
        final bootRes = await bootReq.close();
        expect(bootRes.statusCode, 200);
        final boot = jsonDecode(await utf8.decoder.bind(bootRes).join()) as Map;
        expect(boot['sourceId'], 'fake');
        expect((boot['sources'] as List).length, greaterThanOrEqualTo(1));

        // 3. Source op: search
        final opReq = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port/api/source/fake/search'),
        );
        opReq.headers.contentType = ContentType.json;
        opReq.write(jsonEncode({'query': 'hello', 'kind': 'tracks'}));
        final opRes = await opReq.close();
        expect(opRes.statusCode, 200);
        final opBody = jsonDecode(await utf8.decoder.bind(opRes).join()) as Map;
        expect(opBody['ok'], isTrue);
        final tracks = (opBody['data'] as Map)['tracks'] as List;
        expect((tracks.first as Map)['name'], 'Song for hello');

        // 4. Audio stream proxy with Range header + stream URL caching
        for (final (range, expectedRange, expectedBytes) in [
          ('bytes=0-9', 'bytes 0-9/100', List<int>.generate(10, (i) => i)),
          (
            'bytes=10-19',
            'bytes 10-19/100',
            List<int>.generate(10, (i) => i + 10),
          ),
        ]) {
          final stReq = await client.getUrl(
            Uri.parse('http://127.0.0.1:$port/api/stream?source=fake&id=t1'),
          );
          stReq.headers.set(HttpHeaders.rangeHeader, range);
          final stRes = await stReq.close();
          expect(stRes.statusCode, 206);
          expect(
            stRes.headers.value(HttpHeaders.contentRangeHeader),
            expectedRange,
          );
          final bytes = await stRes.expand((c) => c).toList();
          expect(bytes, expectedBytes);
        }
        expect(fakeSource.streamCalls, 1);

        // 5. Static caching (ETag / 304) and gzip compression
        final rawClient = HttpClient()..autoUncompress = false;
        try {
          final jsReq = await rawClient.getUrl(
            Uri.parse('http://127.0.0.1:$port/main.dart.js'),
          );
          jsReq.headers.set(HttpHeaders.acceptEncodingHeader, 'gzip');
          final jsRes = await jsReq.close();
          expect(jsRes.statusCode, 200);
          expect(
            jsRes.headers.value(HttpHeaders.cacheControlHeader),
            'public, max-age=86400',
          );
          expect(
            jsRes.headers.value(HttpHeaders.contentEncodingHeader),
            'gzip',
          );
          final etag = jsRes.headers.value(HttpHeaders.etagHeader);
          expect(etag, isNotNull);
          await jsRes.drain<void>();
        } finally {
          rawClient.close(force: true);
        }

        final jsMetaReq = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/main.dart.js'),
        );
        final jsMetaRes = await jsMetaReq.close();
        final etag = jsMetaRes.headers.value(HttpHeaders.etagHeader);
        await jsMetaRes.drain<void>();

        final revalReq = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/main.dart.js'),
        );
        revalReq.headers.set(HttpHeaders.ifNoneMatchHeader, etag!);
        final revalRes = await revalReq.close();
        expect(revalRes.statusCode, 304);
        await revalRes.drain<void>();

        expect(
          idxRes.headers.value(HttpHeaders.cacheControlHeader),
          'no-cache',
        );

        // 6. WebSocket deduplicates/debounces unchanged state notifications
        final ws = await WebSocket.connect('ws://127.0.0.1:$port/api/ws');
        final received = <String>[];
        ws.listen((event) => received.add('$event'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(received.length, 1); // initial snapshot only
        app.notifyListeners();
        app.notifyListeners();
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(received.length, 1);
        await ws.close();
      } finally {
        client.close(force: true);
        await srv.stop();
        app.dispose();
        await tmp.delete(recursive: true);
      }
    },
  );
}
