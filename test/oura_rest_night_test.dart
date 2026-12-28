// An Oura Ring 5 reports a night's time in bed hours after it ended. Until then
// the night is the stretch it kept sending its own heart rate over, which it
// does only while its wearer rests; never a guess off the heart rate's level.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/vendor_sleep.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/sync/wearable_sync.dart' show wearableSyncedCursor;
import 'package:openstrap_edge/ui2/screens/sleep_detail.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';
const _day = '2026-10-04';
const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');

int _at(int day, int h, [int m = 0]) =>
    DateTime(2026, 10, day, h, m).millisecondsSinceEpoch ~/ 1000;

// A made-up night, and a rest in the evening before it.
final int _evening = _at(3, 21, 40), _eveningEnd = _at(3, 22, 10);
final int _bed = _at(3, 22, 35), _up = _at(4, 7, 25);

Future<void> _rows(int from, int to, int step, Map<String, Object?> v) async {
  final batch = (await LocalDb.instance).batch();
  for (var t = from; t <= to; t += step) {
    batch.insert('decoded_onehz', {
      'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
      'ts_ms': t * 1000, 'rec_ts': t, 'counter': 0, ...v, //
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  await batch.commit(noResult: true);
}

/// The ring's own heart rate over a rest, each for the 5 minutes before it.
Future<void> _own(int from, int to, {int bpm = 58}) =>
    _rows(from + 300, to, 300, {'hr': bpm});

/// Worn from the noon before to [until]: temperature all along and daytime
/// beats that dip in the small hours, so that the level alone would leave out the
/// start of the night.
Future<void> _worn(int until) async {
  await _rows(_at(3, 12) + 7, until, 300, {'skin_temp_c': 34.5});
  final batch = (await LocalDb.instance).batch();
  for (var t = _at(3, 12) + 11; t < until; t += 300) {
    final asleep = t > _bed && t < _up;
    final rr = !asleep ? 740 : t < _at(4, 0, 30) ? 860 : 1040;
    for (var k = 0; k < 40; k++) {
      final ms = t * 1000 + k * rr;
      batch.insert('decoded_rr', {
        'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
        'ts_ms': ms ~/ 1000 * 1000, 'rec_ts': ms ~/ 1000,
        'beat_index': ms % 1000, 'rr_ms': rr + 20 * ((k * 7) % 5 - 2),
        'rr_ts_ms': ms ~/ 1000 * 1000, 'beat_ts_ms': ms, //
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
  }
  await batch.commit(noResult: true);
}

Future<void> _report(int from, int to) =>
    LocalDb.putVendorSleepEpochs([VendorEpoch(from, to, 'light')],
        deviceId: _ring, source: kDeviceBedtimeNightSource);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_rest_night_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
  });
  tearDown(LocalDb.close);

  Future<Map> derive([String day = _day]) async {
    await DerivationEngine().runDays(_profile, {day}, force: true);
    return jsonDecode((await LocalDb.dayResult(day))!['payload_json'] as String)
        as Map;
  }

  (int, int)? window(Map day) {
    final w = ((day['sleep'] as Map)['window'] as Map)['value'];
    return w is Map
        ? (
            (w['onset_ms'] as num) ~/ 1000,
            (w['offset_ms'] as num) ~/ 1000,
          )
        : null;
  }

  test('the morning: the whole night, not its lowest hours, nor the evening',
      () async {
    await _worn(_at(4, 10));
    await _own(_evening, _eveningEnd);
    await _own(_bed, _up);
    final day = await derive();
    expect(day['sleep_source'], kDeviceRestNightSource);
    expect(window(day), (_bed, _up));
    expect(day.containsKey('hr_sleep_window'), isFalse);
    expect((day['scalars'] as Map)['tst_min'], isNull);
    final cells = (await dayCells(_day))!;
    expect(cells['sleep_window'], containsPair('class', 'device'));
    expect(cells['sleep_window'], containsPair('value', 530));
    expect(cells['resting_hr']!['value'], isNotNull);
  });

  test("the ring's report replaces it, a shorter one too", () async {
    await _worn(_at(4, 13));
    await _own(_bed, _up);
    await derive();
    await _report(_bed + 600, _up - 600);
    final day = await derive();
    expect(day['sleep_source'], kDeviceBedtimeNightSource);
    expect(window(day), (_bed + 600, _up - 600));
  });

  test('a night still going is none yet, whatever the ring reported of it',
      () async {
    await _worn(_at(4, 2, 30));
    await _own(_bed, _at(4, 2));
    await _report(_bed, _at(4, 1, 20));
    expect((await derive())['sleep_source'], 'none');
  });

  test('a report of a part of the night does not stand for it', () async {
    await _worn(_at(4, 13));
    await _own(_bed, _up);
    await _report(_bed, _at(4, 2));
    await _report(_at(4, 2, 30), _up);
    expect(window(await derive()), (_bed, _up));
  });

  test('a rest in the evening does not discard a report', () {
    VendorNight bed(int a, int b) => VendorNight(
        deviceId: _ring,
        source: kDeviceBedtimeNightSource,
        decodedAtSec: b,
        epochs: [VendorEpoch(a, b, 'light')]);
    final n = [bed(_eveningEnd - 300, _up)];
    expect(
        wholeBedtimes(n, [
          (startSec: _evening - 3600, endSec: _eveningEnd),
          (startSec: _bed, endSec: _up),
        ], edgeSec: _up + 3600),
        n);
  });

  test('a report closed by a sync in the night is none yet', () async {
    final sync = _at(4, 4, 25);
    await _worn(sync);
    await _own(_bed, sync);
    await _report(_bed, sync);
    expect((await derive())['sleep_source'], 'none');

    // The next sync brings the rest of the night, and the ring's new report.
    await _worn(_up + 20 * 60);
    await _own(_bed, _up);
    await _report(_bed, _up);
    final day = await derive();
    expect(day['sleep_source'], kDeviceBedtimeNightSource);
    expect(window(day), (_bed, _up));
  });

  test('a rest soon after getting up neither hides nor lengthens a report',
      () async {
    // Still again 8 min after getting up: the first heart rate comes 13 min after
    // the night's last, a hole a night can have as well.
    await _worn(_up + 2 * 3600);
    await _own(_bed, _up);
    await _own(_up + 8 * 60, _up + 58 * 60);
    await _report(_bed, _up);
    final day = await derive();
    expect(day['sleep_source'], kDeviceBedtimeNightSource);
    expect(window(day), (_bed, _up));
  });

  test('a report stands once a later sync brought nothing newer', () async {
    await _worn(_up);
    await _own(_bed, _up);
    await _report(_bed, _up);
    expect((await derive())['sleep_source'], 'none');
    await LocalDb.setCursor(
        wearableSyncedCursor('oura'), '${_up + kBedtimeOpenSec}');
    expect((await derive())['sleep_source'], kDeviceBedtimeNightSource);
  });

  test('the score off a preliminary night is not pinned', () async {
    // Today, up at 7:00 and synced since: the pin is only for today.
    final now = DateTime.now();
    int at(int d, int h) =>
        DateTime(now.year, now.month, now.day + d, h).millisecondsSinceEpoch ~/
        1000;
    final today = todayLabel();
    await _rows(at(-1, 12) + 7, at(0, 9), 300, {'skin_temp_c': 34.5});
    await _own(at(-1, 23), at(0, 7));
    final batch = (await LocalDb.instance).batch();
    for (var k = 0, ms = at(-1, 23) * 1000; ms < at(0, 7) * 1000; k++) {
      final rr = 1030 + 25 * ((k * 7) % 5 - 2);
      batch.insert('decoded_rr', {
        'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
        'ts_ms': ms ~/ 1000 * 1000, 'rec_ts': ms ~/ 1000,
        'beat_index': ms % 1000, 'rr_ms': rr,
        'rr_ts_ms': ms ~/ 1000 * 1000, 'beat_ts_ms': ms, //
      });
      ms += rr;
    }
    await batch.commit(noResult: true);
    // Enough earlier nights of the ring's for a score.
    for (var d = 1; d <= 20; d++) {
      final v = {'rhr': 54.0 + d % 7, 'rmssd': 40.0, 'ln_rmssd': 3.6 + d % 4 / 10};
      final day = dayLabelOf(DateTime(now.year, now.month, now.day - d));
      await LocalDb.putDayResult(
        dayId: day,
        algoVersion: kAlgoVersion,
        payloadJson: jsonEncode(
            {'date': day, 'device_family': 'oura', 'scalars': v}),
        windowJson: '{}',
        series: v,
        deviceFamily: 'oura',
      );
    }
    final day = await derive(today);
    expect(day['sleep_source'], kDeviceRestNightSource);
    expect((day['scalars'] as Map)['readiness'], isNotNull);
    expect((await LocalDb.frozenHeadline())?.day, isNot(today));
  });

  test('no rest long enough, no night; and none guessed', () async {
    await _worn(_at(4, 10));
    expect((await derive())['sleep_source'], 'none');
    await _own(_evening, _eveningEnd);
    expect((await derive())['sleep_source'], 'none');
  });

  test('a rest running past midnight is the next day\'s', () async {
    await _worn(_at(4, 10));
    await _own(_at(3, 21), _up);
    expect(await ouraNight(_ring, _at(2, 12), _at(4, 0) - 1), isNull);
    expect((await ouraNight(_ring, _at(3, 12), _at(5, 0) - 1))!.offsetSec, _up);
  });

  test('a ring that measures all day says nothing by measuring', () async {
    await _worn(_at(4, 13));
    await _own(_at(3, 12), _at(4, 13));
    expect((await ouraRests(_ring, _at(3, 12), _at(5, 0) - 1)).rests, isEmpty);
  });

  test('a night the previous version guessed is replaced', () async {
    await _worn(_at(4, 10));
    await _own(_bed, _up);
    await LocalDb.putDayResult(
      dayId: _day,
      algoVersion: kAlgoVersion - 1,
      payloadJson: jsonEncode({
        'date': _day,
        'device_family': 'oura',
        'sleep_source': 'auto_fallback',
        'scalars': {'rhr': 51, 'tst_min': 360},
      }),
      windowJson: '{}',
      rhr: 51,
      series: const {'rhr': 51, 'tst_min': 360},
    );
    expect(window(await derive()), (_bed, _up));
    expect(
        await (await LocalDb.instance).query('metric_series',
            where: "date = ? AND key = 'tst_min' AND value IS NOT NULL",
            whereArgs: [_day]),
        isEmpty,
        reason: 'it was no time asleep');
  });

  testWidgets('Sleep calls it preliminary', (t) async {
    late Map<String, dynamic> night;
    await t.runAsync(() async {
      await _worn(_at(4, 10));
      await _own(_bed, _up);
      await derive();
      night = await LocalRepositoryImpl(getProfileMap: () => const {})
          .getDaySleepV2(_day);
    });
    t.view.physicalSize = const Size(390, 6000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
        home: SleepDetail(data: SleepData(day: _day, night: night))));
    await t.pumpAndSettle();
    expect(find.text('Time in bed'), findsOneWidget);
    expect(find.text('Preliminary time in bed'), findsOneWidget);
    expect(find.text('8h 50m'), findsWidgets);
    expect(find.text('Total sleep'), findsNothing);
    // Why there are no stages, and no comparison to wait for.
    expect(find.textContaining('Only your time in bed is known'), findsOneWidget);
    expect(find.textContaining('No beat timing'), findsNothing);
    expect(find.text('Not enough nights to compare'), findsNothing);
  });
}
