import 'dart:typed_data';

import 'package:htcommander/handlers/remote_rig.dart';

/// A scriptable [RemoteRig] that records what the protocols asked of it.
class FakeRemoteRig implements RemoteRig {
  @override
  int deviceId = 100;

  @override
  bool isConnected = true;

  @override
  RigVfo? vfoA = const RigVfo(freqHz: 146520000, am: false, wide: true);

  @override
  bool isTransmitting = false;

  @override
  int rssi = 0;

  @override
  int? squelch = 3;

  @override
  bool isLocked = false;

  @override
  bool isVfoAAprs = false;

  @override
  bool isAudioRunning = true;

  /// Frequencies [tune] accepts (inclusive range).
  int minHz = 136000000;
  int maxHz = 520000000;

  /// When true, a successful [tune] updates [vfoA] immediately.
  bool applyTunes = false;

  final List<RigVfo> tunes = <RigVfo>[];
  final List<bool> audioRequests = <bool>[];
  final List<Uint8List> txChunks = <Uint8List>[];
  int releases = 0;
  final List<int> squelchSets = <int>[];
  final List<int> volumeSets = <int>[];

  /// Total transmitted PCM bytes.
  int get txBytes => txChunks.fold(0, (sum, c) => sum + c.length);

  @override
  bool tune(int freqHz, {required bool am, required bool wide}) {
    if (!isConnected || isLocked || freqHz < minHz || freqHz > maxHz) {
      return false;
    }
    final v = RigVfo(freqHz: freqHz, am: am, wide: wide);
    tunes.add(v);
    if (applyTunes) vfoA = v;
    return true;
  }

  @override
  void setAudio(bool on) {
    audioRequests.add(on);
  }

  @override
  void sendVoicePcm(Uint8List pcm) {
    txChunks.add(pcm);
  }

  @override
  void releaseVoiceHold() {
    releases++;
  }

  @override
  void setSquelch(int level) => squelchSets.add(level);

  @override
  void setVolume(int level) => volumeSets.add(level);
}
