// End-to-end checks of the two remote-control endpoints over real sockets:
// the wfweb-compatible voice WebSocket (`/wfweb`) on the web server, and the
// rigctld TCP server. The radio is a [FakeRemoteRig].

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:htcommander/handlers/remote_rig.dart';
import 'package:htcommander/handlers/rigctld_handler.dart';
import 'package:htcommander/handlers/web_server_handler.dart';
import 'package:htcommander/services/data_broker.dart';
import 'package:htcommander/services/data_broker_client.dart';

import 'support/fake_remote_rig.dart';

Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<T> _retry<T>(Future<T> Function() connect) async {
  for (var i = 0; ; i++) {
    try {
      return await connect();
    } catch (_) {
      if (i > 50) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}

Future<void> _until(bool Function() done, {int tries = 100}) async {
  for (var i = 0; i < tries && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Uint8List _txFrame(int samples) {
  final frame = Uint8List(6 + samples * 2);
  frame[0] = 0x03;
  return frame;
}

void main() {
  group('/wfweb endpoint', () {
    late FakeRemoteRig rig;
    late WebServerHandler handler;
    late int port;
    late WebSocket wfweb;
    final texts = <String>[];
    final binaries = <Uint8List>[];

    setUp(() async {
      texts.clear();
      binaries.clear();
      rig = FakeRemoteRig();
      port = await _freePort();
      DataBroker.dispatch(deviceId: 0, name: 'webServerPort', data: port);
      DataBroker.dispatch(deviceId: 0, name: webVoiceTxSetting, data: 1);
      DataBroker.dispatch(deviceId: 0, name: 'webServerEnabled', data: 1);
      handler = WebServerHandler(rig: rig)..init();
      wfweb = await _retry(
        () => WebSocket.connect('ws://127.0.0.1:$port/wfweb'),
      );
      wfweb.listen((m) {
        if (m is String) texts.add(m);
        if (m is List<int>) binaries.add(Uint8List.fromList(m));
      });
      await _until(() => texts.isNotEmpty);
    });

    tearDown(() async {
      await wfweb.close();
      handler.dispose();
      DataBroker.dispatch(deviceId: 0, name: 'webServerEnabled', data: 0);
      DataBroker.dispatch(deviceId: 0, name: webVoiceTxSetting, data: 0);
    });

    test('greets with rigInfo only, not the web UI bridge snapshot', () async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(texts, hasLength(1));
      final info = jsonDecode(texts.single) as Map;
      expect(info['type'], 'rigInfo');
      expect(info['audioSampleRate'], 32000);
      expect(info['txAudioAvailable'], isTrue);
    });

    test('web UI broadcasts do not reach wfweb clients', () async {
      final native = await WebSocket.connect(
        'ws://127.0.0.1:$port/websocket.aspx',
      );
      final nativeTexts = <String>[];
      native.listen((m) {
        if (m is String) nativeTexts.add(m);
      });
      await _until(() => nativeTexts.isNotEmpty);
      final before = texts.length;
      // Triggers a `radiolist:` broadcast to web UI clients.
      DataBroker.dispatch(deviceId: 1, name: 'ConnectedRadios', data: []);
      await _until(() => nativeTexts.any((t) => t.startsWith('radiolist:')));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(texts.sublist(before).where((t) => !t.startsWith('{')), isEmpty);
      await native.close();
    });

    test('push-to-talk streams microphone audio to the radio', () async {
      wfweb.add(jsonEncode({'cmd': 'enableMic', 'value': true}));
      wfweb.add(jsonEncode({'cmd': 'setPTT', 'value': true}));
      for (var i = 0; i < 30; i++) {
        wfweb.add(_txFrame(128));
      }
      await _until(() => rig.txChunks.isNotEmpty);
      expect(rig.txChunks.first.length, 25 * 128 * 2);
      wfweb.add(jsonEncode({'cmd': 'setPTT', 'value': false}));
      await _until(() => rig.releases > 0);
      expect(rig.releases, 1);
      expect(rig.txBytes, 30 * 128 * 2);
    });

    test('turning the setting off unkeys and updates rigInfo', () async {
      wfweb.add(jsonEncode({'cmd': 'setPTT', 'value': true}));
      await _until(() => texts.any((t) => t.contains('"ptt":true')));
      DataBroker.dispatch(deviceId: 0, name: webVoiceTxSetting, data: 0);
      await _until(() => rig.releases > 0);
      expect(rig.releases, 1);
      await _until(
        () => texts.any((t) => t.contains('"txAudioAvailable":false')),
      );
      expect(texts.last, contains('"txAudioAvailable":false'));
    });

    test('a RemoteVoiceRelease event (rigctld T 0) unkeys', () async {
      wfweb.add(jsonEncode({'cmd': 'setPTT', 'value': true}));
      await _until(() => texts.any((t) => t.contains('"ptt":true')));
      DataBroker.dispatch(
        deviceId: 1,
        name: remoteVoiceReleaseEvent,
        data: 'test',
        store: false,
      );
      expect(rig.releases, 1);
    });

    test('closing the socket unkeys', () async {
      wfweb.add(jsonEncode({'cmd': 'setPTT', 'value': true}));
      await _until(() => texts.any((t) => t.contains('"ptt":true')));
      await wfweb.close();
      await _until(() => rig.releases > 0);
      expect(rig.releases, 1);
    });
  });

  group('rigctld server', () {
    late FakeRemoteRig rig;
    late RigctldHandler handler;
    late Socket socket;
    late StreamIterator<String> lines;

    setUp(() async {
      rig = FakeRemoteRig();
      final port = await _freePort();
      DataBroker.dispatch(deviceId: 0, name: 'rigctldPort', data: port);
      DataBroker.dispatch(deviceId: 0, name: 'rigctldEnabled', data: 1);
      handler = RigctldHandler(rig: rig)..init();
      socket = await _retry(
        () => Socket.connect(InternetAddress.loopbackIPv4, port),
      );
      lines = StreamIterator(
        socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );
    });

    tearDown(() async {
      socket.destroy();
      handler.dispose();
      DataBroker.dispatch(deviceId: 0, name: 'rigctldEnabled', data: 0);
    });

    Future<String> next() async {
      expect(
        await lines.moveNext().timeout(const Duration(seconds: 2)),
        isTrue,
      );
      return lines.current;
    }

    test('answers POTACAT-style commands over TCP', () async {
      socket.write('f\nF 145500000\nm\nT 1\n');
      expect(await next(), '146520000');
      expect(await next(), 'RPRT 0');
      expect(await next(), 'FM');
      expect(await next(), '15000');
      expect(await next(), 'RPRT -11');
      expect(rig.tunes.single.freqHz, 145500000);
    });

    test('T 0 dispatches a RemoteVoiceRelease event', () async {
      final listener = DataBrokerClient();
      final events = <Object?>[];
      listener.subscribe(
        deviceId: 1,
        name: remoteVoiceReleaseEvent,
        callback: (_, _, data) => events.add(data),
      );
      socket.write('T 0\n');
      expect(await next(), 'RPRT 0');
      expect(events, ['rigctld T 0']);
      listener.dispose();
    });

    test('binds to loopback by default', () {
      expect(handler.server?.bindAll, isFalse);
    });

    test('q closes the connection', () async {
      socket.write('q\n');
      expect(
        await lines.moveNext().timeout(const Duration(seconds: 2)),
        isFalse,
      );
    });
  });
}
