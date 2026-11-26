/*
Licensed under the Apache License, Version 2.0 (the "License");
http://www.apache.org/licenses/LICENSE-2.0

A wfweb-compatible voice endpoint: the subset of wfweb's browser WebSocket
protocol that a push-to-talk / listen strip needs (for example POTACAT's
wfweb-voice.js), served by HTCommander's web server at `/wfweb` so the strip
can listen to and transmit through the HT.

Protocol (from wfweb's CLAUDE.md "Audio Binary Protocol" and webserver.cpp):
  * Host -> client text on connect:
      {"type":"rigInfo","audioAvailable":true,"audioSampleRate":32000,...}
  * Client -> host text: {"cmd":"enableAudio"|"enableMic"|"setPTT","value":b}
  * Host -> client binary RX audio:
      [0x02][0x00][seq u16LE][rate/1000 u16LE][PCM int16LE mono]
  * Client -> host binary TX audio:
      [0x03][0x00][seq u16LE][reserved u16LE][PCM int16LE mono @ rate]

The advertised rate is 32 kHz, the radio audio path's native rate, so TX PCM
goes straight to `TransmitVoicePCM` with no resampling.

Transmit is guarded:
  * `setPTT true` is refused unless the host allows web voice transmit (a
    setting, off by default), no other client is keyed, and the radio is
    connected, not locked by another feature, not on the APRS channel, with its
    audio channel running.
  * Only the keyed client's frames are transmitted.
  * The transmission is released when frames stop for [stallTimeout], after
    [maxKeyed], when the client disconnects or turns its microphone off, and
    on [forceUnkey] (setting turned off, radio gone, rigctld `T 0`).

Pure Dart (no dart:io) so it can be unit-tested with fake peers and a fake
[RemoteRig].
*/

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../echolink/pcm_resampler.dart';
import 'remote_rig.dart';

/// A connected wfweb-protocol client.
abstract class WfwebPeer {
  int get id;
  void sendText(String message);
  void sendBinary(List<int> data);
}

class WfwebBridge {
  WfwebBridge({
    required this._rig,
    required this._txAllowed,
    void Function(String message)? onLog,
    this.stallTimeout = const Duration(seconds: 1),
    this.maxKeyed = const Duration(seconds: 180),
    this.prebufferSamples = 3200,
    this.chunkSamples = 640,
  }) : _log = onLog ?? ((_) {});

  /// Sample rate advertised to clients and used in both directions.
  static const int sampleRate = 32000;

  static const int _rxType = 0x02;
  static const int _txType = 0x03;
  static const int _headerBytes = 6;

  /// How long after our own unkey the radio's TX tail is not a conflict.
  static const Duration _ownTailGrace = Duration(seconds: 2);

  final RemoteRig _rig;
  final bool Function() _txAllowed;
  final void Function(String message) _log;

  /// Unkey when the keyed client sends no audio for this long.
  final Duration stallTimeout;

  /// Unkey after this long keyed, whatever the client does.
  final Duration maxKeyed;

  /// Samples buffered at key-up before the first transmit chunk (100 ms),
  /// absorbing network jitter.
  final int prebufferSamples;

  /// Samples per transmit chunk handed to the radio (20 ms).
  final int chunkSamples;

  final Map<int, WfwebPeer> _peers = <int, WfwebPeer>{};
  final Set<int> _rxClients = <int>{};
  final Set<int> _micClients = <int>{};
  final Map<int, LinearResampler> _resamplers = <int, LinearResampler>{};
  int _rxSeq = 0;

  int? _keyedBy;
  bool _primed = false;
  final BytesBuilder _txBuffer = BytesBuilder(copy: false);
  Timer? _stallTimer;
  Timer? _maxTimer;
  DateTime? _lastUnkeyAt;
  bool _disposed = false;

  /// The client currently transmitting, or null.
  int? get keyedBy => _keyedBy;

  /// Whether any client wants RX audio.
  bool get hasAudioClients => _rxClients.isNotEmpty;

  int get clientCount => _peers.length;

  // ---------------------------------------------------------------------------
  // Clients
  // ---------------------------------------------------------------------------

  void addClient(WfwebPeer peer) {
    if (_disposed) return;
    _peers[peer.id] = peer;
    peer.sendText(_rigInfo());
  }

  void removeClient(int id) {
    if (_peers.remove(id) == null) return;
    _rxClients.remove(id);
    _micClients.remove(id);
    if (_keyedBy == id) _unkey('client disconnected');
  }

  String _rigInfo() => jsonEncode(<String, Object?>{
    'type': 'rigInfo',
    'model': 'HTCommander',
    'connected': _rig.isConnected,
    'hasTransmit': true,
    'audioAvailable': true,
    'audioSampleRate': sampleRate,
    'txAudioAvailable': _txAllowed(),
    'modes': const <String>['FM', 'AM'],
  });

  void _sendJson(WfwebPeer peer, Map<String, Object?> message) {
    peer.sendText(jsonEncode(message));
  }

  void _sendError(WfwebPeer peer, String message) {
    _log('[wfweb] Client ${peer.id}: $message');
    _sendJson(peer, <String, Object?>{'type': 'error', 'message': message});
  }

  /// Re-sends rigInfo to every client, e.g. after the transmit setting or the
  /// radio's availability changed.
  void broadcastRigInfo() {
    final info = _rigInfo();
    for (final peer in _peers.values) {
      peer.sendText(info);
    }
  }

  // ---------------------------------------------------------------------------
  // Client -> host
  // ---------------------------------------------------------------------------

  void handleText(int id, String text) {
    final peer = _peers[id];
    if (peer == null || _disposed) return;
    Object? msg;
    try {
      msg = jsonDecode(text);
    } catch (_) {
      return;
    }
    if (msg is! Map) return;
    final cmd = msg['cmd'] ?? msg['type'];
    final on = msg['value'] == true;
    switch (cmd) {
      case 'enableAudio':
        if (on) {
          _rxClients.add(id);
          _ensureRadioAudio();
        } else {
          _rxClients.remove(id);
        }
        _sendJson(peer, <String, Object?>{
          'type': 'audioStatus',
          'enabled': on,
          'sampleRate': sampleRate,
        });
        break;
      case 'enableMic':
        if (on) {
          _micClients.add(id);
          _ensureRadioAudio();
        } else {
          _micClients.remove(id);
          if (_keyedBy == id) _unkey('microphone turned off');
        }
        _sendJson(peer, <String, Object?>{'type': 'micStatus', 'enabled': on});
        break;
      case 'setPTT':
        if (on) {
          _key(peer);
        } else if (_keyedBy == id) {
          _unkey('released');
        }
        break;
    }
  }

  /// Voice needs the radio's audio channel; turn it on for remote clients.
  void _ensureRadioAudio() {
    if (_rig.isConnected && !_rig.isAudioRunning) _rig.setAudio(true);
  }

  void handleBinary(int id, Uint8List data) {
    if (_disposed || _keyedBy != id) return;
    if (data.length <= _headerBytes || data[0] != _txType) return;
    final pcmLength = (data.length - _headerBytes) & ~1;
    if (pcmLength == 0) return;
    _txBuffer.add(
      Uint8List.fromList(
        Uint8List.sublistView(data, _headerBytes, _headerBytes + pcmLength),
      ),
    );
    _restartStallTimer();
    final threshold = (_primed ? chunkSamples : prebufferSamples) * 2;
    if (_txBuffer.length >= threshold) {
      _primed = true;
      _flushTx();
    }
  }

  // ---------------------------------------------------------------------------
  // Transmit
  // ---------------------------------------------------------------------------

  void _key(WfwebPeer peer) {
    if (_keyedBy == peer.id) return;
    final reason = _keyBlockedReason();
    if (reason != null) {
      _sendError(peer, reason);
      _sendJson(peer, <String, Object?>{'type': 'pttStatus', 'ptt': false});
      return;
    }
    _keyedBy = peer.id;
    _primed = false;
    _txBuffer.clear();
    _restartStallTimer();
    _maxTimer?.cancel();
    _maxTimer = Timer(maxKeyed, () => _unkey('maximum transmit time reached'));
    _log('[wfweb] Client ${peer.id} keyed');
    _sendJson(peer, <String, Object?>{'type': 'pttStatus', 'ptt': true});
  }

  String? _keyBlockedReason() {
    if (!_txAllowed()) {
      return 'Voice transmit from web clients is disabled in HTCommander '
          'settings';
    }
    if (_keyedBy != null) return 'Another client is transmitting';
    if (!_rig.isConnected) return 'No radio is connected';
    if (_rig.isLocked) return 'The radio is in use by another feature';
    if (_rig.isVfoAAprs) return 'VFO A is on the APRS channel';
    if (!_rig.isAudioRunning) {
      _ensureRadioAudio();
      return 'The radio audio channel is not running yet; try again';
    }
    // Right after our own unkey the radio is still finishing that run, so a
    // quick re-press must not be refused as "already transmitting".
    final last = _lastUnkeyAt;
    final ownTail =
        last != null && DateTime.now().difference(last) < _ownTailGrace;
    if (_rig.isTransmitting && !ownTail) {
      return 'The radio is already transmitting';
    }
    return null;
  }

  void _restartStallTimer() {
    _stallTimer?.cancel();
    _stallTimer = Timer(stallTimeout, () => _unkey('audio stream stalled'));
  }

  void _flushTx() {
    if (_txBuffer.isEmpty) return;
    _rig.sendVoicePcm(_txBuffer.takeBytes());
  }

  void _unkey(String reason) {
    final id = _keyedBy;
    if (id == null) return;
    _keyedBy = null;
    _stallTimer?.cancel();
    _stallTimer = null;
    _maxTimer?.cancel();
    _maxTimer = null;
    // Send whatever is buffered (a short press may never reach the prebuffer)
    // so the end of the transmission is not cut off, then release the hold.
    _flushTx();
    _primed = false;
    _rig.releaseVoiceHold();
    _lastUnkeyAt = DateTime.now();
    _log('[wfweb] Client $id unkeyed ($reason)');
    final peer = _peers[id];
    if (peer != null) {
      _sendJson(peer, <String, Object?>{'type': 'pttStatus', 'ptt': false});
    }
  }

  /// Ends any transmission in progress (setting turned off, radio gone,
  /// rigctld `T 0`).
  void forceUnkey(String reason) => _unkey(reason);

  /// The shared radio's state changed.
  void onRadioState(bool connected) {
    if (!connected) forceUnkey('radio disconnected');
    broadcastRigInfo();
  }

  // ---------------------------------------------------------------------------
  // Host -> client RX audio
  // ---------------------------------------------------------------------------

  /// Mirrors a buffer of host playback audio to clients that enabled audio,
  /// as 32 kHz mono 0x02 frames.
  void onHostPcm(Int16List pcm, int rate, int channels) {
    if (_disposed || _rxClients.isEmpty || pcm.isEmpty) return;
    Int16List mono = pcm;
    if (channels > 1) {
      final frames = pcm.length ~/ channels;
      mono = Int16List(frames);
      for (var i = 0; i < frames; i++) {
        var sum = 0;
        for (var c = 0; c < channels; c++) {
          sum += pcm[i * channels + c];
        }
        mono[i] = sum ~/ channels;
      }
    }
    if (rate != sampleRate && rate > 0) {
      final resampler = _resamplers.putIfAbsent(
        rate,
        () => LinearResampler(inputRate: rate, outputRate: sampleRate),
      );
      mono = resampler.process(mono);
    }
    if (mono.isEmpty) return;

    final frame = Uint8List(_headerBytes + mono.length * 2);
    final header = ByteData.sublistView(frame, 0, _headerBytes);
    frame[0] = _rxType;
    frame[1] = 0x00;
    header.setUint16(2, _rxSeq++ & 0xFFFF, Endian.little);
    header.setUint16(4, sampleRate ~/ 1000, Endian.little);
    final body = ByteData.sublistView(frame, _headerBytes);
    for (var i = 0; i < mono.length; i++) {
      body.setInt16(i * 2, mono[i], Endian.little);
    }
    for (final id in _rxClients) {
      _peers[id]?.sendBinary(frame);
    }
  }

  /// Unkeys and forgets every client (the server stopped).
  void reset() {
    forceUnkey('server stopped');
    _peers.clear();
    _rxClients.clear();
    _micClients.clear();
    _resamplers.clear();
  }

  void dispose() {
    if (_disposed) return;
    reset();
    _disposed = true;
  }
}
