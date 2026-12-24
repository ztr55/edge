// A ring that gives heart rate only while its wearer sleeps (an Oura Ring 5):
// nothing tells where the night began and ended, so none is stored or served,
// and one an older version stored off the same rows is taken back.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';
const _day = '2026-10-04';
const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');

int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;

/// HR every 5 min from [from] to [to], with a night's dip, and its beats.
Future<void> _hr(DateTime from, DateTime to, {int bpm = 58}) async {
  final db = await LocalDb.instance;
  final a = _sec(from), b = _sec(to);
  final batch = db.batch();
  for (var t = a, i = 0; t < b; t += 300, i++) {
    final x = (t - a) / (b - a);
    final hr = bpm - (bpm < 65 ? (24 * x * (1 - x)).round() : 0) + i % 3 - 1;
    batch.insert('decoded_onehz', {
      'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
      'ts_ms': t * 1000,
      'rec_ts': t, 'counter': 0, 'hr': hr, //
    });
    for (var k = 0; k < 6; k++) {
      batch.insert('decoded_rr', {
        'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
      'ts_ms': t * 1000,
        'rec_ts': t, 'beat_index': k, 'rr_ms': 60000 ~/ hr,
        'rr_ts_ms': t * 1000 + k * 1000, //
      });
    }
  }
  await batch.commit(noResult: true);
}

Future<void> _storeOldNight(String source) => LocalDb.putDayResult(
      dayId: _day,
      algoVersion: kAlgoVersion - 1,
      payloadJson: jsonEncode({
        'date': _day,
        'device_family': 'oura',
        'sleep_source': source,
        'scalars': {'rhr': 51, 'rmssd': 40},
        'sleep': {
          'accounting': {
            'value': {'in_bed_sec': 11400, 'tst_sec': 11400}
          }
        },
      }),
      windowJson: '{}',
      rhr: 51,
      rmssd: 40,
      series: const {'rhr': 51, 'rmssd': 40},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_night_hr_only_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
    await _hr(DateTime(2026, 10, 3, 22), DateTime(2026, 10, 4, 6));
    await _hr(DateTime(2026, 10, 4, 22), DateTime(2026, 10, 5));
  });
  tearDown(LocalDb.close);

  Future<void> derive() =>
      DerivationEngine().runDays(_profile, {_day}, force: true);
  Future<List<Map<String, Object?>>> series(String key) async =>
      (await LocalDb.instance).query('metric_series',
          where: 'date = ? AND key = ? AND value IS NOT NULL',
          whereArgs: [_day, key]);

  test('no night, and nothing read inside one', () async {
    await derive();
    final row = (await LocalDb.dayResult(_day))!;
    expect(row['rhr'], isNull);
    expect(row['rmssd'], isNull);
    final cells = (await dayCells(_day))!;
    for (final r in ['sleep_window', 'resting_hr', 'nadir_dip']) {
      expect(cells[r]!['class'], 'unavailable', reason: r);
      expect(cells[r]!['reason'], Why.noNight.name, reason: r);
    }
    for (final r in ['hrv', 'respiratory_rate', 'stress', 'readiness']) {
      expect(cells[r]!['value'], isNull, reason: r);
    }
  });

  test('a night stored off the same heart rate is taken back', () async {
    await _storeOldNight('auto_fallback');
    expect(await series('rhr'), hasLength(1));
    await derive();
    expect((await LocalDb.dayResult(_day))!['rhr'], isNull);
    expect(await series('rhr'), isEmpty,
        reason: 'it would go on feeding the resting HR baseline');
    expect(await series('rmssd'), isEmpty);
  });

  test('not when part of its heart rate has been pruned since', () async {
    await _storeOldNight('auto_fallback');
    await LocalDb.setCursor(
        'decoded_pruned_before', '${_sec(DateTime(2026, 10, 4))}');
    await derive();
    expect((await LocalDb.dayResult(_day))!['rhr'], 51);
  });

  test('nor a night the ring staged itself', () async {
    await _storeOldNight('vendor_staged');
    await derive();
    expect((await LocalDb.dayResult(_day))!['rhr'], 51);
  });

  test('with heart rate through the day the night is whole', () async {
    await _hr(DateTime(2026, 10, 3, 12), DateTime(2026, 10, 3, 22), bpm: 76);
    await _hr(DateTime(2026, 10, 4, 6), DateTime(2026, 10, 4, 22), bpm: 76);
    await derive();
    final cells = (await dayCells(_day))!;
    expect(cells['sleep_window']!['class'], 'ours');
    expect(cells['sleep_window']!['value'] as num, closeTo(480, 15));
    expect(cells['resting_hr']!['value'], isNotNull);
  });
}
