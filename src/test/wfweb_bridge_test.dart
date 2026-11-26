import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:htcommander/handlers/wfweb_bridge.dart';

import 'support/fake_remote_rig.dart';

class FakePeer implements WfwebPeer {
  FakePeer(this.id);

  @override
  final int id;

  final List<Map<String, Object?>> json = <Map<String, Object?>>[];
  final List<Uint8List> binary = <Uint8List>[];

  @override
  void sendText(String message) =>
      json.add((jsonDecode(message) as Map).cast<String, Object?>());

  @override
  void sendBinary(List<int> data) => binary.add(Uint8List.fromList(data));

  Iterable<Map<String, Object?>> ofType(String type) =>
      json.where((m) => m['type'] == type);
}

/// A wfweb TX frame: [0x03][0x00][seq][reserved] + [samples] of PCM.
Uint8List txFrame(int samples, {int value = 1000, int seq = 0}) {
  final frame = Uint8List(6 + samples * 2);
  final view = ByteData.sublistView(frame);
  frame[0] = 0x03;
  view.setUint16(2, seq, Endian.little);
  for (var i = 0; i < samples; i++) {
    view.setInt16(6 + i * 2, value, Endian.little);
  }
  return frame;
}

String cmd(String name, bool value) =>
    jsonEncode(<String, Object?>{'cmd': name, 'value': value});

void main() {
  late FakeRemoteRig rig;
  late WfwebBridge bridge;
  late FakePeer peer;
  var allowed = true;

  setUp(() {
    rig = FakeRemoteRig();
    allowed = true;
    bridge = WfwebBridge(
      rig: rig,
      txAllowed: () => allowed,
      stallTimeout: const Duration(milliseconds: 150),
      maxKeyed: const Duration(milliseconds: 600),
    );
    peer = FakePeer(1);
    bridge.addClient(peer);
  });

  tearDown(() => bridge.dispose());

  test('sends rigInfo with the 32 kHz audio rate on connect', () {
    final info = peer.ofType('rigInfo').single;
    expect(info['audioSampleRate'], 32000);
    expect(info['audioAvailable'], isTrue);
    expect(info['txAudioAvailable'], isTrue);
  });

  test('rigInfo reflects the transmit setting', () {
    allowed = false;
    bridge.broadcastRigInfo();
    expect(peer.ofType('rigInfo').last['txAudioAvailable'], isFalse);
  });

  group('RX audio', () {
    test('mirrors host audio only after enableAudio', () {
      bridge.onHostPcm(Int16List.fromList([1, 2, 3]), 32000, 1);
      expect(peer.binary, isEmpty);

      bridge.handleText(1, cmd('enableAudio', true));
      expect(peer.ofType('audioStatus').single['enabled'], isTrue);
      bridge.onHostPcm(Int16List.fromList([1, -2, 300]), 32000, 1);

      final frame = peer.binary.single;
      final view = ByteData.sublistView(frame);
      expect(frame[0], 0x02);
      expect(frame[1], 0x00);
      expect(view.getUint16(2, Endian.little), 0); // seq
      expect(view.getUint16(4, Endian.little), 32); // rate / 1000
      expect(frame.length, 6 + 3 * 2);
      expect(view.getInt16(6, Endian.little), 1);
      expect(view.getInt16(8, Endian.little), -2);
      expect(view.getInt16(10, Endian.little), 300);

      bridge.onHostPcm(Int16List.fromList([5]), 32000, 1);
      expect(
        ByteData.sublistView(peer.binary.last).getUint16(2, Endian.little),
        1,
      );
    });

    test('down-mixes stereo and resamples other rates to 32 kHz', () {
      bridge.handleText(1, cmd('enableAudio', true));
      bridge.onHostPcm(Int16List.fromList([100, 300, -100, -300]), 32000, 2);
      final stereo = ByteData.sublistView(peer.binary.single);
      expect(stereo.getInt16(6, Endian.little), 200);
      expect(stereo.getInt16(8, Endian.little), -200);

      bridge.onHostPcm(Int16List(800), 8000, 1);
      // 800 samples at 8 kHz is ~3200 at 32 kHz.
      final samples = (peer.binary.last.length - 6) ~/ 2;
      expect(samples, closeTo(3200, 8));
    });

    test('enableAudio turns on the radio audio channel if it is off', () {
      rig.isAudioRunning = false;
      bridge.handleText(1, cmd('enableAudio', true));
      expect(rig.audioRequests, [true]);
    });

    test('enableAudio false stops the mirror', () {
      bridge.handleText(1, cmd('enableAudio', true));
      bridge.handleText(1, cmd('enableAudio', false));
      bridge.onHostPcm(Int16List.fromList([1]), 32000, 1);
      expect(peer.binary, isEmpty);
    });
  });

  group('TX audio', () {
    void keyUp() {
      bridge.handleText(1, cmd('enableMic', true));
      bridge.handleText(1, cmd('setPTT', true));
    }

    test('keys, prebuffers 100 ms, then streams 20 ms chunks', () {
      keyUp();
      expect(bridge.keyedBy, 1);
      expect(peer.ofType('pttStatus').last['ptt'], isTrue);

      // 128-sample frames, as an AudioWorklet sends them.
      for (var i = 0; i < 24; i++) {
        bridge.handleBinary(1, txFrame(128, seq: i));
      }
      // 24 * 128 = 3072 < 3200: still prebuffering.
      expect(rig.txChunks, isEmpty);
      bridge.handleBinary(1, txFrame(128));
      expect(rig.txChunks.single.length, 25 * 128 * 2);

      for (var i = 0; i < 5; i++) {
        bridge.handleBinary(1, txFrame(128));
      }
      // 5 * 128 = 640 samples: one 20 ms chunk.
      expect(rig.txChunks, hasLength(2));
      expect(rig.txChunks.last.length, 640 * 2);

      final pcm = ByteData.sublistView(rig.txChunks.first);
      expect(pcm.getInt16(0, Endian.little), 1000);
    });

    test('setPTT false flushes the remainder and releases the hold', () {
      keyUp();
      bridge.handleBinary(1, txFrame(100));
      bridge.handleText(1, cmd('setPTT', false));
      expect(rig.txChunks.single.length, 200);
      expect(rig.releases, 1);
      expect(bridge.keyedBy, isNull);
      expect(peer.ofType('pttStatus').last['ptt'], isFalse);
    });

    test('frames from a client that is not keyed are ignored', () {
      bridge.handleBinary(1, txFrame(4000));
      expect(rig.txChunks, isEmpty);
      expect(rig.releases, 0);
    });

    test('refused when web voice transmit is disabled', () {
      allowed = false;
      keyUp();
      expect(bridge.keyedBy, isNull);
      expect(peer.ofType('error').single['message'], contains('disabled'));
      bridge.handleBinary(1, txFrame(4000));
      expect(rig.txChunks, isEmpty);
    });

    test('refused when locked, on APRS, disconnected or already in TX', () {
      final cases = <String, void Function()>{
        'in use': () => rig.isLocked = true,
        'APRS': () => rig.isVfoAAprs = true,
        'No radio': () => rig.isConnected = false,
        'already transmitting': () => rig.isTransmitting = true,
      };
      for (final entry in cases.entries) {
        rig = FakeRemoteRig();
        final b = WfwebBridge(rig: rig, txAllowed: () => true);
        final p = FakePeer(7);
        b.addClient(p);
        entry.value();
        b.handleText(7, cmd('setPTT', true));
        expect(b.keyedBy, isNull, reason: entry.key);
        expect(
          p.ofType('error').single['message'],
          contains(entry.key),
          reason: entry.key,
        );
        b.dispose();
      }
    });

    test('refused, and audio started, when the audio channel is off', () {
      rig.isAudioRunning = false;
      bridge.handleText(1, cmd('setPTT', true));
      expect(bridge.keyedBy, isNull);
      expect(rig.audioRequests, contains(true));
    });

    test('only one client may transmit', () {
      final other = FakePeer(2);
      bridge.addClient(other);
      keyUp();
      bridge.handleText(2, cmd('setPTT', true));
      expect(bridge.keyedBy, 1);
      expect(other.ofType('error').single['message'], contains('Another'));
      bridge.handleBinary(2, txFrame(4000));
      expect(rig.txChunks, isEmpty);
    });

    test('a quick re-press right after our own unkey is allowed', () {
      keyUp();
      bridge.handleText(1, cmd('setPTT', false));
      rig.isTransmitting = true; // the radio is still finishing that run
      bridge.handleText(1, cmd('setPTT', true));
      expect(bridge.keyedBy, 1);
    });

    test('unkeys when the client disconnects', () {
      keyUp();
      bridge.removeClient(1);
      expect(bridge.keyedBy, isNull);
      expect(rig.releases, 1);
    });

    test('unkeys when the microphone is turned off', () {
      keyUp();
      bridge.handleText(1, cmd('enableMic', false));
      expect(bridge.keyedBy, isNull);
      expect(rig.releases, 1);
    });

    test('forceUnkey and radio disconnect release the hold', () {
      keyUp();
      bridge.forceUnkey('rigctld T 0');
      expect(rig.releases, 1);
      keyUp();
      bridge.onRadioState(false);
      expect(bridge.keyedBy, isNull);
      expect(rig.releases, 2);
    });

    test('unkeys when the audio stream stalls', () async {
      keyUp();
      bridge.handleBinary(1, txFrame(128));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // A frame inside the window keeps it alive.
      bridge.handleBinary(1, txFrame(128));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(bridge.keyedBy, 1);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(bridge.keyedBy, isNull);
      expect(rig.releases, 1);
      // What was buffered was still sent before the release.
      expect(rig.txBytes, 2 * 128 * 2);
    });

    test('unkeys after the maximum transmit time', () async {
      keyUp();
      final end = DateTime.now().add(const Duration(milliseconds: 800));
      while (DateTime.now().isBefore(end)) {
        bridge.handleBinary(1, txFrame(128));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(bridge.keyedBy, isNull);
      expect(rig.releases, 1);
    });
  });
}
