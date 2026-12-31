// Movement an Oura sent before Edge could read it is in the archive. It goes to the
// nights it belongs to: beside the raw rows where those are still there, and into the
// stored result everywhere, without moving anything else.

@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show TimeAnchor;
import 'package:openstrap_edge/ble/adapters/adapter.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/compute/oura_movement_backfill.dart';
import 'package:openstrap_edge/compute/oura_step_backfill.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/vendor_sleep.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:openstrap_edge/sync/wearable_sync.dart' show wearableSyncedCursor;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';
const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');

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

/// The clock record; [late] dates everything near it that many seconds later.
_R _clock(int unix, {int late = 0}) =>
    (0x42, _ms(unix), [..._u32(unix + late), 0, 0, 0, 0, 2]);

/// The movement records over `[from, to]`, a level by the second its step ends.
List<_R> _night(int from, int to, int Function(int endSec) level) {
  final out = <_R>[];
  var levels = <int>[];
  for (var t = from + 30; t <= to; t += 30) {
    levels.add(level(t));
    if (levels.length < 52 && t + 30 <= to) continue;
    final body = [((levels.length - 1) % 4) << 4];
    for (var i = 0; i < levels.length; i += 4) {
      var b = 0;
      for (var k = 0; k < 4; k++) {
        b = b << 2 | (i + k < levels.length ? levels[i + k] : 0);
      }
      body.add(b);
    }
    out.add((0x6b, _ms(t), body));
    levels = [];
  }
  return out;
}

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

/// A stored day whose night ran over `[from, to]`, as an older version left it.
Future<void> _stored(int day,
        {int? from, int? to, String family = 'oura', Map? movement}) =>
    LocalDb.putDayResult(
      dayId: '2026-10-0$day',
      algoVersion: 151,
      payloadJson: jsonEncode({
        'date': '2026-10-0$day',
        'device_family': family,
        'sleep_source': 'device_rest',
        'sleep': {
          'window': {
            'value': from == null
                ? '—'
                : {'onset_ms': from * 1000, 'offset_ms': to! * 1000},
          },
        },
        'scalars': {'rhr': 57.0, 'readiness': 61.0},
        'movement_night': ?movement,
      }),
      windowJson: '{"onset_ms":1}',
      finalized: true,
      rhr: 57,
      readiness: 61,
      series: {'rhr': 57, 'readiness': 61},
      source: 'band',
      deviceFamily: family,
      coverageDevices: _ring,
    );

/// Heart rate and beats over [from, to), as a sync stores them.
Future<void> _hr(int from, int to) => LocalDb.commitSyncBatch(const [], const [],
        deviceId: _ring,
        deviceFamily: 'oura',
        neutrals: [
          for (var t = from, i = 0; t < to; t += 300, i++)
            NeutralSample(anchor: TimeAnchor.measured, tsEpoch: t, hr: 54 + i % 3),
          for (var ms = from * 1000, i = 0; ms < to * 1000; ms += 6420, i++)
            NeutralSample(
              anchor: TimeAnchor.measured,
              tsEpoch: ms ~/ 1000,
              rrMs: [for (var k = 0; k < 6; k++) 1070 + 25 * ((i + k) * 7 % 5 - 2)],
              beatTsMs: [for (var k = 0; k < 6; k++) ms - (5 - k) * 1070],
            ),
        ]);

Future<List<Map<String, Object?>>> _levelRows() async =>
    (await LocalDb.instance).query('decoded_onehz',
        columns: ['rec_ts', 'dev_movement_level'],
        where: 'dev_movement_level IS NOT NULL',
        orderBy: 'rec_ts');

Future<Map> _payload(int day) async => jsonDecode((await LocalDb.dayResult(
    '2026-10-0$day'))!['payload_json'] as String) as Map;
Future<Map?> _bars(int day) async =>
    (await _payload(day))['movement_night'] as Map?;
List _levels(Map? bars) => bars!['levels'] as List;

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

  // Two nights: to the 4th, 100 bars; to the 5th, 96.
  final bed4 = _at(3, 22), up4 = _at(4, 6, 20);
  final bed5 = _at(4, 22, 30), up5 = _at(5, 6, 30);
  int level(int t) => (t ~/ 30) % 37 == 0 ? 3 : (t ~/ 30) % 23 == 0 ? 2 : 0;
  // The ring logs day and night.
  final both = [
    ..._night(bed4 - 3600, _at(4, 12), level),
    _clock(_at(4, 12)),
    ..._night(_at(4, 12), up5 + 1800, level),
    _clock(up5 + 1800),
  ];
  final received = up5 + 1860;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_movement_backfill_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
    await LocalDb.setCursor(wearableSyncedCursor('oura'), '${up5 + 4 * 3600}');
  });
  tearDown(LocalDb.close);

  Future<void> again() async => (await LocalDb.instance).delete(
      'compute_freshness',
      where: 'key = ?',
      whereArgs: [kOuraMovementBackfillKey]);

  group('raw rows gone', () {
    test('the stored night gets its bars, and nothing else moves', () async {
      await _stored(4, from: bed4, to: up4);
      await _stored(5, from: bed5, to: up5);
      await _archive(both, received);
      final before = await _dump(skip: {'day_result'});
      final rows = await (await LocalDb.instance).query('day_result');

      expect(await backfillOuraMovementOnce(), 2);
      final bars = await _bars(4);
      expect(
          (bars!['method'], bars['start_ts'], bars['end_ts'], bars['bar_sec']),
          (kOuraMovementMethod, bed4, up4, 300));
      expect(_levels(bars), hasLength(100));
      expect(_levels(bars), isNot(contains(null)));
      expect(_levels(bars).toSet(), {0, 2, 3});

      final after = await _dump(skip: {'day_result'});
      expect({
        for (final k in after.keys)
          if (after[k] != before[k]) k,
      }, {'compute_freshness'}, reason: 'the marker, and no row anywhere');
      for (final was in rows) {
        final now = (await (await LocalDb.instance).query('day_result',
                where: 'day_id = ?', whereArgs: [was['day_id']]))
            .single;
        Map<String, Object?> rest(Map<String, Object?> r) =>
            {...r}..remove('payload_json');
        expect(rest(now), rest(was));
        expect(
            jsonEncode((jsonDecode(now['payload_json'] as String) as Map)
              ..remove('movement_night')),
            was['payload_json']);
      }
    });

    test('no row comes back below the prune, and no day', () async {
      // The 4th is pruned up to its midnight's end; the 5th is kept.
      await _stored(4, from: bed4, to: up4);
      await _hr(_at(5, 0), up5);
      await LocalDb.setCursor(
          LocalDb.kDecodedPrunedBeforeCursor, '${_at(5, 0)}');
      await _archive(both, received);
      final days = await ouraRecTsMaxByDay(_ring);
      final newest = await LocalDb.newestReadingSec(_ring);
      await backfillOuraMovementOnce();
      final rows = await _levelRows();
      expect(rows, isNotEmpty);
      expect(rows.first['rec_ts'], greaterThanOrEqualTo(_at(5, 0)));
      expect(await ouraRecTsMaxByDay(_ring), days);
      expect(await LocalDb.newestReadingSec(_ring), newest);
      expect(await LocalDb.getCursorInt(LocalDb.kDecodedPrunedBeforeCursor),
          _at(5, 0));
      expect(await _bars(4), isNotNull);
    });

    test('a hole in the archive is missing, not still', () async {
      await _stored(4, from: bed4, to: up4);
      await _archive([
        ..._night(bed4, bed4 + 3600, (_) => 0),
        ..._night(bed4 + 7200, up4, (_) => 0),
        _clock(up4),
      ], up4 + 60);
      await backfillOuraMovementOnce();
      expect(_levels(await _bars(4)).where((x) => x == null), hasLength(12));
    });
  });

  group('raw rows still there', () {
    setUp(() async {
      await _hr(bed4 - 12 * 3600, up5);
      await LocalDb.putVendorSleepEpochs(
          [VendorEpoch(bed4, up4, 'light'), VendorEpoch(bed5, up5, 'light')],
          deviceId: _ring, source: kDeviceBedtimeNightSource);
      await _archive(both, received);
    });

    Future<void> derive() => DerivationEngine()
        .runDays(_profile, {'2026-10-04', '2026-10-05'}, force: true);

    test('the bars are there at once, and the same once derived again', () async {
      await derive();
      expect(await _bars(4), isNull);
      expect(await backfillOuraMovementOnce(), 2);
      final four = await _bars(4), five = await _bars(5);
      expect(_levels(four), hasLength(100));
      expect(_levels(five), isNot(contains(null)));
      await derive();
      expect(await _bars(4), four);
      expect(await _bars(5), five);
    });

    test('nothing else of the days moves, then or after', () async {
      Future<String> rest() async {
        final out = [];
        for (final d in [4, 5]) {
          out.add((await _payload(d))..remove('movement_night'));
        }
        out.add(await (await LocalDb.instance)
            .query('metric_series', orderBy: 'date, key'));
        return jsonEncode(out);
      }

      // Twice: a day's evening is told from the next night only once that is stored.
      await derive();
      await derive();
      final before = await rest();
      await backfillOuraMovementOnce();
      expect(await rest(), before);
      await derive();
      expect(await rest(), before);
    });

    test('a night with part of its levels is completed', () async {
      // As if the build that reads them had come in the middle of the night to the
      // 5th: only the records since then were stored.
      final two = _at(5, 2);
      await LocalDb.commitSyncBatch(const [], const [],
          deviceId: _ring,
          deviceFamily: 'oura',
          neutrals: [
            for (var t = _at(4, 12) + 30; t <= up5; t += 30)
              if (t > two)
                NeutralSample(
                    anchor: TimeAnchor.measured,
                    tsEpoch: t + 1,
                    movementLevel: level(t)),
          ]);
      await derive();
      final part = _levels(await _bars(5));
      expect(part.where((x) => x == null).length, inInclusiveRange(40, 44));
      final stored = (await _levelRows()).length;
      expect(await backfillOuraMovementOnce(), 2);
      final full = _levels(await _bars(5));
      expect(full, isNot(contains(null)));
      expect(full.sublist(50), part.sublist(50));
      // Each step is there once: the synced ones, 1 s off, are not doubled.
      final rows = (await _levelRows()).length;
      expect(rows, greaterThan(stored));
      final steps = (up5 + 1800 - (bed4 - 3600)) ~/ 30;
      expect(rows, inInclusiveRange(steps - 2, steps + 2));
    });

    test('a complete night stays as it is', () async {
      await backfillOuraMovementOnce();
      await derive();
      final rows = await _levelRows(), four = await _bars(4);
      await again();
      expect(await backfillOuraMovementOnce(), 0);
      expect(await _levelRows(), rows);
      expect(await _bars(4), four);
    });
  });

  group('once', () {
    setUp(() async {
      await _hr(_at(4, 0), up5);
      await _stored(4, from: bed4, to: up4);
      await _stored(5, from: bed5, to: up5);
      await _archive(both, received);
    });

    test('and a second run changes nothing', () async {
      await backfillOuraMovementOnce();
      final before = await _dump(skip: {'compute_freshness'});
      expect(await backfillOuraMovementOnce(), 0);
      await again();
      expect(await backfillOuraMovementOnce(), 0);
      expect(await _dump(skip: {'compute_freshness'}), before);
    });

    test('marked done, it does not read the archive again', () async {
      await backfillOuraMovementOnce();
      await _stored(5, from: bed5, to: up5);
      expect(await backfillOuraMovementOnce(), 0);
      expect(await _bars(5), isNull);
    });

    test('cut off, the next one ends where a whole one would', () async {
      await backfillOuraMovementOnce();
      final rows = await _levelRows(), five = await _payload(5);
      // As if it had stopped among the rows, with one night done.
      await again();
      final db = await LocalDb.instance;
      await db.delete('decoded_onehz',
          where: 'rec_ts > ? AND dev_movement_level IS NOT NULL AND hr IS NULL '
              'AND NOT EXISTS (SELECT 1 FROM decoded_rr r '
              'WHERE r.ts_ms = decoded_onehz.ts_ms)',
          whereArgs: [_at(4, 9)]);
      await db.update('decoded_onehz', {'dev_movement_level': null},
          where: 'rec_ts > ?', whereArgs: [_at(4, 9)]);
      await _stored(5, from: bed5, to: up5);
      expect((await _levelRows()).length, lessThan(rows.length));
      expect(await backfillOuraMovementOnce(), 1);
      expect(await _levelRows(), rows);
      expect(await _payload(5), five);
      expect(await LocalDb.computeFreshness(kOuraMovementBackfillKey), isNotNull);
    });

    test('a write that fails leaves it to be done again', () async {
      ResetGate.enter();
      try {
        await expectLater(backfillOuraMovementOnce(), throwsStateError);
      } finally {
        ResetGate.leave();
      }
      expect(await LocalDb.computeFreshness(kOuraMovementBackfillKey), isNull);
      expect(await backfillOuraMovementOnce(), 2);
    });

    test('with the steps filled in before it, or not', () async {
      await backfillOuraStepsOnce();
      await backfillOuraMovementOnce();
      final after = (await _levelRows(), await _payload(4));
      expect(after.$1, isNotEmpty);
      expect(_levels(after.$2['movement_night'] as Map), hasLength(100));
      expect(await LocalDb.computeFreshness(kOuraStepBackfillKey), isNotNull);
    });
  });

  test('days the user deleted stay empty', () async {
    await _hr(bed4 - 12 * 3600, up5);
    await _stored(4, from: bed4, to: up4);
    await _stored(5, from: bed5, to: up5);
    await _archive(both, received);
    await LocalDb.deleteDays({'2026-10-04'});
    await backfillOuraMovementOnce();
    expect(await LocalDb.dayResult('2026-10-04'), isNull);
    expect(
        (await _levelRows()).where((r) =>
            (r['rec_ts'] as int) >= _at(4, 0) && (r['rec_ts'] as int) < _at(5, 0)),
        isEmpty);
    // The night to the 5th began on the deleted day: that part is missing.
    final five = _levels(await _bars(5));
    expect(five.take(18), everyElement(isNull));
    expect(five.skip(18), isNot(contains(null)));
  });

  test("the user's own times are the window", () async {
    await _stored(4, from: bed4 + 3600, to: up4 - 1200);
    await _archive(both, received);
    await backfillOuraMovementOnce();
    final bars = await _bars(4);
    expect((bars!['start_ts'], bars['end_ts']), (bed4 + 3600, up4 - 1200));
    expect(_levels(bars), hasLength(84));
  });

  test("no night, another device's day, no level in it: left alone", () async {
    await _stored(3, from: _at(2, 22), to: _at(3, 6));
    await _stored(4);
    await _stored(5, from: bed5, to: up5, family: 'gen4');
    await _archive(both, received);
    final db = await LocalDb.instance;
    final before = await db.query('day_result');
    expect(await backfillOuraMovementOnce(), 0);
    expect(await db.query('day_result'), before);
    expect(await LocalDb.computeFreshness(kOuraMovementBackfillKey), isNotNull);
  });

  test('without the ring in use it waits', () async {
    await LocalDb.deleteCursor(kActiveWearableCursor);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '0');
    await _stored(4, from: bed4, to: up4);
    await _archive(both, received);
    expect(await backfillOuraMovementOnce(), 0);
    expect(await LocalDb.computeFreshness(kOuraMovementBackfillKey), isNull);
  });

  test('a step stored already adds nothing, a higher level does', () {
    final (add, all) = newMovementLevels(
        [(100, 1), (130, 0), (160, 3), (190, 2)],
        [(101, 1), (132, 2), (158, 1)],
        [(180, 200)]);
    expect(add, [(160, 3)]);
    expect(all, [(101, 1), (132, 2), (158, 1), (160, 3)]);
  });
}
