import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yesplaymusic/data.dart' as ui_data;
import 'package:yesplaymusic/music/eq.dart';
import 'package:yesplaymusic/music/models.dart';
import 'package:yesplaymusic/music/player.dart';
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
  Set<String> get ops => {Op.stream, Op.lyrics};

  @override
  Future<Lyrics> lyrics(String id) async =>
      const Lyrics(lrc: '[00:00.00]Hello world\n[00:05.00]Second line');

  @override
  Future<AudioStream> stream(String id, {String quality = 'high'}) async {
    streamCalls++;
    return AudioStream(url: audioFile.uri.toString(), type: 'mp3');
  }
}

class _FakeEngine implements PlaybackEngine {
  final opens = <({String key, bool play, Duration? start})>[];
  final seeks = <Duration>[];
  int playCalls = 0;
  int pauseCalls = 0;

  @override
  void Function(Duration)? onPosition, onDuration;
  @override
  void Function(bool)? onPlaying;
  @override
  void Function()? onCompleted;
  @override
  void Function(String)? onError;
  @override
  void Function(String key)? onAdvanced;
  @override
  String? queuedKey;
  @override
  Duration get duration => const Duration(seconds: 180);

  @override
  Future<void> open(
    AudioStream s, {
    required String key,
    bool play = true,
    Duration? start,
    String rg = 'no',
    double gainDb = 0,
  }) async {
    opens.add((key: key, play: play, start: start));
  }

  @override
  Future<void> queueNext(
    AudioStream s, {
    required String key,
    String rg = 'no',
    double gainDb = 0,
  }) async {}
  @override
  Future<void> dropQueued() async {}
  @override
  Future<void> setReplayGain(String rg, double gainDb) async {}
  @override
  Future<void> setEq(EqSettings s) async {}
  @override
  Future<void> play() async => playCalls++;
  @override
  Future<void> pause() async => pauseCalls++;
  @override
  Future<void> seek(Duration d) async => seeks.add(d);
  @override
  Future<Duration> readDuration() async => const Duration(seconds: 180);
  @override
  Future<void> setVolume(double v) async {}
  @override
  Future<void> setFade(double f) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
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

  test('Phone Remote server serves UI, lyrics, Range streams, caching, and Connect handoff', () async {
    final tmp = await Directory.systemTemp.createTemp('ypm_remote_test_');
    final audioFile = File('${tmp.path}/sample.mp3')
      ..writeAsBytesSync(List<int>.generate(100, (i) => i));
    final webDir = Directory('${tmp.path}/remote')..createSync();
    File('${webDir.path}/index.html').writeAsStringSync('<html>Remote</html>');
    File('${webDir.path}/app.js')
        .writeAsStringSync('console.log("ypm-remote");' * 64);

    final fakeSource = _FakeSource(audioFile);
    final fakeEngine = _FakeEngine();
    final prevFactory = AppState.engineFactory;
    AppState.engineFactory = () => fakeEngine;

    final app = AppState(safeMode: true);
    app.sources.add(fakeSource);
    app.setSource('fake');

    final port = await _freePort();
    final srv = WebUiServer(
      app,
      webDirOverride: webDir.path,
      gracePeriod: const Duration(milliseconds: 120),
    );
    app.webUi = srv;

    final t1 = Track(
      id: 't1',
      source: 'fake',
      name: 'First Song',
      artists: const [Artist(id: 'a1', name: 'Artist 1')],
      album: const Album(id: 'al1', name: 'Album 1'),
      duration: 180000,
    );
    final t2 = Track(
      id: 't2',
      source: 'fake',
      name: 'Second Song',
      artists: const [Artist(id: 'a1', name: 'Artist 1')],
      album: const Album(id: 'al1', name: 'Album 1'),
      duration: 200000,
    );

    final client = HttpClient();
    try {
      await srv.applyConfig(
        WebUiConfig(enabled: true, port: port, token: 'secret123'),
      );
      expect(srv.running, isTrue);

      // 1. Static Phone Remote HTML & caching
      final idxReq = await client.getUrl(Uri.parse('http://127.0.0.1:$port/'));
      final idxRes = await idxReq.close();
      expect(idxRes.statusCode, 200);
      expect(idxRes.headers.value(HttpHeaders.cacheControlHeader), 'no-cache');
      expect(await utf8.decoder.bind(idxRes).join(), '<html>Remote</html>');

      // 2. Gzip compression + ETag / 304
      final rawClient = HttpClient()..autoUncompress = false;
      String? etag;
      try {
        final jsReq = await rawClient.getUrl(
          Uri.parse('http://127.0.0.1:$port/app.js'),
        );
        jsReq.headers.set(HttpHeaders.acceptEncodingHeader, 'gzip');
        final jsRes = await jsReq.close();
        expect(jsRes.statusCode, 200);
        expect(jsRes.headers.value(HttpHeaders.contentEncodingHeader), 'gzip');
        etag = jsRes.headers.value(HttpHeaders.etagHeader);
        expect(etag, isNotNull);
        await jsRes.drain<void>();
      } finally {
        rawClient.close(force: true);
      }

      final revalReq = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/app.js'),
      );
      revalReq.headers.set(HttpHeaders.ifNoneMatchHeader, etag!);
      final revalRes = await revalReq.close();
      expect(revalRes.statusCode, 304);
      await revalRes.drain<void>();

      // 3. Start playback on desktop ('host') and verify /api/remote/lyrics & Range /api/stream
      app.playList([ui_data.Track.of(t1), ui_data.Track.of(t2)]);
      await Future<void>.delayed(const Duration(milliseconds: 360));
      expect(fakeEngine.opens.length, 1);
      expect(fakeEngine.opens.first.key, 'fake:t1');

      final lyrReq = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/api/remote/lyrics'),
      );
      final lyrRes = await lyrReq.close();
      expect(lyrRes.statusCode, 200);
      final lyrJson = jsonDecode(await utf8.decoder.bind(lyrRes).join()) as Map;
      expect((lyrJson['parsed'] as List).length, 2);

      final callsBeforeProxy = fakeSource.streamCalls;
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
        expect(await stRes.expand((c) => c).toList(), expectedBytes);
      }
      expect(fakeSource.streamCalls, callsBeforeProxy + 1);

      // 4. Connect Phone WebSocket, register hello, and switch speaker to Phone
      final ws = await WebSocket.connect('ws://127.0.0.1:$port/api/ws');
      final frames = <Map<String, dynamic>>[];
      final sub = ws.listen((raw) {
        frames.add((jsonDecode('$raw') as Map).cast<String, dynamic>());
      });

      ws.add(
        jsonEncode({
          'type': 'hello',
          'clientId': 'phone-1',
          'name': 'Test iPhone',
          'kind': 'phone',
          'canPlayAudio': true,
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(srv.output.devices.map((d) => d.id), ['host', 'phone-1']);

      // Transfer audio output from desktop -> Phone
      final pauseBefore = fakeEngine.pauseCalls;
      final trReq = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/api/remote/transfer'),
      );
      trReq.headers.contentType = ContentType.json;
      trReq.write(jsonEncode({'deviceId': 'phone-1'}));
      final trRes = await trReq.close();
      expect(trRes.statusCode, 200);
      await trRes.drain<void>();

      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(fakeEngine.pauseCalls, greaterThan(pauseBefore));
      expect(srv.output.isHostActive, isFalse);
      expect(srv.output.activeDeviceId, 'phone-1');
      expect(app.playing, isTrue);

      final activate = frames.lastWhere((f) => f['type'] == 'output_activate');
      final gen = activate['generation'] as int;
      expect((activate['track'] as Map)['id'], 't1');

      // Phone reports position -> updates AppState.pos
      ws.add(
        jsonEncode({
          'type': 'report_position',
          'generation': gen,
          'posMs': 42500,
          'durMs': 180000,
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(app.pos.value, closeTo(42.5, 0.05));

      // Phone reports ended -> advances to t2 without waking local mpv (wait past 300ms debounce)
      final opensBeforeEnded = fakeEngine.opens.length;
      ws.add(
        jsonEncode({
          'type': 'report_ended',
          'generation': gen,
          'trackKey': 'fake:t1',
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 360));
      expect(app.track.ref?.id, 't2');
      expect(fakeEngine.opens.length, opensBeforeEnded);

      // Transfer back to desktop ('host') -> opens/resumes local engine on t2
      final okHost = await app.transferOutput('host');
      expect(okHost, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 360));
      expect(srv.output.isHostActive, isTrue);
      expect(fakeEngine.opens.last.key, 'fake:t2');
      expect(fakeEngine.opens.last.play, isTrue);

      // Transfer to phone-1 again then close phone socket -> grace period pauses safely
      await app.transferOutput('phone-1');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(app.playing, isTrue);
      await sub.cancel();
      await ws.close();
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(app.playing, isFalse);
      expect(srv.output.isHostActive, isTrue);
    } finally {
      AppState.engineFactory = prevFactory;
      client.close(force: true);
      await srv.stop();
      app.dispose();
      await tmp.delete(recursive: true);
    }
  });

  test('WebUiServer serves real assets/remote Phone Remote UI cleanly', () async {
    final app = AppState(safeMode: true);
    final port = await _freePort();
    final srv = WebUiServer(app, webDirOverride: 'assets/remote');
    app.webUi = srv;
    final client = HttpClient();
    try {
      await srv.applyConfig(WebUiConfig(enabled: true, port: port));
      for (final (path, expectedFragment) in [
        ('/', '<title>YesPlayMusic Remote</title>'),
        ('/style.css', '.speaker-pill'),
        ('/app.js', 'report_position'),
      ]) {
        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:$port$path'),
        );
        final res = await req.close();
        expect(res.statusCode, 200);
        final body = await utf8.decoder.bind(res).join();
        expect(body, contains(expectedFragment));
      }
    } finally {
      client.close(force: true);
      await srv.stop();
      app.dispose();
    }
  });
}
