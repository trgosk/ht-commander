/*
Licensed under the Apache License, Version 2.0 (the "License");
http://www.apache.org/licenses/LICENSE-2.0

Owns the [RigctldServer] and starts / stops it from the `rigctldEnabled`,
`rigctldPort` and `rigctldBindAll` settings (DataBroker device 0), so that
Hamlib clients such as POTACAT ("rigctld Network") can tune the shared radio.
The protocol itself is in rigctld_protocol.dart.

`T 0` from a client releases any wfweb voice transmission by dispatching
[remoteVoiceReleaseEvent], which the web server's wfweb bridge acts on.
*/

import 'dart:async';

import '../services/data_broker_client.dart';
import '../services/rigctld/rigctld_server.dart';
import 'remote_rig.dart';
import 'rigctld_protocol.dart';

class RigctldHandler {
  RigctldHandler({RemoteRig? rig})
    : _broker = DataBrokerClient(),
      _rig = rig ?? BrokerRemoteRig();

  final DataBrokerClient _broker;
  final RemoteRig _rig;

  RigctldServer? _server;
  bool _enabled = false;
  int _port = 4532;
  bool _bindAll = false;
  bool _disposed = false;

  /// The running server, for tests.
  RigctldServer? get server => _server;

  void init() {
    _enabled = (_broker.getValue<int>(0, 'rigctldEnabled', 0) ?? 0) == 1;
    _port = _broker.getValue<int>(0, 'rigctldPort', 4532) ?? 4532;
    _bindAll = (_broker.getValue<int>(0, 'rigctldBindAll', 0) ?? 0) == 1;
    _broker.subscribeMultiple(
      deviceId: 0,
      names: <String>['rigctldEnabled', 'rigctldPort', 'rigctldBindAll'],
      callback: _onSettingChanged,
    );
    if (_enabled) unawaited(_start());
  }

  void _onSettingChanged(int deviceId, String name, Object? data) {
    if (_disposed) return;
    final enabled = name == 'rigctldEnabled'
        ? (data is int ? data : 0) == 1
        : _enabled;
    final port = name == 'rigctldPort' && data is int ? data : _port;
    final bindAll = name == 'rigctldBindAll'
        ? (data is int ? data : 0) == 1
        : _bindAll;
    if (enabled == _enabled && port == _port && bindAll == _bindAll) return;
    _enabled = enabled;
    _port = port;
    _bindAll = bindAll;
    unawaited(_restart());
  }

  Future<void> _restart() async {
    await _stop();
    if (_enabled && !_disposed) await _start();
  }

  Future<void> _start() async {
    if (_server != null) return;
    final server = RigctldServer(
      port: _port,
      bindAll: _bindAll,
      createSession: () => RigctldSession(_rig, onPttOff: _onPttOff),
    );
    _server = server;
    final ok = await server.start();
    if (!identical(_server, server)) {
      // Stopped or restarted while binding: release this listener.
      await server.stop();
      return;
    }
    if (!ok) _server = null;
  }

  Future<void> _stop() async {
    final server = _server;
    _server = null;
    await server?.stop();
  }

  void _onPttOff() {
    _broker.dispatch(
      deviceId: 1,
      name: remoteVoiceReleaseEvent,
      data: 'rigctld T 0',
      store: false,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_stop());
    _broker.dispose();
  }
}
