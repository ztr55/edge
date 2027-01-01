import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';

void main() {
  // WHY: finalized days need a new version when the analytics pin changes outputs.
  test('ED-2b adoption and workout rest repin name their output changes', () {
    expect(kAlgoVersion, 157);
    // #116 steadyRestingHr moves strain, so 142.
    expect(kAnalyticsPin, 'ab62910fca2f77c8cdf43c89164965e1c7579c0b');
    final src = File('lib/compute/derivation_engine.dart').readAsStringSync();
    final at = src.indexOf('// 121 → 122');
    expect(at, isNonNegative);
    final entry = src.substring(at, src.indexOf('const int kAlgoVersion', at));
    for (final change in ['f8e7d3c', '32', 'hrvTime', 'banisterTrimp',
      'ctlAtlTsb', 'cosinor', 'timeInZone', 'circadianNonparametric',
      'Lomb–Scargle', 'non-finite', 'irregular-screen gaps', 'D35', 'D36',
      'forward-only', 'staging labels unchanged']) {
      expect(entry, contains(change));
    }
    final repin = src.indexOf('// 122 → 123');
    expect(repin, isNonNegative);
    final repinEntry = src.substring(repin, src.indexOf('// 123 → 124', repin));
    for (final change in ['801c825', '#98', 'workout rest bridge',
      'duration-cap', 'saved-session overlap']) {
      expect(repinEntry, contains(change));
    }
    final mainRepin = src.substring(
        src.indexOf('// 123 → 124'), src.indexOf('// 124 → 125'));
    for (final change in ['a438df4', '#102-#110', '#110', 'regressing clocks',
      '5%', 'Cosinor', 'SDNN', 'uncertainty', 'HrvFreqStream v2',
      'CardioRowCache v3', 'PRSA']) {
      expect(mainRepin, contains(change));
    }
    // A bump must name its output change: v126 is the stress recalibration.
    final stressEntry = src.substring(
        src.indexOf('// 125 → 126'), src.indexOf('const int kAlgoVersion'));
    for (final change in ['#631', 'stress', 'kStressScoreFloorSi',
      'stress_backfill']) {
      expect(stressEntry, contains(change));
    }
    final deriveEntry = src.substring(
        src.indexOf('// 126 → 127'), src.indexOf('const int kAlgoVersion'));
    for (final change in ['stillness', 'active_min', 'vendor', 'ring naps']) {
      expect(deriveEntry, contains(change));
    }
    final wakingHr = src.substring(
        src.indexOf('// 147 → 148'), src.indexOf('// 148 → 149'));
    for (final change in ['hrLedWindow', 'waking hours', 'withdrawn']) {
      expect(wakingHr, contains(change));
    }
    final beatHr = src.substring(
        src.indexOf('// 148 → 149'), src.indexOf('// 149 → 150'));
    for (final change in ['ouraHr', 'hrFromBeats', '17fc3d0']) {
      expect(beatHr, contains(change));
    }
    final bedtime = src.substring(
        src.indexOf('// 149 → 150'), src.indexOf('// 150 → 151'));
    for (final change in ['kDeviceBedtimeNightSource', 'ac9fe48', '_holdBeats']) {
      expect(bedtime, contains(change));
    }
    final rest = src.substring(
        src.indexOf('// 150 → 151'), src.indexOf('// 151 → 152'));
    for (final change in ['hrLedWindow', 'ouraRests', 'wholeBedtimes']) {
      expect(rest, contains(change));
    }
    final open = src.substring(
        src.indexOf('// 151 → 152'), src.indexOf('// 152 → 153'));
    for (final change in ['kBedtimeOpenSec', 'ouraEdgeSec']) {
      expect(open, contains(change));
    }
    final movement = src.substring(
        src.indexOf('// 154 → 155'), src.indexOf('const int kAlgoVersion'));
    for (final change in ['movement_night', 'movementBars', '480602a',
      '5d54655', 'kReadingRowSql']) {
      expect(movement, contains(change));
    }
    final asleep = src.substring(
        src.indexOf('// 155 → 156'), src.indexOf('const int kAlgoVersion'));
    for (final change in ['sleep_estimate', 'presumed awake', 'sleepFromMovement', 'ab62910',
      '8bf6599', 'kReadingRowSql']) {
      expect(asleep, contains(change));
    }
    final met = src.substring(
        src.indexOf('// 156 → 157'), src.indexOf('const int kAlgoVersion'));
    for (final change in ['ouraMetCalories', 'activeKcalFromMetMinutes', 'e8c1839',
      'dev_met', 'kReadingRowSql', 'oura_calories_backfill.dart']) {
      expect(met, contains(change));
    }
  });
}
