// Activity levels an Oura sent before Edge kept them are in the archive. Every stored
// day of the ring gets its active calories off them, in place of a figure off heart
// rate; where there is nothing to put there, that figure goes as well. Nothing else of a
// day moves.

@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show TimeAnchor;
import 'package:openstrap_edge/ble/adapters/adapter.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/compute/oura_calories_backfill.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';

int _at(int day, int h, [int m = 0, int s = 0]) =>
    DateTime(2026, 10, day, h, m, s).millisecondsSinceEpoch ~/ 1000;

/// The ring counts from its last start.
final int _boot = _at(1, 0);
int _ms(int unix) => (unix - _boot) * 1000;

List<int> _varint(int v) {
  final out = <int>[];
  while (v >= 128) {
    out.add(v % 128 + 128);
    v ~/= 128;
  }
  return out..add(v);
}

List<int> _u32(int v) =>
    [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];

typedef _R = (int tag, int ms, List<int> body);
_R _clock(int unix) => (0x42, _ms(unix), [..._u32(unix), 0, 0, 0, 0, 2]);

/// [minutes] at [tenths] of rest from [from] on, in records of up to 13.
List<_R> _span(int from, int minutes, int tenths) => [
      for (var i = 0; i < minutes; i += 13)
        () {
          final n = minutes - i < 13 ? minutes - i : 13;
          return (
            0x50,
            _ms(from + (i + n) * 60),
            [7, ...List.filled(n, tenths)],
          );
        }(),
    ];

double _kcal(int minutes, double met, [double kg = 72]) =>
    minutes * (met - 1.5) * 0.0175 * kg;

/// Bank [records] as one sync received at [at]: chunks of the ring's transfer.
Future<void> _archive(List<_R> records, int at) async {
  final bytes = [
    for (final (tag, ms, body) in records) ...[
      ...(() {
        final t = _varint(ms);
        final r = [0, tag, t.length + body.length, ...t, ...body];
        return [r.length & 0xff, r.length >> 8, ...r];
      })(),
    ],
  ];
  final batch = (await LocalDb.instance).batch();
  for (var i = 0; i < bytes.length; i += 230) {
    final d = bytes.sublist(i, i + 230 > bytes.length ? bytes.length : i + 230);
    final f = [0x2f, d.length + 1, 0x43, ...d];
    batch.insert(
      LocalDb.rawArchiveTable,
      LocalDb.rawArchiveRow(
        deviceId: _ring,
        hex: [for (final b in f) b.toRadixString(16).padLeft(2, '0')].join(),
        counter: null,
        packetType: 0x2f,
        recTs: null,
        capturedAt: at * 1000,
        reason: 'oura_evt_0x2f',
      ),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }
  await batch.commit(noResult: true);
}

/// A stored day as an older version left it: [hr] kcal off heart rate.
Future<void> _stored(int day, {double? hr = 0, String family = 'oura'}) =>
    LocalDb.putDayResult(
      dayId: '2026-10-0$day',
      algoVersion: 151,
      payloadJson: jsonEncode({
        'date': '2026-10-0$day',
        'device_family': family,
        'calories': hr,
        'scalars': {'rhr': 57.0, 'readiness': 61.0, 'calories': hr},
        'absent_notes': {
          'strain': 'need_baseline:have=0,need=3',
          if (hr == null) 'calories': needInputNote('accel_1hz'),
          'calories_total': needInputNote('accel_1hz'),
        },
      }),
      windowJson: '{"onset_ms":1}',
      finalized: true,
      rhr: 57,
      readiness: 61,
      series: {'rhr': 57, 'readiness': 61, 'calories': hr},
      seriesMethod: (k) => (
        method: 'hr_5min',
        family: 'hr_5min',
        cls: k == 'calories' ? 'unavailable' : 'ours',
      ),
      source: 'band',
      deviceFamily: family,
      coverageDevices: _ring,
    );

Future<Map> _payload(int day) async => jsonDecode((await LocalDb.dayResult(
    '2026-10-0$day'))!['payload_json'] as String) as Map;
Future<num?> _of(int day) async =>
    ((await _payload(day))['scalars'] as Map)['calories'] as num?;

Future<Map<String, Object?>?> _row(String table, int day, String key) async =>
    (await (await LocalDb.instance).query(table,
            where: 'date = ? AND key = ?', whereArgs: ['2026-10-0$day', key]))
        .firstOrNull;

Future<List<int>> _rows() async => [
      for (final r in await (await LocalDb.instance)
          .query('decoded_onehz', where: 'dev_met IS NOT NULL', orderBy: 'rec_ts'))
        r['rec_ts'] as int,
    ];

Future<void> _hr(int from, int to) => LocalDb.commitSyncBatch(const [], const [],
        deviceId: _ring,
        deviceFamily: 'oura',
        neutrals: [
          for (var t = from; t < to; t += 300)
            NeutralSample(anchor: TimeAnchor.measured, tsEpoch: t, hr: 90),
        ]);

/// Every table of the app but [skip], row by row.
Future<Map<String, String>> _dump({Set<String> skip = const {}}) async {
  final db = await LocalDb.instance;
  return {
    for (final t in await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"))
      if (!skip.contains(t['name']))
        t['name'] as String:
            '${await db.rawQuery('SELECT * FROM "${t['name']}"')}',
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  // 40 minutes on the 3rd, 10 of them on the 4th already; 20 more on the 4th.
  final both = [
    ..._span(_at(3, 23, 30), 40, 35),
    ..._span(_at(4, 10), 20, 45),
    _clock(_at(4, 12)),
  ];
  final third = _kcal(30, 3.5), fourth = _kcal(10, 3.5) + _kcal(20, 4.5);
  final received = _at(4, 12, 1);

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_calories_backfill_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
  });
  tearDown(LocalDb.close);

  Future<void> again() async => (await LocalDb.instance).delete(
      'compute_freshness',
      where: 'key = ?',
      whereArgs: [kOuraCaloriesBackfillKey]);

  test('a stored day gets its own minutes, in every place that holds them',
      () async {
    await _stored(3);
    await _stored(4, hr: 1900);
    await _archive(both, received);
    expect(await backfillOuraCaloriesOnce(72), 2);
    expect(await _of(3), closeTo(third, 1e-9));
    expect(await _of(4), closeTo(fourth, 1e-9));
    final day = await _payload(4);
    expect(day['calories'], fourth.roundToDouble());
    expect(day['calories_method'], kDeviceMetMethod);
    expect(day['absent_notes'], {
      'strain': 'need_baseline:have=0,need=3',
      'calories_total': kNoTotalFromMetNote,
    });
    expect((await _row('metric_series', 4, 'calories'))!['value'],
        closeTo(fourth, 1e-9));
    final m = (await _row('metric_method', 4, 'calories'))!;
    expect((m['method'], m['class']), (kDeviceMetMethod, 'ours'));
  });

  test('nothing else moves', () async {
    await _stored(3);
    await _stored(4);
    await _archive(both, received);
    const touched = {'day_result', 'metric_series', 'metric_method'};
    final before = await _dump(skip: touched);
    final db = await LocalDb.instance;
    Future<List<Object?>> rest() async => [
          for (final t in ['metric_series', 'metric_method'])
            await db.query(t,
                where: "key NOT IN ('calories', 'calories_total')",
                orderBy: 'date, key'),
          for (final r in await db.query('day_result', orderBy: 'day_id'))
            () {
              final d = jsonDecode(r['payload_json'] as String) as Map
                ..remove('calories')
                ..remove('calories_method');
              (d['scalars'] as Map).remove('calories');
              (d['absent_notes'] as Map).remove('calories_total');
              return {...r, 'payload_json': jsonEncode(d)};
            }(),
        ];
    final rows = await rest();
    await backfillOuraCaloriesOnce(72);
    final after = await _dump(skip: touched);
    expect({
      for (final k in after.keys)
        if (after[k] != before[k]) k,
    }, {'compute_freshness'}, reason: 'no raw row: none of the days has any');
    expect('${await rest()}', '$rows');
  });

  test('a figure off heart rate goes where there is no level', () async {
    await _stored(2, hr: 2100);
    await _stored(4);
    await _archive(both, received);
    expect(await backfillOuraCaloriesOnce(72), 2);
    final day = await _payload(2);
    expect((day['calories'], (day['scalars'] as Map)['calories']), (null, null));
    expect((day['absent_notes'] as Map)['calories'], needInputNote('device_met'));
    expect((await _row('metric_series', 2, 'calories'))!['value'], isNull);
  });

  test("another device's day stays", () async {
    await _stored(4, hr: 800, family: 'gen4');
    await _archive(both, received);
    final was = await _payload(4);
    expect(await backfillOuraCaloriesOnce(72), 0);
    expect(await _payload(4), was);
    expect((await _row('metric_series', 4, 'calories'))!['value'], 800);
  });

  test('without a weight the days say so, and get theirs once there is one',
      () async {
    await _stored(4, hr: 1900);
    await _archive(both, received);
    expect(await backfillOuraCaloriesOnce(null), 1);
    expect(await _of(4), isNull);
    expect(((await _payload(4))['absent_notes'] as Map)['calories'],
        needInputNote('weight_kg'));
    expect(await backfillOuraCaloriesOnce(null), 0);
    expect(await backfillOuraCaloriesOnce(72), 1);
    expect(await _of(4), closeTo(fourth, 1e-9));
    expect((await _payload(4))['absent_notes'], isNot(contains('calories')));
    // And only then: a later change of weight is not history's.
    expect(await backfillOuraCaloriesOnce(90), 0);
    expect(await _of(4), closeTo(fourth, 1e-9));
  });

  test('a deleted day stays empty', () async {
    await _stored(4);
    // Rows are kept from the 2nd on, so the 3rd is not simply below them.
    await _hr(_at(2, 0), _at(4, 12));
    await LocalDb.deleteDays({'2026-10-03'});
    await _archive(both, received);
    await backfillOuraCaloriesOnce(72);
    expect(await LocalDb.dayResult('2026-10-03'), isNull);
    expect(await _rows(), hasLength(30));
    expect((await _rows()).first, greaterThanOrEqualTo(_at(4, 0)));
    expect(await _row('metric_series', 3, 'calories'), isNull);
    expect(await _of(4), closeTo(fourth, 1e-9));
  });

  test('a second run changes nothing, nor one that starts over', () async {
    await _stored(3);
    await _stored(4);
    await _hr(_at(4, 0), _at(4, 12));
    await _archive(both, received);
    await backfillOuraCaloriesOnce(72);
    expect(await _rows(), hasLength(30), reason: 'from the first kept day on');
    final before = await _dump(skip: {'compute_freshness'});
    expect(await backfillOuraCaloriesOnce(72), 0);
    await again();
    expect(await backfillOuraCaloriesOnce(72), 0);
    expect(await _dump(skip: {'compute_freshness'}), before);
  });

  test('a day with more than the archive holds keeps it', () async {
    // As after a restore: the days come along, the archive does not.
    await _stored(3);
    await _archive(both, received);
    await backfillOuraCaloriesOnce(72);
    final was = await _payload(3);
    await (await LocalDb.instance).delete(LocalDb.rawArchiveTable);
    await again();
    expect(await backfillOuraCaloriesOnce(72), 0);
    expect(await _payload(3), was);
  });

  test('with its raw rows still there a day derived again has the same',
      () async {
    await _hr(_at(4, 0), _at(4, 12));
    await _archive(both, received);
    Future<void> derive() => DerivationEngine().runDays(
        const Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm'),
        {'2026-10-04'},
        force: true);
    await derive();
    expect(await _of(4), isNull);
    expect(await backfillOuraCaloriesOnce(72), 1);
    final was = await _payload(4);
    expect(await _of(4), closeTo(fourth, 1e-9));
    await derive();
    expect(await _payload(4), was);
  });

  test('minutes synced already, a second off, are not there twice', () async {
    await _hr(_at(4, 0), _at(4, 12));
    await LocalDb.commitSyncBatch(const [], const [],
        deviceId: _ring,
        deviceFamily: 'oura',
        neutrals: [
          for (var i = 0; i < 20; i++)
            NeutralSample(
                anchor: TimeAnchor.measured,
                tsEpoch: _at(4, 10, i, 31),
                activityMet: 4.5),
        ]);
    await _stored(4);
    await _archive(both, received);
    await backfillOuraCaloriesOnce(72);
    expect(await _rows(), hasLength(30));
    expect(await _of(4), closeTo(fourth, 1e-9));
  });

  test('a write that fails leaves it to be done again', () async {
    await _stored(4);
    await _hr(_at(4, 0), _at(4, 12));
    await _archive(both, received);
    ResetGate.enter();
    try {
      await expectLater(backfillOuraCaloriesOnce(72), throwsStateError);
    } finally {
      ResetGate.leave();
    }
    expect(await LocalDb.computeFreshness(kOuraCaloriesBackfillKey), isNull);
    expect(await backfillOuraCaloriesOnce(72), 1);
  });

  test('another active wearable: not done, not marked', () async {
    await LocalDb.upsertDevice(id: 'garmin-1', adapterId: 'garmin', remoteId: 'AA:08');
    await LocalDb.setCursor(kActiveWearableCursor, 'garmin-1');
    await LocalDb.setCursor(wearableEnabledCursor('garmin'), '1');
    await _archive(both, received);
    expect(await backfillOuraCaloriesOnce(72), 0);
    expect(await LocalDb.computeFreshness(kOuraCaloriesBackfillKey), isNull);
  });
}
