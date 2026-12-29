// Steps an Oura sent before Edge could read them are in the archive as transfer
// chunks. They are dated by the ring's own clock records and given to the days
// they belong to, without moving anything else of a day that has no raw left.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/compute/oura_step_backfill.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/observation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';

int _at(int day, int h, [int m = 0, int s = 0]) =>
    DateTime(2026, 10, day, h, m, s).millisecondsSinceEpoch ~/ 1000;

/// The ring counts from its last start.
final int _boot = _at(1, 0);
int _ms(int unix, [int? boot]) => (unix - (boot ?? _boot)) * 1000;

List<int> _varint(int v) {
  final out = <int>[];
  while (v >= 128) {
    out.add(v % 128 + 128);
    v ~/= 128;
  }
  return out..add(v);
}

List<int> _rec(int tag, int ms, List<int> body) {
  final t = _varint(ms);
  return [0, tag, t.length + body.length, ...t, ...body];
}

List<int> _u32(int v) =>
    [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];

/// One record an envelope, times absolute.
typedef _R = (int tag, int ms, List<int> body);
_R _clock(int unix, [int? boot]) =>
    (0x42, _ms(unix, boot), [..._u32(unix), 0, 0, 0, 0, 2]);
_R _steps(int end, int n, [int? boot]) => (0x50, _ms(end, boot), [n, 38, 38]);

/// [records] as the ring's chunks of [size] bytes, cut anywhere.
List<List<int>> _chunks(List<_R> records, {int size = 11}) {
  final bytes = [
    for (final (tag, ms, body) in records) ...[
      ...(() {
        final r = _rec(tag, ms, body);
        return [r.length & 0xff, r.length >> 8, ...r];
      })(),
    ],
  ];
  return [
    for (var i = 0; i < bytes.length; i += size)
      (() {
        final d = bytes.sublist(i, i + size > bytes.length ? bytes.length : i + size);
        return [0x2f, d.length + 1, 0x43, ...d];
      })(),
  ];
}

Future<void> _archive(List<List<int>> frames, int receivedSec) async {
  final batch = (await LocalDb.instance).batch();
  for (final f in frames) {
    batch.insert(
      LocalDb.rawArchiveTable,
      LocalDb.rawArchiveRow(
        deviceId: _ring,
        hex: [for (final b in f) b.toRadixString(16).padLeft(2, '0')].join(),
        counter: null,
        packetType: f.first,
        recTs: null,
        capturedAt: receivedSec * 1000,
        reason: 'oura_evt_0x${f.first.toRadixString(16)}',
      ),
      // One row per frame, as the sync writes them: a repeated one is dropped.
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }
  await batch.commit(noResult: true);
}

Future<void> _day(String day, {num? steps, String family = 'oura', int real = 0}) =>
    LocalDb.putDayResult(
      dayId: day,
      algoVersion: 147,
      payloadJson: jsonEncode({
        'date': day,
        'device_family': family,
        'sleep_source': 'device_bedtime',
        'scalars': {'rhr': 57.0, 'readiness': 61.0, 'steps': ?steps},
        'steps': {
          'value': steps,
          'real_measured': real,
          'by_source': {if (real > 0) 'phone': real},
        },
      }),
      windowJson: '{"onset_ms":1}',
      finalized: true,
      rhr: 57,
      readiness: 61,
      series: {'rhr': 57, 'readiness': 61, 'steps': steps?.toDouble()},
      source: 'band',
      deviceFamily: family,
      coverageDevices: _ring,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_step_backfill_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
  });
  tearDown(LocalDb.close);

  Future<int?> sum(int day) async => ouraStepSum(
      _ring, await LocalDb.observationsForDay('2026-10-0$day'));
  Future<Map> stored(int day) async => jsonDecode((await LocalDb.dayResult(
      '2026-10-0$day'))!['payload_json'] as String) as Map;
  Future<Object?> series(int day, String key) async =>
      (await (await LocalDb.instance).query('metric_series',
              where: 'date = ? AND key = ?', whereArgs: ['2026-10-0$day', key]))
          .firstOrNull?['value'];

  final twoDays = [
    _steps(_at(4, 10), 100),
    _steps(_at(4, 10, 2), 90),
    _clock(_at(4, 20)),
    _steps(_at(5, 9), 70),
    _clock(_at(5, 12)),
  ];

  test('steps come back, dated, and into days with no raw left', () async {
    await _day('2026-10-04');
    await _day('2026-10-05');
    await _archive(_chunks(twoDays), _at(5, 12));
    expect(await backfillOuraStepsOnce(), 2);
    expect((await sum(4), await sum(5)), (190, 70));

    final day = await stored(4);
    expect((day['scalars'] as Map)['steps'], 190);
    expect((day['steps'] as Map)['value'], 190);
    expect(((day['steps'] as Map)['by_source'] as Map)['wearable'], 190);
    expect(await series(4, 'steps'), 190);
    expect((await dayCells('2026-10-04'))!['steps']!['value'], 190);
  });

  test('nothing else of the day moves, its device stamp least of all', () async {
    await _day('2026-10-04');
    await _archive(_chunks(twoDays), _at(5, 12));
    await backfillOuraStepsOnce();
    final day = await stored(4);
    expect(day['scalars'], containsPair('rhr', 57));
    expect(day['scalars'], containsPair('readiness', 61));
    expect(day['sleep_source'], 'device_bedtime');
    final row = (await LocalDb.dayResult('2026-10-04'))!;
    expect((row['algo_version'], row['finalized'], row['rhr'], row['window_json']),
        (147, 1, 57, '{"onset_ms":1}'));
    expect((await series(4, 'rhr'), await series(4, 'readiness')), (57, 61));
    final stamp = (await LocalDb.metricSeriesVersions()).single;
    expect(
        (stamp['algo_version'], stamp['source'], stamp['device_family'],
            stamp['coverage_devices']),
        (147, 'band', 'oura', _ring));
  });

  test('once; and what a sync banked is not counted again', () async {
    // The same record, stamped a second off by that sync's clock.
    await LocalDb.putObservation(
        Observation(
          at: DateTime.fromMillisecondsSinceEpoch((_at(5, 9) - 59) * 1000),
          sourceKind: ObservationSource.vendor,
          key: 'steps', value: 70, unit: 'steps', attribution: 'Oura', //
        ),
        deviceId: _ring);
    await _archive(_chunks(twoDays), _at(5, 12));
    await backfillOuraStepsOnce();
    expect(await sum(5), 70);
    final rows = await LocalDb.deviceObservationValues(_ring, 'steps');
    expect(rows, hasLength(3));

    // A pass that did not get to mark itself done.
    await (await LocalDb.instance).delete('compute_freshness',
        where: 'key = ?', whereArgs: [kOuraStepBackfillKey]);
    await backfillOuraStepsOnce();
    expect(await LocalDb.deviceObservationValues(_ring, 'steps'), rows);
  });

  test('a day the user deleted stays deleted', () async {
    await _day('2026-10-04');
    await LocalDb.deleteDays({'2026-10-04'});
    await _archive(_chunks(twoDays), _at(5, 12));
    await backfillOuraStepsOnce();
    expect((await sum(4), await sum(5)), (null, 70));
    expect(await LocalDb.dayResult('2026-10-04'), isNull);
  });

  test('the larger count wins; another device\'s day is left alone', () async {
    await _day('2026-10-04', steps: 4000, real: 4000);
    await _day('2026-10-05', family: 'gen4');
    await _archive(_chunks(twoDays), _at(5, 12));
    expect(await backfillOuraStepsOnce(), 0);
    expect(((await stored(4))['scalars'] as Map)['steps'], 4000);
    expect(((await stored(5))['scalars'] as Map).containsKey('steps'), isFalse);
  });

  test('a restart of the ring: each side by its own clock', () async {
    final boot = _at(5, 0);
    await _archive(
        _chunks([
          _steps(_at(4, 10), 100),
          _clock(_at(4, 20)),
          (0x41, 0, [1, 0x30, 0, 0, 0x02, 0]),
          _steps(_at(5, 9), 70, boot),
          _clock(_at(5, 12), boot),
        ]),
        _at(5, 12));
    await backfillOuraStepsOnce();
    expect((await sum(4), await sum(5)), (100, 70));
  });

  test('no clock record: no date, so no steps', () async {
    await _archive(_chunks([_steps(_at(4, 10), 100)]), _at(5, 12));
    await backfillOuraStepsOnce();
    expect(await LocalDb.deviceObservationValues(_ring, 'steps'), isEmpty);
  });

  group('a transfer that broke off', () {
    test('and was asked for again: the chunks it shares are there once',
        () async {
      final whole = _chunks(twoDays);
      await _archive(whole.sublist(0, 4), _at(4, 20));
      await _archive(whole, _at(5, 12));
      await backfillOuraStepsOnce();
      expect((await sum(4), await sum(5)), (190, 70));
    });

    test('and one cut differently after it', () async {
      final broken = _chunks([_steps(_at(4, 8), 40), _clock(_at(4, 9))]);
      await _archive(broken.sublist(0, broken.length - 1), _at(4, 9));
      await _archive(_chunks(twoDays, size: 17), _at(5, 12));
      await backfillOuraStepsOnce();
      expect(await sum(5), 70);
      expect(await sum(4), 230);
    });

    test('its first chunks missing: the place is found again', () async {
      // More records than the ones cut into, as a sync usually holds.
      final many = [
        for (var m = 0; m < 20; m++) _steps(_at(5, 6, 2 * m), 60),
        _clock(_at(5, 12)),
      ];
      await _archive(_chunks(many).sublist(2), _at(5, 12));
      await backfillOuraStepsOnce();
      expect(await sum(5), inInclusiveRange(17 * 60, 20 * 60));
    });
  });

  test('a long transfer is read off the main isolate, the same', () async {
    final many = [
      for (var m = 0; m < 4000; m++)
        (0x47, _ms(_at(4, 0)) + m * 1000, List.filled(8, m % 256)),
      ...twoDays,
    ];
    await _archive(_chunks(many, size: 230), _at(5, 12));
    await backfillOuraStepsOnce();
    expect((await sum(4), await sum(5)), (190, 70));
  });

  test('the older download, a record a frame', () async {
    List<int> frame(_R r) =>
        [r.$1, r.$3.length + 4, ..._u32(r.$2 ~/ 100), ...r.$3];
    await _archive([for (final r in twoDays) frame(r)], _at(5, 12));
    await backfillOuraStepsOnce();
    expect((await sum(4), await sum(5)), (190, 70));
  });

  test('without the ring in use it waits', () async {
    await LocalDb.deleteCursor(kActiveWearableCursor);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '0');
    await _archive(_chunks(twoDays), _at(5, 12));
    expect(await backfillOuraStepsOnce(), 0);
    expect(await LocalDb.computeFreshness(kOuraStepBackfillKey), isNull);
  });

  test('a count that is no more than the stored one changes nothing', () {
    final day = <String, dynamic>{
      'scalars': <String, dynamic>{'steps': 190.0},
    };
    expect(DerivationEngine.putWearableSteps(day, 190), isFalse);
    expect(day.containsKey('steps'), isFalse);
  });
}
