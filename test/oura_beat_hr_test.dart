// An Oura Ring 5 sends its own heart rate only for the night and beats around
// the clock: every figure of ours reads one heart rate off both ([ouraHr]).

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';
const _day = '2026-10-04';
const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');

int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
final int _noon = _sec(DateTime(2026, 10, 4, 12));

/// One of the ring's own readings.
Future<void> _reading(int t, int hr) async =>
    (await LocalDb.instance).insert('decoded_onehz', {
      'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
      'ts_ms': t * 1000, 'rec_ts': t, 'counter': 0, 'hr': hr, //
    });

/// [n] beats at [bpm] from [from] on, one row a beat.
Future<void> _beats(int from, int n, int bpm) async {
  final batch = (await LocalDb.instance).batch();
  final rr = 60000 ~/ bpm;
  for (var i = 1; i <= n; i++) {
    final ms = from * 1000 + i * rr;
    batch.insert('decoded_rr', {
      'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
      'ts_ms': ms ~/ 1000 * 1000, 'rec_ts': ms ~/ 1000,
      'beat_index': ms % 1000, 'rr_ms': rr,
      'rr_ts_ms': ms ~/ 1000 * 1000, 'beat_ts_ms': ms, //
    });
  }
  await batch.commit(noResult: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_beat_hr_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
  });
  tearDown(LocalDb.close);

  Future<Map<int, int>> hr([int span = 3600]) async {
    final s = await ouraHr(_ring, _noon, _noon + span);
    return {for (var i = 0; i < s.length; i++) s.tsSec[i] - _noon: s.hr[i]};
  }

  test('beats give the 5 minutes the ring sent no heart rate for', () async {
    await _reading(_noon + 300, 60);
    await _beats(_noon, 250, 75); // the same 5 minutes: the reading stands
    await _beats(_noon + 600, 30, 80);
    await _beats(_noon + 1500, 1, 80);
    expect(await hr(), {300: 60, 900: 80});
  });

  test("the ring's readings and its beats leave no slot empty between them",
      () async {
    // Readings a few seconds off the grid, as the ring stamps them.
    await _reading(_noon + 299, 60);
    await _reading(_noon + 599, 61);
    await _beats(_noon + 600, 300, 75);
    await _beats(_noon + 900, 300, 75);
    expect((await hr()).keys, [300, 600, 900]);
  });

  test('the 5 minutes still running have no heart rate yet', () async {
    await _beats(_noon, 60, 60);
    expect(await hr(), isEmpty);
    await _beats(_noon + 400, 1, 60);
    expect(await hr(), {300: 60});
  });

  test('a slot belongs to one range only, whole', () async {
    await _beats(_noon, 700, 60);
    final a = await ouraHr(_ring, _noon, _noon + 299);
    final b = await ouraHr(_ring, _noon + 300, _noon + 600);
    expect(a.isEmpty, isTrue);
    expect([for (final t in b.tsSec) t - _noon], [300, 600]);
  });

  test('nothing sent, nothing read; and another device is not the ring',
      () async {
    expect(await hr(), isEmpty);
    await _beats(_noon, 700, 60);
    expect((await ouraHr('oura-other', _noon, _noon + 3600)).isEmpty, isTrue);
  });

  test('a day with beats alone is derived, its night and resting HR read off '
      'them', () async {
    await _beats(_sec(DateTime(2026, 10, 3, 12)), 10 * 3600 * 80 ~/ 60, 80);
    await _beats(_sec(DateTime(2026, 10, 3, 22)), 8 * 3600 * 54 ~/ 60, 54);
    await _beats(_sec(DateTime(2026, 10, 4, 6)), 12 * 3600 * 80 ~/ 60, 80);
    expect((await ouraRecTsMaxByDay(_ring)).keys, contains(_day));
    await DerivationEngine().runDays(_profile, {_day}, force: true);
    final cells = (await dayCells(_day))!;
    expect(cells['sleep_window']!['value'] as num, closeTo(480, 15));
    expect(cells['resting_hr']!['value'] as num, closeTo(54, 1));
    expect(cells['resting_hr']!['method'], 'hr_5min');
  });
}
