/*
Licensed under the Apache License, Version 2.0 (the "License");
http://www.apache.org/licenses/LICENSE-2.0

Shared access to the station's radio for the remote-control protocols that
stand in for other ham software: the Hamlib rigctld server (POTACAT
click-to-tune, see rigctld_protocol.dart) and the wfweb-compatible voice
bridge (browser RX/TX audio, see wfweb_bridge.dart).

Both act on the same radio the web bridge shares: the host's selected radio
when it is connected, otherwise the first connected radio.

[RemoteRig] is abstract so the protocol code can be unit-tested against a fake;
[BrokerRemoteRig] is the real implementation over the DataBroker and the live
[Radio] instance.
*/

import 'dart:typed_data';

import '../radio/radio_models.dart';
import '../services/bluetooth_service.dart';
import '../services/data_broker.dart';

/// Device-1 event asking the wfweb voice bridge to unkey (store: false); the
/// data is a short reason string. Dispatched for rigctld `T 0`.
const String remoteVoiceReleaseEvent = 'RemoteVoiceRelease';

/// Device-0 setting (int 0/1, default 0) that allows wfweb-protocol web
/// clients to transmit voice.
const String webVoiceTxSetting = 'webVoiceTxEnabled';

/// The tuning state of VFO A, as the remote protocols see it.
class RigVfo {
  const RigVfo({required this.freqHz, required this.am, required this.wide});

  /// Receive frequency in Hz.
  final int freqHz;

  /// True for AM, false for FM.
  final bool am;

  /// True for a wide (25 kHz) channel, false for narrow (12.5 kHz).
  final bool wide;

  @override
  bool operator ==(Object other) =>
      other is RigVfo &&
      other.freqHz == freqHz &&
      other.am == am &&
      other.wide == wide;

  @override
  int get hashCode => Object.hash(freqHz, am, wide);

  @override
  String toString() =>
      'RigVfo($freqHz Hz, ${am ? 'AM' : 'FM'}, ${wide ? 'wide' : 'narrow'})';
}

/// Read/write access to the shared radio for remote-control protocols.
abstract class RemoteRig {
  /// The radio device the remote protocols act on, or -1 if none.
  int get deviceId;

  /// Whether the shared radio is connected and ready.
  bool get isConnected;

  /// VFO A's current tuning, or null if it is not known yet.
  RigVfo? get vfoA;

  /// Whether the radio reports it is transmitting.
  bool get isTransmitting;

  /// Received signal strength reported by the radio, 0 (none) to 15 (max).
  int get rssi;

  /// Squelch level 0-9, or null if unknown.
  int? get squelch;

  /// Whether another feature (BBS, Winlink, satellite, ...) holds the radio.
  bool get isLocked;

  /// Whether VFO A is on the APRS channel, where voice must not be sent.
  bool get isVfoAAprs;

  /// Whether the radio's audio channel is running (needed for voice).
  bool get isAudioRunning;

  /// Tunes VFO A (the keypad VFO slot) to [freqHz]. Returns false when the
  /// radio is not ready, is locked or the frequency is outside its bands.
  bool tune(int freqHz, {required bool am, required bool wide});

  /// Turns the radio's audio channel on or off (not persisted).
  void setAudio(bool on);

  /// Queues 32 kHz / 16-bit / mono PCM for transmission, holding the
  /// transmission open until [releaseVoiceHold].
  void sendVoicePcm(Uint8List pcm);

  /// Ends a held voice transmission once queued audio has been sent.
  void releaseVoiceHold();

  /// Sets the squelch level, 0-9.
  void setSquelch(int level);

  /// Sets the radio's speaker volume, 0-15.
  void setVolume(int level);
}

/// [RemoteRig] over the DataBroker and the live [Radio] instance.
class BrokerRemoteRig implements RemoteRig {
  BrokerRemoteRig();

  @override
  int get deviceId {
    final ids = <int>[];
    final radios = DataBroker.getValueDynamic(1, 'ConnectedRadios', null);
    if (radios is List) {
      for (final item in radios) {
        if (item is! Map) continue;
        final id = item['DeviceId'] ?? item['deviceId'];
        if (id is int && id > 0) ids.add(id);
      }
    }
    final selected =
        DataBroker.getValue<int>(1, 'SelectedRadioDeviceId', -1) ?? -1;
    if (selected > 0 && ids.contains(selected)) return selected;
    return ids.isNotEmpty ? ids.first : -1;
  }

  Map<Object?, Object?>? _map(int id, String name) {
    final v = DataBroker.getValueDynamic(id, name, null);
    return v is Map ? v : null;
  }

  @override
  bool get isConnected {
    final id = deviceId;
    if (id < 0) return false;
    return DataBroker.getValueDynamic(id, 'State', null) == 'Connected';
  }

  @override
  RigVfo? get vfoA {
    final id = deviceId;
    if (id < 0) return null;
    final radio = BluetoothService().radioInstance(id);
    final settings = radio?.settings;
    if (radio == null || settings == null) return null;
    final channel = radio.channelById(settings.channelA);
    if (channel == null || channel.rxFreq <= 0) return null;
    return RigVfo(
      freqHz: channel.rxFreq,
      am: channel.rxMod == RadioModulationType.am,
      wide: channel.bandwidth == RadioBandwidthType.wide,
    );
  }

  @override
  bool get isTransmitting {
    final id = deviceId;
    if (id < 0) return false;
    return _map(id, 'HtStatus')?['isInTx'] == true;
  }

  @override
  int get rssi {
    final id = deviceId;
    if (id < 0) return 0;
    final v = _map(id, 'HtStatus')?['rssi'];
    return v is int ? v.clamp(0, 15) : 0;
  }

  @override
  int? get squelch {
    final id = deviceId;
    if (id < 0) return null;
    final v = _map(id, 'Settings')?['squelchLevel'];
    return v is int ? v : null;
  }

  @override
  bool get isLocked {
    final id = deviceId;
    if (id < 0) return false;
    return _map(id, 'LockState')?['isLocked'] == true;
  }

  /// Mirrors the Comms tab's VFO A check (comms_tab.dart `_updateVfoAInfo`).
  @override
  bool get isVfoAAprs {
    final id = deviceId;
    if (id < 0) return false;
    final channelA = _map(id, 'Settings')?['channelA'];
    if (channelA is! int) return false;
    final channels = DataBroker.getValueDynamic(id, 'Channels', null);
    if (channels is! List) return false;
    for (final channel in channels) {
      if (channel is Map && channel['channelId'] == channelA) {
        return channel['name'] == 'APRS';
      }
    }
    return false;
  }

  @override
  bool get isAudioRunning {
    final id = deviceId;
    if (id < 0) return false;
    return DataBroker.getValue<bool>(id, 'AudioState', false) ?? false;
  }

  @override
  bool tune(int freqHz, {required bool am, required bool wide}) {
    final id = deviceId;
    if (id < 0) return false;
    final radio = BluetoothService().radioInstance(id);
    if (radio == null) return false;
    return radio.tuneKeypadVfo(
      freqHz: freqHz,
      mod: am ? RadioModulationType.am : RadioModulationType.fm,
      bandwidth: wide ? RadioBandwidthType.wide : RadioBandwidthType.narrow,
    );
  }

  void _dispatch(String name, Object? data) {
    final id = deviceId;
    if (id < 0) return;
    DataBroker.dispatch(deviceId: id, name: name, data: data, store: false);
  }

  @override
  void setAudio(bool on) => _dispatch('SetAudio', on);

  @override
  void sendVoicePcm(Uint8List pcm) => _dispatch('TransmitVoicePCM', {
    'data': pcm,
    'playLocally': false,
    'hold': true,
  });

  @override
  void releaseVoiceHold() =>
      _dispatch('TransmitVoicePCM', <String, Object?>{'hold': false});

  @override
  void setSquelch(int level) => _dispatch('SetSquelchLevel', level.clamp(0, 9));

  @override
  void setVolume(int level) => _dispatch('SetVolumeLevel', level.clamp(0, 15));
}
