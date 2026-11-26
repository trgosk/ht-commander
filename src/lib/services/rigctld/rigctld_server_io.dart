/*
Licensed under the Apache License, Version 2.0 (the "License");
http://www.apache.org/licenses/LICENSE-2.0

TCP transport for the Hamlib rigctld protocol: accepts connections, splits the
byte stream into lines and hands each one to that connection's
[RigctldSession] (handlers/rigctld_protocol.dart), writing back its reply.

Bound to the loopback interface unless [bindAll] is set. The Hamlib protocol
has no authentication, so listening on every interface lets anyone on the
network retune the radio.
*/

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../handlers/rigctld_protocol.dart';
import '../data_broker_client.dart';

/// A rigctld-compatible TCP server.
class RigctldServer {
  RigctldServer({
    required this.port,
    required this.bindAll,
    required this.createSession,
  }) : _broker = DataBrokerClient();

  final int port;
  final bool bindAll;

  /// Creates the protocol state for a new connection.
  final RigctldSession Function() createSession;

  final DataBrokerClient _broker;
  ServerSocket? _listener;
  final Set<Socket> _sockets = <Socket>{};

  bool get isRunning => _listener != null;

  /// The bound port (differs from [port] only when [port] is 0).
  int? get boundPort => _listener?.port;

  int get clientCount => _sockets.length;

  /// Starts listening. Returns true on success.
  Future<bool> start() async {
    if (_listener != null) return true;
    final address = bindAll
        ? InternetAddress.anyIPv4
        : InternetAddress.loopbackIPv4;
    try {
      final listener = await ServerSocket.bind(address, port);
      _listener = listener;
      listener.listen(
        _onConnection,
        onError: (Object _) {
          // Ignore accept errors while running.
        },
      );
      _broker.logInfo(
        '[Rigctld] Listening on ${address.address}:${listener.port}',
      );
      return true;
    } catch (ex) {
      _broker.logError('[Rigctld] Failed to start on port $port: $ex');
      _listener = null;
      return false;
    }
  }

  void _onConnection(Socket socket) {
    if (_listener == null) {
      socket.destroy();
      return;
    }
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {
      // Not fatal.
    }
    final peer = '${socket.remoteAddress.address}:${socket.remotePort}';
    _sockets.add(socket);
    _broker.logInfo('[Rigctld] Client $peer connected');
    final session = createSession();

    void close() {
      if (!_sockets.remove(socket)) return;
      _broker.logInfo('[Rigctld] Client $peer disconnected');
      try {
        socket.destroy();
      } catch (_) {
        // Already closed.
      }
    }

    socket
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          (String line) {
            if (!_sockets.contains(socket)) return;
            final String reply;
            try {
              reply = session.handleLine(line);
            } catch (ex) {
              _broker.logError('[Rigctld] Error handling "$line": $ex');
              socket.write('RPRT ${RigError.unavailable}\n');
              return;
            }
            if (reply.isNotEmpty) socket.write(reply);
            if (session.closed) unawaited(socket.flush().whenComplete(close));
          },
          onError: (Object _) => close(),
          onDone: close,
          cancelOnError: true,
        );
  }

  /// Stops listening and closes every connection.
  Future<void> stop() async {
    final listener = _listener;
    _listener = null;
    for (final socket in List<Socket>.from(_sockets)) {
      try {
        socket.destroy();
      } catch (_) {
        // Already closed.
      }
    }
    _sockets.clear();
    if (listener != null) {
      await listener.close();
      _broker.logInfo('[Rigctld] Stopped');
    }
  }
}
