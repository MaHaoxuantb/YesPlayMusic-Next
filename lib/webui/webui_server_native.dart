// Desktop in-app Phone Remote HTTP + WebSocket server with Connect speaker switcher.
//
// Serves the built-in lightweight Phone Remote UI (`assets/remote/`) and exposes:
//   GET  /api/bootstrap              Remote metadata and playback + Connect snapshot
//   GET  /api/remote/lyrics          Parsed lyrics for the currently active track
//   POST /api/remote/<action>        Remote playback & Connect output transfer/rename
//   POST /api/auth/login             Exchanges a token for an HttpOnly session cookie
//   GET  /api/stream?source=&id=     Audio stream proxy with Range support (cache + local + remote)
//   GET  /api/cover?url=             Cover image proxy (local files + remote cached images)
//   GET  /api/ws                     WebSocket Connect + live playback sync

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import '../cache/image_cache.dart';
import '../music/models.dart' as m;
import '../music/source.dart';
import '../net/proxy.dart';
import '../state.dart';
import '../system.dart';
import '../version.dart';
import 'config.dart';
import 'output_registry.dart';

class WebUiServer {
  WebUiServer(
    this.app, {
    this.onStatusChanged,
    this.webDirOverride,
    Duration gracePeriod = const Duration(seconds: 3),
  }) {
    output = OutputRegistry(
      hostName: _defaultHostName(),
      gracePeriod: gracePeriod,
      onPauseForSafety: app.onRemoteOutputSafetyPause,
      onHostActivate: app.onHostOutputActivated,
      onHostYield: app.onHostOutputYielded,
      onStateChanged: () {
        _scheduleStateBroadcast();
        onStatusChanged?.call();
      },
      buildActivatePayload: app.buildRemoteActivatePayload,
    );
  }

  final AppState app;
  final void Function()? onStatusChanged;

  /// Optional override for tests or custom remote UI directories.
  final String? webDirOverride;

  late final OutputRegistry output;

  HttpServer? _http;
  HttpClient? _proxyClient;
  WebUiConfig _config = const WebUiConfig();
  String? _error;
  bool _listeningState = false;
  Timer? _posBroadcast;
  Timer? _stateDebounce;
  String? _lastStateJson;
  List<String> _lanAddresses = const [];
  String? _resolvedWebDir;

  final Map<String, ({m.AudioStream stream, DateTime expiresAt})> _streamCache =
      {};
  static const _streamCacheTtl = Duration(seconds: 60);
  static const _streamCacheMax = 64;

  final Map<String, ({String etag, List<int> raw, List<int> gzip})>
  _assetCache = {};
  static const _gzipMaxFileBytes = 16 * 1024 * 1024;

  static const _bundledAssets = {
    'index.html': 'assets/remote/index.html',
    'style.css': 'assets/remote/style.css',
    'app.js': 'assets/remote/app.js',
  };

  WebUiConfig get config => _config;
  bool get running => _http != null;
  String? get error => _error;
  int get clientCount => output.wsCount;
  List<String> get lanAddresses => _lanAddresses;
  bool get hasWebBundle => true;

  static String _defaultHostName() {
    try {
      final host = Platform.localHostname.trim();
      if (host.isNotEmpty) return host;
    } catch (_) {}
    return 'Desktop';
  }

  Future<void> applyConfig(WebUiConfig next) async {
    final prev = _config;
    _config = next;

    if (!next.enabled) {
      await stop();
      return;
    }

    if (next.allowLan && next.token.isEmpty) {
      _config = next.copyWith(token: WebUiConfig.generateToken());
    }

    final needRestart =
        _http == null ||
        prev.port != _config.port ||
        prev.allowLan != _config.allowLan;
    if (needRestart) {
      await _start(_config.port, _config.allowLan);
    } else {
      onStatusChanged?.call();
    }
  }

  Future<void> _start(int port, bool allowLan) async {
    await stop(notify: false);
    _error = null;
    _resolvedWebDir = _findOverrideWebDir();
    _lanAddresses = await _discoverLanIps();
    try {
      final addr = allowLan
          ? InternetAddress.anyIPv4
          : InternetAddress.loopbackIPv4;
      final server = await HttpServer.bind(addr, port);
      _http = server;
      setRemoteKeepAwake(true);
      if (!_listeningState) {
        app.addListener(_onAppStateChanged);
        _listeningState = true;
      }
      _posBroadcast = Timer.periodic(const Duration(milliseconds: 500), (_) {
        if (output.wsCount == 0 || !app.playing || !output.isHostActive) {
          return;
        }
        output.broadcastText(
          jsonEncode({
            'type': 'position',
            'posMs': (app.pos.value * 1000).round(),
            'durMs': (app.playbackDuration * 1000).round(),
            'playing': app.playing,
          }),
        );
      });
      server.listen(
        _handleHttp,
        onError: (Object e) {
          _error = '$e';
          onStatusChanged?.call();
        },
      );
      onStatusChanged?.call();
    } catch (e) {
      setRemoteKeepAwake(false);
      _error = '$e';
      onStatusChanged?.call();
    }
  }

  Future<void> stop({bool notify = true}) async {
    setRemoteKeepAwake(false);
    _posBroadcast?.cancel();
    _posBroadcast = null;
    _stateDebounce?.cancel();
    _stateDebounce = null;
    _lastStateJson = null;
    _streamCache.clear();
    _assetCache.clear();
    _proxyClient?.close(force: true);
    _proxyClient = null;
    if (_listeningState) {
      app.removeListener(_onAppStateChanged);
      _listeningState = false;
    }
    await output.closeAll();
    final h = _http;
    _http = null;
    if (h != null) {
      await h.close(force: true);
    }
    if (notify) onStatusChanged?.call();
  }

  void notifyOutputChanged() {
    _scheduleStateBroadcast();
  }

  void _onAppStateChanged() {
    _scheduleStateBroadcast();
  }

  void _scheduleStateBroadcast() {
    if (output.wsCount == 0) return;
    if (_stateDebounce?.isActive ?? false) return;
    _stateDebounce = Timer(const Duration(milliseconds: 40), () {
      if (output.wsCount == 0) return;
      final text = jsonEncode({'type': 'state', 'data': _playbackSnapshot()});
      if (text == _lastStateJson) return;
      _lastStateJson = text;
      output.broadcastText(text);
    });
  }

  String? _findOverrideWebDir() {
    if (webDirOverride != null) {
      final d = Directory(webDirOverride!);
      if (File(p.join(d.path, 'index.html')).existsSync()) return d.path;
    }
    final local = Directory(p.join(Directory.current.path, 'assets', 'remote'));
    if (File(p.join(local.path, 'index.html')).existsSync()) return local.path;
    return null;
  }

  static Future<List<String>> _discoverLanIps() async {
    try {
      final ifaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final ips = <String>[];
      for (final iface in ifaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (!ip.startsWith('169.254.') && !ips.contains(ip)) {
            ips.add(ip);
          }
        }
      }
      return ips;
    } catch (_) {
      return const [];
    }
  }

  bool _isLoopback(HttpRequest req) {
    final remote = req.connectionInfo?.remoteAddress;
    if (remote == null) return false;
    return remote.isLoopback ||
        remote.address == '127.0.0.1' ||
        remote.address == '::1';
  }

  bool _checkAuth(HttpRequest req) {
    final token = _config.token;
    if (token.isEmpty) return true;
    if (_isLoopback(req)) return true;

    final q = req.uri.queryParameters['token'];
    if (q != null && _constEq(q, token)) return true;

    final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    if (auth.startsWith('Bearer ') && _constEq(auth.substring(7), token)) {
      return true;
    }

    for (final c in req.cookies) {
      if (c.name == 'ypm_token' && _constEq(c.value, token)) return true;
    }
    return false;
  }

  static bool _constEq(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  Future<void> _handleHttp(HttpRequest req) async {
    try {
      final path = req.uri.path;

      if (path == '/api/auth/login' && req.method == 'POST') {
        await _handleLogin(req);
        return;
      }

      final qToken = req.uri.queryParameters['token'];
      if (qToken != null &&
          _config.token.isNotEmpty &&
          _constEq(qToken, _config.token)) {
        req.response.cookies.add(
          Cookie('ypm_token', _config.token)
            ..httpOnly = true
            ..path = '/'
            ..sameSite = SameSite.lax,
        );
        if (path == '/' || path.isEmpty) {
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(HttpHeaders.locationHeader, '/');
          await req.response.close();
          return;
        }
      }

      if (!_checkAuth(req)) {
        if (path.startsWith('/api/')) {
          await _sendJson(req, {'error': 'Unauthorized'}, status: 401);
        } else {
          req.response.statusCode = HttpStatus.unauthorized;
          req.response.headers.contentType = ContentType.html;
          req.response.write(_unauthorizedHtml());
          await req.response.close();
        }
        return;
      }

      if (path == '/api/ws') {
        await _handleWs(req);
        return;
      }
      if (path == '/api/bootstrap' && req.method == 'GET') {
        await _sendJson(req, _bootstrapPayload());
        return;
      }
      if (path == '/api/remote/lyrics' && req.method == 'GET') {
        await _sendJson(req, app.remoteLyricsSnapshot());
        return;
      }
      if (path == '/api/stream' && req.method == 'GET') {
        await _handleStreamProxy(req);
        return;
      }
      if (path == '/api/cover' && req.method == 'GET') {
        await _handleCoverProxy(req);
        return;
      }
      if (path.startsWith('/api/remote/') && req.method == 'POST') {
        await _handleRemoteControl(req);
        return;
      }

      await _handleStatic(req);
    } catch (e) {
      try {
        await _sendJson(req, {'error': '$e'}, status: 500);
      } catch (_) {}
    }
  }

  Future<void> _handleLogin(HttpRequest req) async {
    final bodyText = await utf8.decoder.bind(req).join();
    final args = bodyText.trim().isEmpty
        ? const <String, dynamic>{}
        : (jsonDecode(bodyText) as Map).cast<String, dynamic>();
    final token = '${args['token'] ?? ''}'.trim();
    if (_config.token.isEmpty || _constEq(token, _config.token)) {
      if (_config.token.isNotEmpty) {
        req.response.cookies.add(
          Cookie('ypm_token', _config.token)
            ..httpOnly = true
            ..path = '/'
            ..sameSite = SameSite.lax,
        );
      }
      await _sendJson(req, {'ok': true});
    } else {
      await _sendJson(req, {
        'ok': false,
        'error': 'Invalid token',
      }, status: 401);
    }
  }

  Future<void> _handleWs(HttpRequest req) async {
    final ws = await WebSocketTransformer.upgrade(req);
    output.attachSocket(ws);
    onStatusChanged?.call();
    final initial = jsonEncode({'type': 'state', 'data': _playbackSnapshot()});
    _lastStateJson = initial;
    ws.add(initial);
    ws.listen(
      (raw) => unawaited(_handleWsMessage(ws, raw)),
      onDone: () => output.handleSocketClosed(ws),
      onError: (_) => output.handleSocketClosed(ws),
    );
  }

  Future<void> _handleWsMessage(WebSocket ws, Object? raw) async {
    if (raw is! String) return;
    try {
      final msg = jsonDecode(raw);
      if (msg is! Map) return;
      final type = '${msg['type'] ?? ''}';
      switch (type) {
        case 'hello':
          await output.handleHello(
            ws,
            clientId: '${msg['clientId'] ?? ''}',
            name: '${msg['name'] ?? ''}',
            kind: '${msg['kind'] ?? 'phone'}',
            canPlayAudio: msg['canPlayAudio'] != false,
          );
        case 'transfer':
          final targetId = '${msg['deviceId'] ?? ''}';
          if (msg['play'] is bool) {
            app.setPlayingFromRemote(msg['play'] == true);
          }
          await output.transfer(targetId);
        case 'rename_device':
          output.renameDevice(
            '${msg['deviceId'] ?? ''}',
            '${msg['name'] ?? ''}',
          );
        case 'report_position':
          final cid = output.clientIdForSocket(ws) ?? '';
          final gen = (msg['generation'] as num?)?.toInt() ?? -1;
          if (!output.isAuthorizedReporter(cid, gen)) return;
          final posMs = (msg['posMs'] as num?)?.toInt();
          final durMs = (msg['durMs'] as num?)?.toInt();
          if (posMs != null) {
            app.onRemoteOutputPosition(posMs, durMs: durMs);
            output.broadcastText(
              jsonEncode({
                'type': 'position',
                'posMs': posMs,
                'durMs': durMs ?? (app.playbackDuration * 1000).round(),
                'playing': app.playing,
              }),
            );
          }
        case 'report_ended':
          final cid = output.clientIdForSocket(ws) ?? '';
          final gen = (msg['generation'] as num?)?.toInt() ?? -1;
          if (!output.isAuthorizedReporter(cid, gen)) return;
          final key = '${msg['trackKey'] ?? ''}';
          app.onRemoteOutputEnded(key);
        case 'report_error':
          final cid = output.clientIdForSocket(ws) ?? '';
          final gen = (msg['generation'] as num?)?.toInt() ?? -1;
          if (!output.isAuthorizedReporter(cid, gen)) return;
          app.onRemoteOutputError('${msg['message'] ?? 'Playback failed'}');
        case 'ping':
          ws.add(jsonEncode({'type': 'pong'}));
      }
    } catch (_) {}
  }

  Map<String, Object?> _bootstrapPayload() => {
    'version': appVersion,
    'mode': 'remote',
    'lang': app.lang,
    'isDark': app.isDark,
    'swatch': app.swatch,
    'playback': _playbackSnapshot(),
  };

  Map<String, Object?> _playbackSnapshot() {
    final cur = app.track;
    return {
      'playing': app.playing,
      'posMs': (app.pos.value * 1000).round(),
      'durMs': (app.playbackDuration * 1000).round(),
      'trackSeq': app.trackSeq,
      'volume': app.volume,
      'muted': app.muted,
      'shuffle': app.shuffle,
      'loopMode': app.repeatMode.name,
      'index': app.index,
      'queueName': app.queueName,
      'sourceId': app.sourceId,
      'track': cur.ref?.toJson(),
      'queue': [
        for (final t in app.queue)
          if (t.ref != null) t.ref!.toJson(),
      ],
      'output': output.snapshot(),
    };
  }

  HttpClient _ensureProxyClient() {
    final existing = _proxyClient;
    if (existing != null) return existing;
    final c = HttpClient()
      ..userAgent = 'YesPlayMusic'
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 30);
    final proxy = systemProxy();
    if (proxy != null) c.findProxy = proxy.findProxy;
    _proxyClient = c;
    return c;
  }

  Future<m.AudioStream> _resolveStream(
    Source s,
    String sourceId,
    String trackId,
    String quality,
  ) async {
    if (sourceId != 'local') {
      final cached = await app.audioCache.get(
        '${app.cacheSpace(sourceId)}/$trackId',
      );
      if (cached != null) return cached;
    }
    final key = '$sourceId\x00$trackId\x00$quality';
    final now = DateTime.now();
    final cached = _streamCache[key];
    if (cached != null && now.isBefore(cached.expiresAt)) {
      return cached.stream;
    }
    final stream = await s.stream(trackId, quality: quality);
    if (stream.url.isNotEmpty) {
      if (_streamCache.length >= _streamCacheMax) {
        _streamCache.remove(_streamCache.keys.first);
      }
      _streamCache[key] = (stream: stream, expiresAt: now.add(_streamCacheTtl));
    }
    return stream;
  }

  Future<void> _handleStreamProxy(HttpRequest req) async {
    final sourceId = req.uri.queryParameters['source'] ?? '';
    final trackId = req.uri.queryParameters['id'] ?? '';
    final quality = req.uri.queryParameters['quality'] ?? 'high';
    final s = app.sources[sourceId];
    if (s == null || trackId.isEmpty) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    final stream = await _resolveStream(s, sourceId, trackId, quality);
    final url = stream.url;
    if (url.isEmpty) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    if (url.startsWith('file://') || !url.contains('://')) {
      final path = url.startsWith('file://')
          ? Uri.parse(url).toFilePath()
          : url;
      await _serveFileWithRange(req, File(path), _audioMime(stream.type, path));
      return;
    }

    final client = _ensureProxyClient();
    final upstreamReq = await client.getUrl(Uri.parse(url));
    stream.headers.forEach((k, v) => upstreamReq.headers.set(k, v));
    final range = req.headers.value(HttpHeaders.rangeHeader);
    if (range != null) {
      upstreamReq.headers.set(HttpHeaders.rangeHeader, range);
    }
    final upstreamRes = await upstreamReq.close();
    req.response.statusCode = upstreamRes.statusCode;
    req.response.headers.set(
      HttpHeaders.contentTypeHeader,
      upstreamRes.headers.value(HttpHeaders.contentTypeHeader) ??
          _audioMime(stream.type, url),
    );
    req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    final contentRange = upstreamRes.headers.value(
      HttpHeaders.contentRangeHeader,
    );
    if (contentRange != null) {
      req.response.headers.set(HttpHeaders.contentRangeHeader, contentRange);
    }
    if (upstreamRes.contentLength >= 0) {
      req.response.contentLength = upstreamRes.contentLength;
    }
    await upstreamRes.pipe(req.response);
  }

  Future<void> _serveFileWithRange(
    HttpRequest req,
    File file,
    String mime,
  ) async {
    if (!await file.exists()) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final total = await file.length();
    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    req.response.headers.set(HttpHeaders.contentTypeHeader, mime);
    req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final spec = rangeHeader.substring('bytes='.length).split(',').first;
      final parts = spec.split('-');
      final start = int.tryParse(parts[0]) ?? 0;
      final end = (parts.length > 1 && parts[1].isNotEmpty)
          ? (int.tryParse(parts[1]) ?? (total - 1))
          : (total - 1);
      final clampedStart = start.clamp(0, total - 1);
      final clampedEnd = end.clamp(clampedStart, total - 1);
      final len = clampedEnd - clampedStart + 1;

      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $clampedStart-$clampedEnd/$total',
      );
      req.response.contentLength = len;
      await file.openRead(clampedStart, clampedEnd + 1).pipe(req.response);
      return;
    }

    req.response.statusCode = HttpStatus.ok;
    req.response.contentLength = total;
    await file.openRead().pipe(req.response);
  }

  Future<void> _handleCoverProxy(HttpRequest req) async {
    final raw = req.uri.queryParameters['url'] ?? '';
    if (raw.isEmpty) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      final bytes = await ImageDiskCache.instance.bytes(raw);
      if (bytes.isEmpty) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
      final etag =
          '"${raw.hashCode.toRadixString(16)}-${bytes.length.toRadixString(16)}"';
      req.response.headers.set(HttpHeaders.etagHeader, etag);
      req.response.headers.set(
        HttpHeaders.cacheControlHeader,
        'public, max-age=86400',
      );
      if (_matchesEtag(req, etag)) {
        req.response.statusCode = HttpStatus.notModified;
        await req.response.close();
        return;
      }
      req.response.headers.set(
        HttpHeaders.contentTypeHeader,
        _guessImageMime(bytes),
      );
      req.response.contentLength = bytes.length;
      req.response.add(bytes);
      await req.response.close();
      return;
    }

    final filePath = raw.startsWith('file://')
        ? Uri.parse(raw).toFilePath()
        : raw;
    final file = File(filePath);
    if (!await file.exists()) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final stat = await file.stat();
    final etag =
        '"${stat.size.toRadixString(16)}-${stat.modified.millisecondsSinceEpoch.toRadixString(16)}"';
    req.response.headers.set(HttpHeaders.etagHeader, etag);
    req.response.headers.set(
      HttpHeaders.cacheControlHeader,
      'public, max-age=86400',
    );
    if (_matchesEtag(req, etag)) {
      req.response.statusCode = HttpStatus.notModified;
      await req.response.close();
      return;
    }
    final bytes = await file.readAsBytes();
    req.response.headers.set(
      HttpHeaders.contentTypeHeader,
      _guessImageMime(bytes),
    );
    req.response.contentLength = bytes.length;
    req.response.add(bytes);
    await req.response.close();
  }

  Future<void> _handleRemoteControl(HttpRequest req) async {
    final action = req.uri.path.substring('/api/remote/'.length);
    final bodyText = await utf8.decoder.bind(req).join();
    final args = bodyText.trim().isEmpty
        ? const <String, dynamic>{}
        : (jsonDecode(bodyText) as Map).cast<String, dynamic>();

    switch (action) {
      case 'play':
        app.play();
      case 'pause':
        app.pause();
      case 'toggle':
        app.togglePlay();
      case 'next':
        app.next();
      case 'prev':
        app.prev();
      case 'seek':
        final sec = (args['seconds'] as num?)?.toDouble() ?? 0;
        app.seekTo(sec);
      case 'volume':
        final v = (args['volume'] as num?)?.toDouble() ?? 1.0;
        app.setVolume(v.clamp(0.0, 1.0));
      case 'mute':
        app.toggleMute();
      case 'shuffle':
        app.toggleShuffle();
      case 'loop':
        final modeName = args['mode'] as String?;
        if (modeName != null) {
          final mode = LoopMode.values.firstWhere(
            (m) => m.name == modeName,
            orElse: () => LoopMode.off,
          );
          app.setLoopMode(mode);
        } else {
          app.toggleRepeat();
        }
      case 'playQueueAt':
        final idx = (args['index'] as num?)?.toInt() ?? 0;
        if (idx >= 0 && idx < app.queue.length) {
          app.playQueueAt(idx);
        }
      case 'removeQueueAt':
        final idx = (args['index'] as num?)?.toInt() ?? -1;
        if (idx >= 0 && idx < app.queue.length) {
          app.removeQueueAt(idx);
        }
      case 'clearQueue':
        app.clearQueue();
      case 'transfer':
        final deviceId = '${args['deviceId'] ?? ''}';
        if (args['play'] is bool) {
          app.setPlayingFromRemote(args['play'] == true);
        }
        final ok = await output.transfer(deviceId);
        if (!ok) {
          await _sendJson(req, {
            'ok': false,
            'error': 'Speaker unavailable: $deviceId',
          }, status: 404);
          return;
        }
      case 'renameDevice':
        final ok = output.renameDevice(
          '${args['deviceId'] ?? ''}',
          '${args['name'] ?? ''}',
        );
        if (!ok) {
          await _sendJson(req, {
            'ok': false,
            'error': 'Speaker not found',
          }, status: 404);
          return;
        }
      default:
        await _sendJson(req, {'error': 'Unknown action: $action'}, status: 400);
        return;
    }

    await _sendJson(req, {'ok': true, 'playback': _playbackSnapshot()});
  }

  Future<void> _handleStatic(HttpRequest req) async {
    var rel = req.uri.path;
    if (rel.startsWith('/')) rel = rel.substring(1);
    if (rel.isEmpty) rel = 'index.html';

    // Serve from custom test/dev directory override first if set, else bundled Flutter assets.
    final overrideDir = _resolvedWebDir;
    if (overrideDir != null) {
      final resolved = p.normalize(p.join(overrideDir, rel));
      if (!p.isWithin(overrideDir, resolved) && resolved != overrideDir) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }
      var file = File(resolved);
      if (!await file.exists()) file = File(p.join(overrideDir, 'index.html'));
      if (await file.exists()) {
        await _serveDiskAsset(req, file);
        return;
      }
    }

    final assetKey = _bundledAssets.containsKey(rel) ? rel : 'index.html';
    final assetPath = _bundledAssets[assetKey]!;
    var cached = _assetCache[assetPath];
    if (cached == null) {
      try {
        final data = await rootBundle.load(assetPath);
        final raw = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        final gz = raw.length >= 256 ? gzip.encode(raw) : raw;
        final etag = '"${assetKey.hashCode.toRadixString(16)}-${raw.length}"';
        cached = (etag: etag, raw: raw, gzip: gz);
        _assetCache[assetPath] = cached;
      } catch (_) {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
        return;
      }
    }

    final isEntrypoint = assetKey == 'index.html';
    req.response.headers.set(HttpHeaders.etagHeader, cached.etag);
    req.response.headers.set(
      HttpHeaders.cacheControlHeader,
      isEntrypoint ? 'no-cache' : 'public, max-age=86400',
    );
    if (_matchesEtag(req, cached.etag)) {
      req.response.statusCode = HttpStatus.notModified;
      await req.response.close();
      return;
    }

    final mime = _staticMime(assetKey);
    req.response.headers.set(HttpHeaders.contentTypeHeader, mime);
    if (_acceptsGzip(req) && cached.raw.length >= 256) {
      req.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      req.response.headers.set(HttpHeaders.varyHeader, 'Accept-Encoding');
      req.response.contentLength = cached.gzip.length;
      req.response.add(cached.gzip);
    } else {
      req.response.contentLength = cached.raw.length;
      req.response.add(cached.raw);
    }
    await req.response.close();
  }

  Future<void> _serveDiskAsset(HttpRequest req, File file) async {
    final stat = await file.stat();
    final modifiedUtc = stat.modified.toUtc();
    final etag =
        '"${stat.size.toRadixString(16)}-${stat.modified.millisecondsSinceEpoch.toRadixString(16)}"';
    final name = p.basename(file.path);
    final isEntrypoint = name == 'index.html';

    req.response.headers.set(HttpHeaders.etagHeader, etag);
    req.response.headers.set(
      HttpHeaders.lastModifiedHeader,
      HttpDate.format(modifiedUtc),
    );
    req.response.headers.set(
      HttpHeaders.cacheControlHeader,
      isEntrypoint ? 'no-cache' : 'public, max-age=86400',
    );

    if (_matchesEtag(req, etag) || _notModifiedSince(req, modifiedUtc)) {
      req.response.statusCode = HttpStatus.notModified;
      await req.response.close();
      return;
    }

    final mime = _staticMime(file.path);
    req.response.headers.set(HttpHeaders.contentTypeHeader, mime);

    if (_acceptsGzip(req) &&
        _isCompressibleMime(mime) &&
        stat.size >= 256 &&
        stat.size <= _gzipMaxFileBytes) {
      var cached = _assetCache[file.path];
      if (cached == null || cached.etag != etag) {
        final raw = await file.readAsBytes();
        cached = (etag: etag, raw: raw, gzip: gzip.encode(raw));
        _assetCache[file.path] = cached;
      }
      req.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      req.response.headers.set(HttpHeaders.varyHeader, 'Accept-Encoding');
      req.response.contentLength = cached.gzip.length;
      req.response.add(cached.gzip);
      await req.response.close();
      return;
    }

    req.response.contentLength = stat.size;
    await file.openRead().pipe(req.response);
  }

  static bool _acceptsGzip(HttpRequest req) {
    final ae = req.headers.value(HttpHeaders.acceptEncodingHeader);
    return ae != null && ae.toLowerCase().contains('gzip');
  }

  static bool _isCompressibleMime(String mime) =>
      mime.startsWith('text/') ||
      mime.startsWith('application/javascript') ||
      mime.startsWith('application/json') ||
      mime == 'application/wasm' ||
      mime == 'image/svg+xml';

  static bool _matchesEtag(HttpRequest req, String etag) {
    final inm = req.headers.value(HttpHeaders.ifNoneMatchHeader);
    if (inm == null || inm.isEmpty) return false;
    if (inm.trim() == '*') return true;
    for (final part in inm.split(',')) {
      final candidate = part.trim();
      if (candidate == etag || candidate == 'W/$etag') return true;
    }
    return false;
  }

  static bool _notModifiedSince(HttpRequest req, DateTime modifiedUtc) {
    final ims = req.headers.value(HttpHeaders.ifModifiedSinceHeader);
    if (ims == null || ims.isEmpty) return false;
    try {
      final parsed = HttpDate.parse(ims);
      return !modifiedUtc.isAfter(parsed.add(const Duration(seconds: 1)));
    } catch (_) {
      return false;
    }
  }

  Future<void> _sendJson(
    HttpRequest req,
    Object? body, {
    int status = HttpStatus.ok,
  }) async {
    final raw = utf8.encode(jsonEncode(body));
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    if (_acceptsGzip(req) && raw.length >= 512) {
      final gz = gzip.encode(raw);
      req.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      req.response.headers.set(HttpHeaders.varyHeader, 'Accept-Encoding');
      req.response.contentLength = gz.length;
      req.response.add(gz);
    } else {
      req.response.contentLength = raw.length;
      req.response.add(raw);
    }
    await req.response.close();
  }

  static String _audioMime(String type, String pathOrUrl) {
    final ext = type.isNotEmpty
        ? type.toLowerCase()
        : p
              .extension(Uri.tryParse(pathOrUrl)?.path ?? pathOrUrl)
              .replaceFirst('.', '')
              .toLowerCase();
    return switch (ext) {
      'mp3' => 'audio/mpeg',
      'flac' => 'audio/flac',
      'm4a' || 'mp4' || 'aac' => 'audio/mp4',
      'ogg' => 'audio/ogg',
      'opus' => 'audio/opus',
      'wav' => 'audio/wav',
      'aiff' || 'aif' => 'audio/aiff',
      _ => 'application/octet-stream',
    };
  }

  static String _guessImageMime(List<int> b) {
    if (b.length >= 4 &&
        b[0] == 0x89 &&
        b[1] == 0x50 &&
        b[2] == 0x4E &&
        b[3] == 0x47) {
      return 'image/png';
    }
    if (b.length >= 2 && b[0] == 0xFF && b[1] == 0xD8) return 'image/jpeg';
    if (b.length >= 12 && b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46) {
      return 'image/webp';
    }
    return 'application/octet-stream';
  }

  static String _staticMime(String path) =>
      switch (p.extension(path).toLowerCase()) {
        '.html' => 'text/html; charset=utf-8',
        '.js' || '.mjs' => 'application/javascript; charset=utf-8',
        '.css' => 'text/css; charset=utf-8',
        '.json' => 'application/json; charset=utf-8',
        '.svg' => 'image/svg+xml',
        '.png' => 'image/png',
        '.jpg' || '.jpeg' => 'image/jpeg',
        '.webp' => 'image/webp',
        _ => 'application/octet-stream',
      };

  static String _unauthorizedHtml() => '''
<!doctype html>
<html>
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>YesPlayMusic Remote — Sign In</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; background:#0b0b0d; color:#f4f4f6;
         display:flex; align-items:center; justify-content:center; min-height:100vh; margin:0; padding:1rem; }
  form { background:#18181c; padding:1.75rem; border-radius:16px; max-width:340px; width:100%; border:1px solid #2b2b33; }
  h2 { margin:0 0 0.5rem; font-size:1.25rem; }
  p { margin:0 0 1.25rem; color:#9a9aa6; font-size:0.9rem; line-height:1.4; }
  input { width:100%; box-sizing:border-box; padding:0.75rem; border-radius:10px;
          border:1px solid #35353f; background:#0f0f12; color:#fff; font-size:0.95rem; margin-bottom:0.85rem; }
  button { width:100%; padding:0.75rem; border-radius:10px; border:0; background:#335eea;
           color:#fff; font-weight:600; font-size:0.95rem; cursor:pointer; }
  .err { color:#ff6b6b; font-size:0.85rem; margin-bottom:0.75rem; min-height:1.1em; }
</style>
</head>
<body>
  <form id="f">
    <h2>YesPlayMusic Remote</h2>
    <p>Scan the QR code on desktop or enter your access token.</p>
    <input id="t" type="password" placeholder="Access token" autocomplete="current-password" required>
    <div class="err" id="e"></div>
    <button type="submit">Connect</button>
  </form>
  <script>
    document.getElementById('f').addEventListener('submit', async (ev) => {
      ev.preventDefault();
      const t = document.getElementById('t').value.trim();
      const res = await fetch('/api/auth/login', {
        method: 'POST',
        headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({ token: t }),
      });
      if (res.ok) location.reload();
      else document.getElementById('e').textContent = 'Invalid token';
    });
  </script>
</body>
</html>
''';
}
