import 'package:flutter_test/flutter_test.dart';
import 'package:htcommander/handlers/remote_rig.dart';
import 'package:htcommander/handlers/rigctld_protocol.dart';

import 'support/fake_remote_rig.dart';

void main() {
  late FakeRemoteRig rig;
  late RigctldSession session;
  late DateTime now;
  var pttOffs = 0;

  setUp(() {
    rig = FakeRemoteRig();
    now = DateTime(2026, 11, 25, 12);
    pttOffs = 0;
    session = RigctldSession(rig, onPttOff: () => pttOffs++, clock: () => now);
  });

  String send(String line) => session.handleLine(line);

  group('frequency', () {
    test('f reports VFO A', () {
      expect(send('f'), '146520000\n');
      expect(send(r'\get_freq'), '146520000\n');
    });

    test('F tunes the VFO keeping mode and width', () {
      rig.vfoA = const RigVfo(freqHz: 146520000, am: false, wide: false);
      expect(send('F 145500000'), 'RPRT 0\n');
      expect(
        rig.tunes.single,
        const RigVfo(freqHz: 145500000, am: false, wide: false),
      );
    });

    test('F accepts Hamlib float frequencies and the long form', () {
      expect(send(r'\set_freq 145500000.000000'), 'RPRT 0\n');
      expect(rig.tunes.single.freqHz, 145500000);
    });

    test('F drops a leading VFO argument', () {
      expect(send('F VFOA 145500000'), 'RPRT 0\n');
      expect(rig.tunes.single.freqHz, 145500000);
    });

    test('f reports a pending tune until the radio confirms it', () {
      send('F 145500000');
      // The radio has not reported the new channel yet.
      expect(send('f'), '145500000\n');
      now = now.add(const Duration(seconds: 4));
      // Hold expired: back to what the radio reports.
      expect(send('f'), '146520000\n');
    });

    test('pending tune clears as soon as the radio matches it', () {
      rig.applyTunes = true;
      send('F 145500000');
      expect(send('f'), '145500000\n');
      rig.vfoA = const RigVfo(freqHz: 146000000, am: false, wide: true);
      expect(send('f'), '146000000\n');
    });

    test('out-of-band frequency is refused with RIG_EINVAL', () {
      expect(send('F 14074000'), 'RPRT -1\n');
      expect(rig.tunes, isEmpty);
    });

    test('bad argument is refused', () {
      expect(send('F'), 'RPRT -1\n');
      expect(send('F abc'), 'RPRT -1\n');
    });

    test('no radio: RIG_ENAVAIL', () {
      rig.isConnected = false;
      expect(send('f'), 'RPRT -11\n');
      expect(send('F 145500000'), 'RPRT -11\n');
    });

    test('locked radio: RIG_ERJCTED', () {
      rig.isLocked = true;
      expect(send('F 145500000'), 'RPRT -9\n');
    });
  });

  group('mode', () {
    test('m reports FM with the width in the passband', () {
      expect(send('m'), 'FM\n15000\n');
      rig.vfoA = const RigVfo(freqHz: 146520000, am: false, wide: false);
      expect(send('m'), 'FM\n7500\n');
      rig.vfoA = const RigVfo(freqHz: 120500000, am: true, wide: true);
      expect(send('m'), 'AM\n10000\n');
    });

    test('M FM 0 keeps the width and does not retune', () {
      rig.vfoA = const RigVfo(freqHz: 146520000, am: false, wide: false);
      expect(send('M FM 0'), 'RPRT 0\n');
      expect(send('M FM -1'), 'RPRT 0\n');
      expect(rig.tunes, isEmpty);
    });

    test('M FM passband round-trips the width reported by m', () {
      expect(send('M FM 7500'), 'RPRT 0\n');
      expect(rig.tunes.single.wide, isFalse);
      rig.vfoA = rig.tunes.single;
      expect(send('M FM 15000'), 'RPRT 0\n');
      expect(rig.tunes.last.wide, isTrue);
    });

    test('M FMN and M WFM force the width', () {
      expect(send('M FMN 0'), 'RPRT 0\n');
      expect(rig.tunes.single.wide, isFalse);
      rig.vfoA = rig.tunes.single;
      expect(send('M WFM 0'), 'RPRT 0\n');
      expect(rig.tunes.last.wide, isTrue);
    });

    test('M AM switches modulation at the current frequency', () {
      expect(send('M AM 0'), 'RPRT 0\n');
      expect(
        rig.tunes.single,
        const RigVfo(freqHz: 146520000, am: true, wide: true),
      );
    });

    test('SSB, CW and data modes are refused', () {
      for (final mode in ['USB', 'LSB', 'CW', 'PKTUSB', 'RTTY']) {
        expect(send('M $mode 2400'), 'RPRT -1\n', reason: mode);
      }
      expect(rig.tunes, isEmpty);
    });
  });

  group('ptt', () {
    test('t reports the radio TX state', () {
      expect(send('t'), '0\n');
      rig.isTransmitting = true;
      expect(send('t'), '1\n');
    });

    test('T 0 releases remote voice', () {
      expect(send('T 0'), 'RPRT 0\n');
      expect(pttOffs, 1);
    });

    test('T 1 is not available on an HT', () {
      expect(send('T 1'), 'RPRT -11\n');
      expect(pttOffs, 0);
    });
  });

  group('levels', () {
    test('STRENGTH maps rssi to dB relative to S9', () {
      rig.rssi = 0;
      expect(send('l STRENGTH'), '-54\n');
      rig.rssi = 15;
      expect(send('l STRENGTH'), '0\n');
      expect(send('l RAWSTR'), '15\n');
    });

    test('SQL reads and writes the 0-9 squelch as 0..1', () {
      expect(send('l SQL'), '0.333333\n');
      expect(send('L SQL 1.0'), 'RPRT 0\n');
      expect(rig.squelchSets.single, 9);
    });

    test('AF sets the 0-15 volume', () {
      expect(send('L AF 0.5'), 'RPRT 0\n');
      expect(rig.volumeSets.single, 8);
    });

    test('unsupported levels are RIG_ENAVAIL so clients stop polling', () {
      for (final level in ['RFPOWER', 'SWR', 'ALC', 'AGC', 'NR']) {
        expect(send('l $level'), 'RPRT -11\n', reason: level);
      }
      expect(send('L RFPOWER 0.5'), 'RPRT -11\n');
      expect(send('L SQL 2'), 'RPRT -1\n');
    });
  });

  group('misc', () {
    test('vfo and split', () {
      expect(send('v'), 'VFOA\n');
      expect(send('V VFOA'), 'RPRT 0\n');
      expect(send('V VFOB'), 'RPRT -11\n');
      expect(send('s'), '0\nVFOA\n');
      expect(send('S 0 VFOA'), 'RPRT 0\n');
      expect(send('S 1 VFOB'), 'RPRT -11\n');
    });

    test('power status follows the connection', () {
      expect(send(r'\get_powerstat'), '1\n');
      rig.isConnected = false;
      expect(send(r'\get_powerstat'), '0\n');
      expect(send(r'\set_powerstat 1'), 'RPRT -11\n');
    });

    test('chk_vfo reports VFO mode off without RPRT', () {
      expect(send(r'\chk_vfo'), '0\n');
    });

    test('dump_caps ends with RPRT 0', () {
      final reply = send(r'\dump_caps');
      expect(reply, startsWith('Caps dump for model: 2\n'));
      expect(reply, endsWith('RPRT 0\n'));
    });

    test('dump_state follows the NET rigctl layout and ends with done', () {
      final lines = send(r'\dump_state').trimRight().split('\n');
      expect(lines.take(3), ['1', '2', '0']);
      expect(lines.last, 'done');
      // RX range list, then its terminator.
      expect(lines[4], '0 0 0 0 0 0 0');
      expect(lines.where((l) => l == '0 0 0 0 0 0 0'), hasLength(2));
      expect(lines.where((l) => l == '0 0'), hasLength(2));
    });

    test('unknown commands and send_cmd are RIG_ENAVAIL', () {
      expect(send('w FA;'), 'RPRT -11\n');
      expect(send('U NB 1'), 'RPRT -11\n');
      expect(send('Z'), 'RPRT -11\n');
    });

    test('blank lines produce nothing and q closes', () {
      expect(send('   '), '');
      expect(session.closed, isFalse);
      expect(send('q'), '');
      expect(session.closed, isTrue);
    });

    test('extended responses (+ prefix)', () {
      expect(send('+f'), 'get_freq:\nFrequency: 146520000\nRPRT 0\n');
      expect(send(r'+\set_freq 145500000'), 'set_freq: 145500000\nRPRT 0\n');
      expect(send('+m'), 'get_mode:\nMode: FM\nPassband: 15000\nRPRT 0\n');
      expect(send('+T 1'), 'set_ptt: 1\nRPRT -11\n');
    });
  });
}
