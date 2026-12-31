// The estimate of the time asleep for nights an Oura sent before Edge could read its
// movement during sleep: out of the archive, once, beside the raw rows where those are
// still there and into the stored result of every night whose time in bed stands.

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
import 'package:openstrap_edge/compute/oura_sleep_estimate_backfill.dart';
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

/// The records of movement during sleep over `[from, to]`: the highest change of angle
/// by the second its 30 s end, none where [deg] is null.
List<_R> _turns(int from, int to, int? Function(int endSec) deg) => [
      for (var t = from + 30; t <= to; t += 30)
        if (deg(t) case final d?)
          (0x72, _ms(t), [0, 0, 0, d, 0, 0, 0x10, 0, 0x20, 0, 0, 0]),
    ];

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
        {int? from,
        int? to,
        String family = 'oura',
        String source = kDeviceBedtimeNightSource,
        Map? estimate}) =>
    LocalDb.putDayResult(
      dayId: '2026-10-0$day',
      algoVersion: 151,
      payloadJson: jsonEncode({
        'date': '2026-10-0$day',
        'device_family': family,
        'sleep_source': source,
        'sleep': {
          'window': {
            'value': from == null
                ? '—'
                : {'onset_ms': from * 1000, 'offset_ms': to! * 1000},
          },
        },
        'scalars': {'rhr': 57.0, 'readiness': 61.0},
        'sleep_estimate': ?estimate,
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

Future<List<Map<String, Object?>>> _angleRows() async =>
    (await LocalDb.instance).query('decoded_onehz',
        columns: ['rec_ts', 'dev_max_angle_deg'],
        where: 'dev_max_angle_deg IS NOT NULL',
        orderBy: 'rec_ts');

Future<Map> _payload(int day) async => jsonDecode((await LocalDb.dayResult(
    '2026-10-0$day'))!['payload_json'] as String) as Map;
Future<Map?> _estimate(int day) async =>
    (await _payload(day))['sleep_estimate'] as Map?;

/// Minutes asleep, awake and unknown, and the awake stretches.
(num, num, num) _min(Map? e) => (
      (e!['asleep_sec'] as int) / 60,
      (e['awake_sec'] as int) / 60,
      (e['unknown_sec'] as int) / 60,
    );
List<(int, int)> _awake(Map? e) => [
      for (final s in e!['awake_stretches'] as List)
        (s['start_ts'] as int, s['end_ts'] as int),
    ];

/// Both passes, in the order a derive runs them.
Future<int> _fill() async {
  await backfillOuraMovementOnce();
  return backfillOuraSleepEstimateOnce();
}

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

  // Two nights, to the 4th and to the 5th. In each its wearer is up for the first 20
  // min and tosses for 10 from 3:00 on.
  final bed4 = _at(3, 22), up4 = _at(4, 6, 11);
  final bed5 = _at(4, 22, 43), up5 = _at(5, 6, 7);
  bool up(int t) =>
      t > bed4 && t <= bed4 + 1200 || t > bed5 && t <= bed5 + 1200 ||
      t > _at(4, 3) && t <= _at(4, 3, 10) || t > _at(5, 3) && t <= _at(5, 3, 10);
  int level(int t) => up(t) ? 2 : 0;
  int? angle(int t) => up(t) ? 50 : 1;
  const four = (461.0, 30.0, 0.0), five = (414.0, 30.0, 0.0);
  final awake4 = [(bed4, bed4 + 1200), (_at(4, 3), _at(4, 3, 10))];
  final awake5 = [(bed5, bed5 + 1200), (_at(5, 3), _at(5, 3, 10))];
  List<_R> records({int? Function(int)? deg}) => [
        ..._night(bed4 - 3600, _at(4, 12), level),
        ..._turns(bed4 - 600, up4 + 600, deg ?? angle),
        _clock(_at(4, 12)),
        ..._night(_at(4, 12), up5 + 1800, level),
        ..._turns(bed5 - 600, up5 + 600, deg ?? angle),
        _clock(up5 + 1800),
      ];
  final received = up5 + 1860;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_sleep_estimate_backfill_test.db';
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
      whereArgs: [kOuraSleepEstimateBackfillKey]);
  Future<Object?> marker() =>
      LocalDb.computeFreshness(kOuraSleepEstimateBackfillKey);

  group('raw rows gone', () {
    test('the stored night gets its estimate, and nothing else moves', () async {
      await _stored(4, from: bed4, to: up4);
      await _stored(5, from: bed5, to: up5);
      await _archive(records(), received);
      await backfillOuraMovementOnce();
      final before = await _dump(skip: {'day_result'});
      final rows = await (await LocalDb.instance).query('day_result');

      expect(await backfillOuraSleepEstimateOnce(), 2);
      final e = await _estimate(4);
      expect((_min(e), _min(await _estimate(5))), (four, five));
      expect(_awake(e), awake4);
      expect(_awake(await _estimate(5)), awake5);
      expect((e!['method'], e['start_ts'], e['end_ts'], e['in_bed_sec']),
          (kOuraSleepEstimateMethod, bed4, up4, up4 - bed4));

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
              ..remove('sleep_estimate')),
            was['payload_json']);
      }
    });

    test('only for a time in bed that stands', () async {
      await _archive(records(), received);
      for (final (source, want) in [
        (kDeviceBedtimeNightSource, 2), ('manual', 2), ('confirmed', 2),
        (kDeviceRestNightSource, 0), ('auto_fallback', 0), ('vendor_staged', 0),
        ('rejected', 0), //
      ]) {
        await _stored(4, from: bed4, to: up4, source: source);
        await _stored(5, from: bed5, to: up5, source: source);
        await again();
        expect(await _fill(), want, reason: source);
        expect(await _estimate(4), want == 0 ? isNull : isNotNull, reason: source);
      }
    });

    test("the user's own times are the window", () async {
      await _stored(4, from: bed4 + 3600, to: up4 - 1200, source: 'manual');
      await _archive(records(), received);
      await _fill();
      final e = await _estimate(4);
      expect((e!['start_ts'], e['end_ts']), (bed4 + 3600, up4 - 1200));
      expect(_min(e), (401, 10, 0));
      expect(_awake(e), [awake4.last]);
    });

    test('too much missing in the archive is no estimate', () async {
      await _stored(4, from: bed4, to: up4);
      final a = bed4 + 7200;
      await _archive([
        for (final r in records())
          if (r.$1 == 0x42 || r.$2 <= _ms(a) || r.$2 > _ms(a + 3600)) r,
      ], received);
      expect(await _fill(), 0);
      expect(await _estimate(4), isNull);
      expect(await marker(), isNotNull);
    });
  });

  test('beside the rows, none below the prune, and no reading', () async {
    await _stored(4, from: bed4, to: up4);
    await _hr(_at(5, 0), up5 - 1800);
    await LocalDb.setCursor(LocalDb.kDecodedPrunedBeforeCursor, '${_at(5, 0)}');
    await _archive(records(), received);
    await backfillOuraMovementOnce();
    final days = await ouraRecTsMaxByDay(_ring);
    final newest = await LocalDb.newestReadingSec(_ring);
    final readings = (await _dump())['decoded_rr'];
    expect(await backfillOuraSleepEstimateOnce(), 1);
    final rows = await _angleRows();
    expect((rows.first['rec_ts'], rows.last['rec_ts']), (_at(5, 0), up5 + 600));
    expect(await ouraRecTsMaxByDay(_ring), days);
    expect(await LocalDb.newestReadingSec(_ring), newest);
    expect((await _dump())['decoded_rr'], readings);
    expect(await LocalDb.getCursorInt(LocalDb.kDecodedPrunedBeforeCursor),
        _at(5, 0));
    expect(_min(await _estimate(4)), four);
  });

  group('raw rows still there', () {
    setUp(() async {
      await _hr(bed4 - 12 * 3600, up5);
      await LocalDb.putVendorSleepEpochs(
          [VendorEpoch(bed4, up4, 'light'), VendorEpoch(bed5, up5, 'light')],
          deviceId: _ring, source: kDeviceBedtimeNightSource);
    });

    Future<void> derive() => DerivationEngine()
        .runDays(_profile, {'2026-10-04', '2026-10-05'}, force: true);
    Future<String> rest() async => jsonEncode([
          for (final d in [4, 5]) (await _payload(d))..remove('sleep_estimate'),
          await (await LocalDb.instance)
              .query('metric_series', orderBy: 'date, key'),
        ]);

    test('what a derive gives, at once and when derived again', () async {
      await _archive(records(), received);
      await backfillOuraMovementOnce();
      // Twice: a day's evening is told from the next night only once that is stored.
      await derive();
      await derive();
      expect(await _estimate(4), isNull);
      final before = await rest();
      expect(await backfillOuraSleepEstimateOnce(), 2);
      final e = (await _estimate(4), await _estimate(5));
      expect((_min(e.$1), _awake(e.$1)).toString(), (four, awake4).toString());
      expect((_min(e.$2), _awake(e.$2)).toString(), (five, awake5).toString());
      expect(await rest(), before);
      await derive();
      expect(await _estimate(4), e.$1);
      expect(jsonEncode(await _estimate(5)), jsonEncode(e.$2), reason: 'its shape');
      expect(await rest(), before);
    });

    test('derived first or last, the estimate is there and stays', () async {
      await _archive(records(), received);
      // As the app was left: an older version's results.
      await _stored(4, from: bed4, to: up4);
      await _stored(5, from: bed5, to: up5);
      expect(await _fill(), 2);
      await derive();
      expect((await LocalDb.dayResult('2026-10-04'))!['algo_version'], kAlgoVersion);
      expect((_min(await _estimate(4)), _min(await _estimate(5))), (four, five));
    });

    test('the oldest kept day, its evening pruned, keeps it', () async {
      await _archive(records(), received);
      await _stored(4, from: bed4, to: up4);
      await _stored(5, from: bed5, to: up5);
      await LocalDb.pruneDecodedBeforeRecTs(_at(4, 0));
      await LocalDb.setCursor(
          LocalDb.kDecodedPrunedBeforeCursor, '${_at(4, 0)}');
      await derive();
      expect(await _fill(), 2);
      await derive();
      expect((_min(await _estimate(4)), _min(await _estimate(5))), (four, five));
      expect((await _angleRows()).first['rec_ts'], _at(4, 0));
    });

    test('a night with part of its angles is completed', () async {
      // As if the update had come half an hour into the night to the 5th: a turn 5 min
      // before it that the levels do not know is only in the archive, and the estimate
      // cannot tell.
      final turn = bed5 + 1500;
      int deg(int t) => t == turn || up(t) ? 50 : 1;
      await _archive(records(deg: deg), received);
      await backfillOuraMovementOnce();
      await LocalDb.commitSyncBatch(const [], const [],
          deviceId: _ring,
          deviceFamily: 'oura',
          neutrals: [
            for (var t = bed5 + 1830; t <= up5; t += 30)
              NeutralSample(
                  anchor: TimeAnchor.measured,
                  tsEpoch: t + 1,
                  maxAngleDeg: deg(t).toDouble()),
          ]);
      await derive();
      expect(_min(await _estimate(5)), five);
      expect(await backfillOuraSleepEstimateOnce(), 2);
      final e = await _estimate(5);
      // Quiet for less than 5 minutes before the turn: awake up to it.
      expect(_min(e), (409, 35, 0));
      expect(_awake(e), [(bed5, turn), awake5.last]);
      await derive();
      expect(await _estimate(5), e);
      // Each step is there once: the synced ones, 1 s off, are not doubled.
      expect(await _angleRows(),
          hasLength((up4 - bed4 + up5 - bed5 + 2400) ~/ 30));
    });

    test('a pass of the engine does both, once', () async {
      await _archive(records(), received);
      await _stored(4, from: bed4, to: up4);
      await DerivationEngine().run(_profile, heavy: true);
      expect(await LocalDb.computeFreshness(kOuraMovementBackfillKey), isNotNull);
      expect(await marker(), isNotNull);
      expect((_min(await _estimate(4)), _min(await _estimate(5))), (four, five));
    });
  });

  group('once', () {
    setUp(() async {
      await _hr(_at(4, 0), up5);
      await _stored(4, from: bed4, to: up4);
      await _stored(5, from: bed5, to: up5);
      await _archive(records(), received);
    });

    test('after the levels, and not before them', () async {
      expect(await backfillOuraSleepEstimateOnce(), 0);
      expect(await marker(), isNull);
      expect(await _angleRows(), isEmpty);
      expect(await _fill(), 2);
      expect(await marker(), isNotNull);
    });

    test('and a second run changes nothing', () async {
      await _fill();
      final before = await _dump(skip: {'compute_freshness'});
      expect(await backfillOuraSleepEstimateOnce(), 0);
      await again();
      expect(await backfillOuraSleepEstimateOnce(), 0);
      expect(await _dump(skip: {'compute_freshness'}), before);
    });

    test('marked done, it does not read the archive again', () async {
      await _fill();
      await _stored(5, from: bed5, to: up5);
      expect(await backfillOuraSleepEstimateOnce(), 0);
      expect(await _estimate(5), isNull);
    });

    test('cut off, the next one ends where a whole one would', () async {
      await _fill();
      final rows = await _angleRows(), done = await _payload(5);
      // As if it had stopped among the rows, with one night done.
      await again();
      await (await LocalDb.instance).update(
          'decoded_onehz', {'dev_max_angle_deg': null},
          where: 'rec_ts > ?', whereArgs: [_at(4, 9)]);
      await _stored(5, from: bed5, to: up5);
      expect((await _angleRows()).length, lessThan(rows.length));
      expect(await backfillOuraSleepEstimateOnce(), 1);
      expect(await _angleRows(), rows);
      expect((await _payload(5))['sleep_estimate'], done['sleep_estimate']);
      expect(await marker(), isNotNull);
    });

    test('a write that fails leaves it to be done again', () async {
      await backfillOuraMovementOnce();
      ResetGate.enter();
      try {
        await expectLater(backfillOuraSleepEstimateOnce(), throwsStateError);
      } finally {
        ResetGate.leave();
      }
      expect(await marker(), isNull);
      expect(await backfillOuraSleepEstimateOnce(), 2);
    });
  });

  test('days the user deleted stay empty', () async {
    await _hr(bed4 - 12 * 3600, up5);
    await _stored(4, from: bed4, to: up4);
    await _stored(5, from: bed5, to: up5);
    await _archive(records(), received);
    await LocalDb.deleteDays({'2026-10-04'});
    await _fill();
    expect(await LocalDb.dayResult('2026-10-04'), isNull);
    expect(
        (await _angleRows()).where((r) =>
            (r['rec_ts'] as int) >= _at(4, 0) && (r['rec_ts'] as int) < _at(5, 0)),
        isEmpty);
    // The night to the 5th began on the deleted day: too much of it is unknown.
    expect(await _estimate(5), isNull);
  });

  test("no night, another device's day: left alone", () async {
    await _stored(4);
    await _stored(5, from: bed5, to: up5, family: 'garmin');
    await _archive(records(), received);
    await backfillOuraMovementOnce();
    final db = await LocalDb.instance;
    final before = await db.query('day_result');
    expect(await backfillOuraSleepEstimateOnce(), 0);
    expect(await db.query('day_result'), before);
    expect(await marker(), isNotNull);
  });

  test('without the ring in use it waits', () async {
    await _stored(4, from: bed4, to: up4);
    await _archive(records(), received);
    await backfillOuraMovementOnce();
    await LocalDb.deleteCursor(kActiveWearableCursor);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '0');
    expect(await backfillOuraSleepEstimateOnce(), 0);
    expect(await marker(), isNull);
  });

  test('an estimate that is there: complete stays, a thinner one goes', () {
    final levels = [for (var t = bed4 + 30; t <= up4; t += 30) (t, level(t))];
    final angles = [
      for (var t = bed4 + 30; t <= up4; t += 30) (t, angle(t)!.toDouble()),
    ];
    final whole = ouraSleepEstimateOf(levels, angles, bed4, up4)!;
    String day(Map? had) => jsonEncode({
          'device_family': 'oura',
          'sleep_source': kDeviceBedtimeNightSource,
          'sleep': {
            'window': {
              'value': {'onset_ms': bed4 * 1000, 'offset_ms': up4 * 1000},
            },
          },
          'sleep_estimate': ?had,
        });
    Object? given(Map had, int? rowsFrom) => switch (
            withSleepEstimate(day(had), levels, angles, rowsFrom)) {
          final String s => (jsonDecode(s) as Map)['sleep_estimate'],
          null => null,
        };
    expect(given(whole, null), isNull);
    expect(given(whole, bed4), isNull);
    // Another count with nothing unknown: a night whose rows are gone keeps it, one
    // that is derived again gets what the derive would give.
    final other = {...whole, 'asleep_sec': 60};
    expect(given(other, null), isNull);
    expect(given(other, bed4 + 1), isNull);
    expect(given(other, bed4), jsonDecode(jsonEncode(whole)));
    // Unknown time, no stretches, or another window: filled in.
    for (final had in [
      {...whole, 'unknown_sec': 300},
      {...whole}..remove('awake_stretches'),
      {...whole, 'start_ts': bed4 + 60},
    ]) {
      expect(given(had, null), jsonDecode(jsonEncode(whole)));
    }
    // One that knows more than the archive stays.
    expect(
        withSleepEstimate(
            day({...whole, 'unknown_sec': 30}),
            levels.sublist(0, levels.length - 10),
            angles.sublist(0, angles.length - 10),
            null),
        isNull);
  });
}
