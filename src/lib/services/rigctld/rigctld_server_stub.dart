/*
Licensed under the Apache License, Version 2.0 (the "License");
http://www.apache.org/licenses/LICENSE-2.0

Inert stub of [RigctldServer] for platforms without `dart:io` (the web build).
*/

import '../../handlers/rigctld_protocol.dart';

class RigctldServer {
  RigctldServer({
    required this.port,
    required this.bindAll,
    required this.createSession,
  });

  final int port;
  final bool bindAll;
  final RigctldSession Function() createSession;

  bool get isRunning => false;

  int? get boundPort => null;

  int get clientCount => 0;

  Future<bool> start() async => false;

  Future<void> stop() async {}
}
