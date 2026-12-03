import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Represents an audio-capable endpoint in the Connect speaker switcher.
class OutputDevice {
  OutputDevice({
    required this.id,
    required this.name,
    required this.kind,
    required this.canPlayAudio,
    required this.connected,
    this.isHost = false,
  });

  final String id;
  String name;
  final String kind; // 'desktop', 'phone', 'browser'
  final bool canPlayAudio;
  bool connected;
  final bool isHost;

  Map<String, Object?> toJson({required bool isActive}) => {
    'id': id,
    'name': name,
    'kind': kind,
    'canPlayAudio': canPlayAudio,
    'connected': connected,
    'isActive': isActive,
  };
}

/// Manages connected Phone Remote WebSocket clients and Spotify Connect-style
/// speaker handoff between the desktop app ('host') and remote browsers/phones.
class OutputRegistry {
  OutputRegistry({
    required String hostName,
    this.gracePeriod = const Duration(seconds: 3),
    required this.onPauseForSafety,
    required this.onHostActivate,
    required this.onHostYield,
    required this.onStateChanged,
    required this.buildActivatePayload,
  }) : _hostDevice = OutputDevice(
         id: 'host',
         name: hostName,
         kind: 'desktop',
         canPlayAudio: true,
         connected: true,
         isHost: true,
       );

  final Duration gracePeriod;
  final Future<void> Function() onPauseForSafety;
  final Future<void> Function() onHostActivate;
  final Future<void> Function() onHostYield;
  final void Function() onStateChanged;
  final Map<String, Object?> Function(int generation) buildActivatePayload;

  final OutputDevice _hostDevice;
  final Map<WebSocket, String> _wsToClientId = {};
  final Map<String, ({WebSocket ws, OutputDevice device})> _clients = {};

  String _activeDeviceId = 'host';
  int _generation = 0;
  Timer? _graceTimer;
  String? _graceClientId;

  String get activeDeviceId => _activeDeviceId;
  int get generation => _generation;
  bool get isHostActive => _activeDeviceId == 'host';
  bool get hasActiveRemote => _activeDeviceId != 'host';
  int get wsCount => _wsToClientId.length;

  List<OutputDevice> get devices => [
    _hostDevice,
    for (final c in _clients.values)
      if (c.device.canPlayAudio) c.device,
  ];

  OutputDevice get activeDevice {
    if (_activeDeviceId == 'host') return _hostDevice;
    return _clients[_activeDeviceId]?.device ?? _hostDevice;
  }

  Map<String, Object?> snapshot() => {
    'activeDeviceId': _activeDeviceId,
    'generation': _generation,
    'devices': [
      for (final d in devices) d.toJson(isActive: d.id == _activeDeviceId),
    ],
  };

  void attachSocket(WebSocket ws) {
    _wsToClientId.putIfAbsent(ws, () => '');
  }

  Future<void> handleHello(
    WebSocket ws, {
    required String clientId,
    required String name,
    required String kind,
    required bool canPlayAudio,
  }) async {
    final cid = clientId.trim();
    if (cid.isEmpty || cid == 'host') return;

    final prevSocket = _clients[cid]?.ws;
    if (prevSocket != null && !identical(prevSocket, ws)) {
      _wsToClientId.remove(prevSocket);
      try {
        await prevSocket.close();
      } catch (_) {}
    }

    _wsToClientId[ws] = cid;
    final cleanName = name.trim().isEmpty
        ? (kind == 'phone' ? 'Mobile Speaker' : 'Browser Speaker')
        : name.trim();
    final cleanKind = const {'phone', 'browser'}.contains(kind)
        ? kind
        : 'browser';

    final existing = _clients[cid];
    if (existing != null) {
      existing.device.name = cleanName;
      existing.device.connected = true;
      _clients[cid] = (ws: ws, device: existing.device);
    } else {
      _clients[cid] = (
        ws: ws,
        device: OutputDevice(
          id: cid,
          name: cleanName,
          kind: cleanKind,
          canPlayAudio: canPlayAudio,
          connected: true,
        ),
      );
    }

    if (_graceClientId == cid) {
      _graceTimer?.cancel();
      _graceTimer = null;
      _graceClientId = null;
      _activeDeviceId = cid;
      sendToClient(cid, buildActivatePayload(_generation));
    }

    onStateChanged();
  }

  bool renameDevice(String deviceId, String newName) {
    final clean = newName.trim();
    if (clean.isEmpty) return false;
    if (deviceId == 'host') {
      _hostDevice.name = clean;
      onStateChanged();
      return true;
    }
    final entry = _clients[deviceId];
    if (entry == null) return false;
    entry.device.name = clean;
    onStateChanged();
    return true;
  }

  Future<bool> transfer(String deviceId) async {
    if (deviceId == 'host') {
      _graceTimer?.cancel();
      _graceTimer = null;
      _graceClientId = null;
      final prev = _activeDeviceId;
      if (prev != 'host') {
        sendToClient(prev, {'type': 'output_yield', 'generation': _generation});
      }
      _generation++;
      _activeDeviceId = 'host';
      await onHostActivate();
      onStateChanged();
      return true;
    }

    final target = _clients[deviceId];
    if (target == null ||
        !target.device.canPlayAudio ||
        !target.device.connected) {
      return false;
    }

    _graceTimer?.cancel();
    _graceTimer = null;
    _graceClientId = null;

    final prev = _activeDeviceId;
    if (prev == 'host') {
      await onHostYield();
    } else if (prev != deviceId) {
      sendToClient(prev, {'type': 'output_yield', 'generation': _generation});
    }

    _generation++;
    _activeDeviceId = deviceId;
    sendToClient(deviceId, buildActivatePayload(_generation));
    onStateChanged();
    return true;
  }

  void notifyActiveRemote(Map<String, Object?> payload) {
    if (_activeDeviceId == 'host') return;
    sendToClient(_activeDeviceId, payload);
  }

  bool isAuthorizedReporter(String clientId, int generation) =>
      clientId.isNotEmpty &&
      _activeDeviceId == clientId &&
      generation == _generation;

  String? clientIdForSocket(WebSocket ws) {
    final id = _wsToClientId[ws];
    return (id == null || id.isEmpty) ? null : id;
  }

  void handleSocketClosed(WebSocket ws) {
    final cid = _wsToClientId.remove(ws);
    if (cid == null || cid.isEmpty) {
      onStateChanged();
      return;
    }
    final existing = _clients[cid];
    if (existing == null || !identical(existing.ws, ws)) {
      onStateChanged();
      return;
    }

    if (_activeDeviceId == cid) {
      existing.device.connected = false;
      _graceClientId = cid;
      _graceTimer?.cancel();
      _graceTimer = Timer(gracePeriod, () {
        unawaited(_expireGrace(cid));
      });
      onStateChanged();
    } else {
      _clients.remove(cid);
      onStateChanged();
    }
  }

  Future<void> _expireGrace(String cid) async {
    if (_graceClientId != cid) return;
    _graceClientId = null;
    _graceTimer = null;
    final entry = _clients[cid];
    if (entry != null && !entry.device.connected) {
      _clients.remove(cid);
    }
    if (_activeDeviceId == cid) {
      _generation++;
      _activeDeviceId = 'host';
      await onPauseForSafety();
      onStateChanged();
    }
  }

  void sendToClient(String clientId, Map<String, Object?> message) {
    final target = _clients[clientId];
    if (target == null) return;
    try {
      target.ws.add(jsonEncode(message));
    } catch (_) {}
  }

  void broadcastText(String text) {
    for (final ws in _wsToClientId.keys.toList()) {
      try {
        ws.add(text);
      } catch (_) {}
    }
  }

  Future<void> closeAll() async {
    _graceTimer?.cancel();
    _graceTimer = null;
    _graceClientId = null;
    if (_activeDeviceId != 'host') {
      _activeDeviceId = 'host';
      _generation++;
      await onPauseForSafety();
    }
    for (final ws in _wsToClientId.keys.toList()) {
      try {
        await ws.close();
      } catch (_) {}
    }
    _wsToClientId.clear();
    _clients.clear();
  }
}
