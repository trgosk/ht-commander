/*
Licensed under the Apache License, Version 2.0 (the "License");
http://www.apache.org/licenses/LICENSE-2.0

Hamlib rigctld text protocol for one client connection, mapped onto a handheld
radio's VFO. Transport-free (rigctld_server_io.dart owns the socket) so it can
be unit-tested line by line.

The subset implemented is what POTACAT's "rigctld Network" connection sends
(lib/codecs/rigctld-codec.js) plus what Hamlib's own NET rigctl backend
(`rigctl -m 2`) needs to open: `\chk_vfo` and `\dump_state`.

An HT is a VHF/UHF FM radio, so:
  * `F` tunes the keypad VFO slot (Radio.tuneKeypadVfo). A frequency outside
    the radio's bands is refused with RPRT -1; nothing is sent to the radio.
  * `M` accepts FM, FMN, WFM, PKTFM and AM. Other modes (USB, CW, PKTUSB, ...)
    are refused with RPRT -1. POTACAT sends the frequency regardless.
  * Narrow vs wide FM is carried in the passband: `m` always reports `FM`, with
    15000 for a wide channel and 7500 for a narrow one. `M FM 0` or `-1` keeps
    the current width, so a POTACAT spot click never flips the bandwidth.
  * `T 1` is refused (RPRT -11). The radio keys only on an audio stream, which
    the wfweb voice bridge provides; `T 0` releases that stream.

Replies follow rigctld's default (non-extended) protocol: a get prints its
value lines, a set prints `RPRT 0`, and any failure prints `RPRT <negative
hamlib error>`. A leading `+` selects the extended format (`name:` header,
labelled values, `RPRT` always).
*/

import 'remote_rig.dart';

/// Hamlib error codes (negated on the wire).
class RigError {
  RigError._();

  /// RIG_EINVAL: invalid parameter (e.g. out-of-band frequency).
  static const int invalid = -1;

  /// RIG_ERJCTED: command rejected by the rig (it is locked by a feature).
  static const int rejected = -9;

  /// RIG_ENAVAIL: function not available (or no radio connected).
  static const int unavailable = -11;
}

/// The result of one command, before formatting.
class _Reply {
  const _Reply.values(this.values, [this.labels = const <String>[]])
    : code = 0,
      alwaysStatus = false;

  const _Reply.lines(this.values, {this.alwaysStatus = false})
    : labels = const <String>[],
      code = 0;

  const _Reply.ok()
    : values = const <String>[],
      labels = const <String>[],
      code = 0,
      alwaysStatus = true;

  const _Reply.error(this.code)
    : values = const <String>[],
      labels = const <String>[],
      alwaysStatus = true;

  final List<String> values;
  final List<String> labels;
  final int code;

  /// Whether the default protocol prints `RPRT` even on success (sets).
  final bool alwaysStatus;
}

/// One rigctld client connection's protocol state.
class RigctldSession {
  RigctldSession(
    this._rig, {
    this.onPttOff,
    DateTime Function()? clock,
    this.pendingTuneHold = const Duration(seconds: 3),
  }) : _clock = clock ?? DateTime.now;

  final RemoteRig _rig;

  /// Called for `T 0`: release any remote voice transmission.
  final void Function()? onPttOff;

  /// How long a just-requested tuning is reported by `f` / `m` while the radio
  /// has not yet confirmed it (its channel update arrives asynchronously).
  final Duration pendingTuneHold;

  final DateTime Function() _clock;

  RigVfo? _pending;
  DateTime? _pendingUntil;

  /// Set once the client sent `q`; the transport should close the connection.
  bool closed = false;

  /// Hamlib mode bits: AM | FM | FMN.
  static const int _modeMask = 0x200021;

  static const Map<String, String> _shortCommands = <String, String>{
    'f': 'get_freq',
    'F': 'set_freq',
    'm': 'get_mode',
    'M': 'set_mode',
    't': 'get_ptt',
    'T': 'set_ptt',
    'v': 'get_vfo',
    'V': 'set_vfo',
    's': 'get_split_vfo',
    'S': 'set_split_vfo',
    'l': 'get_level',
    'L': 'set_level',
    'u': 'get_func',
    'U': 'set_func',
    'w': 'send_cmd',
    '_': 'get_info',
    '1': 'dump_caps',
    'q': 'quit',
    'Q': 'quit',
  };

  /// Processes one command line and returns the text to send back (empty for
  /// a blank line or `q`).
  String handleLine(String rawLine) {
    var line = rawLine.trim();
    if (line.isEmpty) return '';
    var extended = false;
    if ('+;|,'.contains(line[0])) {
      extended = true;
      line = line.substring(1).trimLeft();
      if (line.isEmpty) return '';
    }
    final tokens = line.split(RegExp(r'\s+'));
    final word = tokens.first;
    final String name;
    if (word.startsWith('\\')) {
      name = word.substring(1);
    } else if (_shortCommands.containsKey(word)) {
      name = _shortCommands[word]!;
    } else {
      return _format('?', const <String>[], const _Reply.error(-11), extended);
    }
    final args = _stripVfo(tokens.sublist(1));
    if (name == 'quit') {
      closed = true;
      return '';
    }
    return _format(name, args, _dispatch(name, args), extended);
  }

  /// Drops a leading VFO argument, sent by clients that use VFO mode.
  static List<String> _stripVfo(List<String> args) {
    if (args.isEmpty) return args;
    final a = args.first;
    if (a.startsWith('VFO') ||
        a == 'currVFO' ||
        a == 'Main' ||
        a == 'Sub' ||
        a == 'TX' ||
        a == 'RX') {
      // `V VFOA` is the command's real argument, not a VFO prefix.
      if (args.length == 1) return args;
      return args.sublist(1);
    }
    return args;
  }

  String _format(String name, List<String> args, _Reply r, bool extended) {
    final out = StringBuffer();
    if (extended) {
      out.writeln(args.isEmpty ? '$name:' : '$name: ${args.join(' ')}');
      for (var i = 0; i < r.values.length; i++) {
        final label = i < r.labels.length ? '${r.labels[i]}: ' : '';
        out.writeln('$label${r.values[i]}');
      }
      out.writeln('RPRT ${r.code}');
      return out.toString();
    }
    for (final v in r.values) {
      out.writeln(v);
    }
    if (r.code != 0 || r.alwaysStatus) out.writeln('RPRT ${r.code}');
    return out.toString();
  }

  _Reply _dispatch(String name, List<String> args) {
    switch (name) {
      case 'get_freq':
        final vfo = _currentVfo();
        if (vfo == null) return const _Reply.error(RigError.unavailable);
        return _Reply.values(<String>['${vfo.freqHz}'], const ['Frequency']);
      case 'set_freq':
        return _setFreq(args);
      case 'get_mode':
        final vfo = _currentVfo();
        if (vfo == null) return const _Reply.error(RigError.unavailable);
        return _Reply.values(
          <String>[vfo.am ? 'AM' : 'FM', '${_passband(vfo)}'],
          const ['Mode', 'Passband'],
        );
      case 'set_mode':
        return _setMode(args);
      case 'get_ptt':
        return _Reply.values(
          <String>[_rig.isConnected && _rig.isTransmitting ? '1' : '0'],
          const ['PTT'],
        );
      case 'set_ptt':
        if (args.isEmpty) return const _Reply.error(RigError.invalid);
        if (args.first == '0') {
          onPttOff?.call();
          return const _Reply.ok();
        }
        return const _Reply.error(RigError.unavailable);
      case 'get_vfo':
        return const _Reply.values(<String>['VFOA'], ['VFO']);
      case 'set_vfo':
        if (args.isEmpty) return const _Reply.error(RigError.invalid);
        final v = args.first;
        if (v == 'VFOA' || v == 'currVFO' || v == 'Main' || v == 'VFO') {
          return const _Reply.ok();
        }
        return const _Reply.error(RigError.unavailable);
      case 'get_split_vfo':
        return const _Reply.values(<String>['0', 'VFOA'], ['Split', 'TX VFO']);
      case 'set_split_vfo':
        if (args.isEmpty) return const _Reply.error(RigError.invalid);
        return args.first == '0'
            ? const _Reply.ok()
            : const _Reply.error(RigError.unavailable);
      case 'get_level':
        return _getLevel(args);
      case 'set_level':
        return _setLevel(args);
      case 'get_powerstat':
        return _Reply.values(
          <String>[_rig.isConnected ? '1' : '0'],
          const ['Power Status'],
        );
      case 'chk_vfo':
        return const _Reply.values(<String>['0'], ['ChkVFO']);
      case 'get_info':
        return const _Reply.values(<String>['HTCommander'], ['Info']);
      case 'dump_caps':
        return _Reply.lines(_dumpCaps(), alwaysStatus: true);
      case 'dump_state':
        return _Reply.lines(_dumpState());
      default:
        // get_func / set_func / send_cmd / set_powerstat and anything else.
        return const _Reply.error(RigError.unavailable);
    }
  }

  /// The tuning to report: a just-requested tune until the radio confirms it
  /// (or [pendingTuneHold] passes), otherwise the radio's VFO A.
  RigVfo? _currentVfo() {
    final actual = _rig.isConnected ? _rig.vfoA : null;
    final pending = _pending;
    final until = _pendingUntil;
    if (pending != null && until != null) {
      if (actual == pending || !_clock().isBefore(until)) {
        _pending = null;
        _pendingUntil = null;
      } else {
        return pending;
      }
    }
    return actual;
  }

  void _setPending(RigVfo vfo) {
    _pending = vfo;
    _pendingUntil = _clock().add(pendingTuneHold);
  }

  static int _passband(RigVfo vfo) {
    if (vfo.am) return 10000;
    return vfo.wide ? 15000 : 7500;
  }

  /// Checks the radio can be tuned; returns an error reply or null.
  _Reply? _tuneBlocked() {
    if (!_rig.isConnected) return const _Reply.error(RigError.unavailable);
    if (_rig.isLocked) return const _Reply.error(RigError.rejected);
    return null;
  }

  _Reply _setFreq(List<String> args) {
    if (args.isEmpty) return const _Reply.error(RigError.invalid);
    final hz = double.tryParse(args.first);
    if (hz == null || hz <= 0 || !hz.isFinite) {
      return const _Reply.error(RigError.invalid);
    }
    final blocked = _tuneBlocked();
    if (blocked != null) return blocked;
    final cur = _currentVfo() ?? const RigVfo(freqHz: 0, am: false, wide: true);
    final freq = hz.round();
    if (!_rig.tune(freq, am: cur.am, wide: cur.wide)) {
      return const _Reply.error(RigError.invalid);
    }
    _setPending(RigVfo(freqHz: freq, am: cur.am, wide: cur.wide));
    return const _Reply.ok();
  }

  _Reply _setMode(List<String> args) {
    if (args.isEmpty) return const _Reply.error(RigError.invalid);
    final mode = args.first.toUpperCase();
    final pb = args.length > 1 ? int.tryParse(args[1]) ?? 0 : 0;
    final blocked = _tuneBlocked();
    if (blocked != null) return blocked;
    final cur = _currentVfo();
    if (cur == null) return const _Reply.error(RigError.unavailable);

    bool am;
    bool wide = cur.wide;
    switch (mode) {
      case 'FM':
      case 'PKTFM':
        am = false;
        // 0 = backend default and -1 = no change both keep the current width,
        // so a spot click never flips the channel bandwidth.
        if (pb > 0) wide = pb > 10000;
        break;
      case 'FMN':
      case 'PKTFMN':
        am = false;
        wide = false;
        break;
      case 'WFM':
        am = false;
        wide = true;
        break;
      case 'AM':
      case 'AMN':
      case 'PKTAM':
        am = true;
        break;
      default:
        return const _Reply.error(RigError.invalid);
    }
    if (am == cur.am && wide == cur.wide) return const _Reply.ok();
    if (!_rig.tune(cur.freqHz, am: am, wide: wide)) {
      return const _Reply.error(RigError.invalid);
    }
    _setPending(RigVfo(freqHz: cur.freqHz, am: am, wide: wide));
    return const _Reply.ok();
  }

  _Reply _getLevel(List<String> args) {
    if (args.isEmpty) return const _Reply.error(RigError.invalid);
    if (!_rig.isConnected) return const _Reply.error(RigError.unavailable);
    switch (args.first.toUpperCase()) {
      case 'STRENGTH':
        // dB relative to S9: rssi 0 is S0 (-54 dB), 15 is S9.
        final db = (_rig.rssi * 54 / 15).round() - 54;
        return _Reply.values(<String>['$db']);
      case 'RAWSTR':
        return _Reply.values(<String>['${_rig.rssi}']);
      case 'SQL':
        final sq = _rig.squelch;
        if (sq == null) return const _Reply.error(RigError.unavailable);
        return _Reply.values(<String>[(sq / 9).toStringAsFixed(6)]);
      default:
        return const _Reply.error(RigError.unavailable);
    }
  }

  _Reply _setLevel(List<String> args) {
    if (args.length < 2) return const _Reply.error(RigError.invalid);
    final value = double.tryParse(args[1]);
    if (value == null || value < 0 || value > 1) {
      return const _Reply.error(RigError.invalid);
    }
    if (!_rig.isConnected) return const _Reply.error(RigError.unavailable);
    switch (args.first.toUpperCase()) {
      case 'SQL':
        _rig.setSquelch((value * 9).round());
        return const _Reply.ok();
      case 'AF':
        _rig.setVolume((value * 15).round());
        return const _Reply.ok();
      default:
        return const _Reply.error(RigError.unavailable);
    }
  }

  /// Short capability summary, matching wfweb's (POTACAT probes it).
  static List<String> _dumpCaps() => const <String>[
    'Caps dump for model: 2',
    'Model Name:\tHTCommander HT',
    'Mfg Name:\tHTCommander',
    'Backend version:\t0.1',
    'Backend copyright:\t2026',
    'Rig type:\tHandheld',
    'PTT type:\tNone',
    'DCD type:\tRig capable',
    'Port type:\tNetwork link',
    'Can set Frequency:\tY',
    'Can get Frequency:\tY',
    'Can set Mode:\tY',
    'Can get Mode:\tY',
    'Can set PTT:\tN',
    'Can get PTT:\tY',
    'Get level:\tSQL(0..1/0) RAWSTR(0..15/0) STRENGTH(-54..0/0)',
    'Set level:\tAF(0..1/0) SQL(0..1/0)',
  ];

  /// `\dump_state` in the layout Hamlib's NET rigctl backend parses
  /// (rigctl -m 2): protocol version, model, ITU, RX and TX ranges, tuning
  /// steps, filters, RIT/XIT/IF-shift, announces, preamps, attenuators,
  /// function/level/parm masks, then `key=value` lines up to `done`.
  static List<String> _dumpState() {
    String mask(int v) => '0x${v.toRadixString(16)}';
    final modes = mask(_modeMask);
    // Hamlib level bits: AF(3), SQL(5), RAWSTR(26), STRENGTH(30).
    const getLevels = (1 << 5) | (1 << 26) | (1 << 30);
    const setLevels = (1 << 3) | (1 << 5);
    String hex16(int v) => '0x${v.toRadixString(16).padLeft(16, '0')}';
    return <String>[
      '1',
      '2',
      '0',
      // RX: airband AM through UHF.
      '108000000.000000 520000000.000000 $modes -1 -1 0x1 0x1',
      '0 0 0 0 0 0 0',
      // TX: 2 m and 70 cm (the radio enforces its real limits).
      '136000000.000000 174000000.000000 $modes 1000 5000 0x1 0x1',
      '400000000.000000 520000000.000000 $modes 1000 5000 0x1 0x1',
      '0 0 0 0 0 0 0',
      '$modes 5000',
      '$modes 6250',
      '$modes 12500',
      '$modes 25000',
      '0 0',
      '${mask(0x200020)} 15000',
      '${mask(0x200020)} 7500',
      '${mask(0x1)} 10000',
      '0 0',
      '0',
      '0',
      '0',
      '0',
      '0',
      '0',
      hex16(0),
      hex16(0),
      hex16(getLevels),
      hex16(setLevels),
      hex16(0),
      hex16(0),
      'vfo_ops=0x0',
      'ptt_type=0x0',
      'has_set_vfo=0x1',
      'has_get_vfo=0x1',
      'has_set_freq=0x1',
      'has_get_freq=0x1',
      'has_set_conf=0x0',
      'has_get_conf=0x0',
      'has_power2mW=0x0',
      'has_mW2power=0x0',
      'timeout=0x3e8',
      'done',
    ];
  }
}
