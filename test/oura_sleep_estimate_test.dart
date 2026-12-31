// How long its wearer was asleep, estimated from an Oura Ring 5's own movement levels
// (its 0x6b records) and changes of angle (0x72): there for a time in bed that stands,
// shown on Sleep, and read by nothing else.

@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/adapter.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show TimeAnchor;
import 'package:openstrap_edge/ble/oura_link.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/vendor_sleep.dart';
import 'package:openstrap_edge/data/csv_export.dart' show heartRateCsvFromPayloads;
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/data/substrate_archive.dart';
import 'package:openstrap_edge/data/substrate_archive_codec.dart';
import 'package:openstrap_edge/sync/wearable_sync.dart' show wearableSyncedCursor;
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';
const _day = '2026-10-04';
const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');
const _key = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];

int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
// 463 minutes, so 926 steps of 30 s.
final int _bed = _sec(DateTime(2026, 10, 3, 22, 33));
final int _up = _sec(DateTime(2026, 10, 4, 6, 16));
final int _now = _up + 4 * 3600;

int _ds(int unix) => (unix - _sec(DateTime(2026, 9, 20))) * 10;
List<int> _u32(int v) =>
    [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];
List<int> _frame(int tag, List<int> payload) =>
    [tag, payload.length, ...payload];
List<int> _event(int tag, int unix, List<int> body) =>
    _frame(tag, [..._u32(_ds(unix)), ...body]);

/// The clock record; [late] stamps everything it dates that many seconds later.
List<int> _clock(int unix, {int late = 0}) =>
    _event(kOuraEvtTimeSync, unix, [..._u32(unix + late), 0, 0, 0, 0, 2]);

/// A movement record of up to 52 [levels], the last one ending at [end].
List<int> _move(int end, List<int> levels) {
  final body = [((levels.length - 1) % 4) << 4];
  for (var i = 0; i < levels.length; i += 4) {
    var b = 0;
    for (var k = 0; k < 4; k++) {
      b = b << 2 | (i + k < levels.length ? levels[i + k] : 0);
    }
    body.add(b);
  }
  return _event(kOuraEvtMovementTimeline, end, body);
}

/// A record of movement during sleep: [deg] the highest change of angle in the 30 s
/// that end at [end].
List<int> _turn(int end, double deg) {
  final v = [deg ~/ 1, ((deg % 1) * 255).round()];
  return _event(kOuraEvtSleepMovement, end,
      [0, 0, v[1], v[0], 0, 0, 0x10, 0, 0x20, 0, 0, 0]);
}

/// [_turn] for every 30 s of `[from, to]`, none where [deg] is null.
List<List<int>> _turns(int from, int to, double? Function(int endSec) deg) => [
      for (var t = from + 30; t <= to; t += 30)
        if (deg(t) case final d?) _turn(t, d),
    ];

/// The records a ring writes over `[from, to]`, levels by the second they end.
List<List<int>> _night(int from, int to, int Function(int endSec) level) {
  final out = <List<int>>[];
  var levels = <int>[];
  for (var t = from + 30; t <= to; t += 30) {
    levels.add(level(t));
    if (levels.length == 52 || t + 30 > to) {
      out.add(_move(t, levels));
      levels = [];
    }
  }
  return out;
}

Future<void> _sync(List<List<int>> events, {int late = 0}) {
  final all = [_clock(_now - 60, late: late), ...events];
  var served = false;
  return OuraLink.instance.ingestForTest(_ring, _key, (_, w) {
    if (w[0] == 0x2f && w[2] == 0x2b) {
      return [_frame(0x2f, [0x2c, ...List.filled(15, 7)])];
    }
    if (w[0] == 0x2f && w[2] == 0x2d) return [_frame(0x2f, [0x2e, 0])];
    if (w[0] != 0x10) return const [];
    final batch = served ? const <List<int>>[] : all;
    served = true;
    return [...batch, _frame(0x11, [batch.length, 0, 0, 0, 0, 0])];
  }, nowSeconds: () => _now);
}

/// The ring's own heart rate every 5 min over [from, to) and its beats, six to a
/// record, as a sync stores them; without [own], the beats alone, as by day.
Future<void> _hr(int from, int to, {bool own = true}) => LocalDb.commitSyncBatch(const [], const [],
        deviceId: _ring,
        deviceFamily: 'oura',
        neutrals: [
          for (var t = from, i = 0; own && t < to; t += 300, i++)
            NeutralSample(
                anchor: TimeAnchor.measured, tsEpoch: t, hr: 54 + i % 3),
          for (var ms = from * 1000, i = 0; ms < to * 1000; ms += 6420, i++)
            NeutralSample(
              anchor: TimeAnchor.measured,
              tsEpoch: ms ~/ 1000,
              rrMs: [for (var k = 0; k < 6; k++) 1070 + 25 * ((i + k) * 7 % 5 - 2)],
              beatTsMs: [for (var k = 0; k < 6; k++) ms - (5 - k) * 1070],
            ),
        ]);

Future<List<(int, double)>> _stored() async => [
      for (final r in await (await LocalDb.instance).query('decoded_onehz',
          where: 'dev_max_angle_deg IS NOT NULL', orderBy: 'device_id, rec_ts'))
        (r['rec_ts'] as int, (r['dev_max_angle_deg'] as num).toDouble()),
    ];

Future<Map> _derive([String day = _day]) async {
  await DerivationEngine().runDays(_profile, {day}, force: true);
  return jsonDecode((await LocalDb.dayResult(day))!['payload_json'] as String)
      as Map;
}

/// Steps asleep, awake and unknown of a derived day's estimate, or null.
(int, int, int)? _steps(Map day) {
  final e = day['sleep_estimate'];
  if (e is! Map) return null;
  int n(String k) => (e['${k}_sec'] as int) ~/ 30;
  return (n('asleep'), n('awake'), n('unknown'));
}

/// The stretches a derived day's estimate presumes awake.
List<(int, int)> _awake(Map day) => [
      for (final s in (day['sleep_estimate'] as Map)['awake_stretches'] as List)
        (s['start_ts'] as int, s['end_ts'] as int),
    ];

Future<void> _open(String name) async {
  await LocalDb.close();
  LocalDb.dbName = name;
  await databaseFactory
      .deleteDatabase(p.join(await databaseFactory.getDatabasesPath(), name));
}

class _Paths extends PathProviderPlatform {
  _Paths(this.dir);
  final String dir;
  @override
  Future<String?> getTemporaryPath() async => dir;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await _open('oura_sleep_estimate_test.db');
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
    await LocalDb.setCursor(wearableSyncedCursor('oura'), '$_now');
  });
  tearDown(LocalDb.close);

  final n = (_up - _bed) ~/ 30;
  // Reads for 20 min, turns over at 0:30 and 0:33, tosses from 5:00 to 5:10.
  final half = _sec(DateTime(2026, 10, 4, 0, 30));
  final five = _sec(DateTime(2026, 10, 4, 5));
  int level(int t) =>
      t <= _bed + 1200 || t > five && t <= five + 600 ? 1 : 0;
  double angle(int t) =>
      t == half || t == half + 180 || t > five && t <= five + 600 ? 40 : .2;
  // 40 steps of reading, 7 from the first turn to the second, 20 of tossing.
  final want = (n - 67, 67, 0);
  // The turns are 3 minutes apart: too short for a stretch of their own.
  final awake = [(_bed, _bed + 1200), (five, five + 600)];
  List<List<int>> night() =>
      [..._night(_bed, _up, level), ..._turns(_bed, _up, angle)];

  /// The night's heart rate, and the time in bed the ring reports with it.
  Future<void> bed({bool report = true}) async {
    await _hr(_bed, _up);
    if (!report) return;
    await LocalDb.putVendorSleepEpochs([VendorEpoch(_bed, _up, 'light')],
        deviceId: _ring, source: kDeviceBedtimeNightSource);
  }

  group('stored', () {
    test('a row per record, at the second it ended; twice read, once stored',
        () async {
      final r = [_turn(_bed + 30, .2), _turn(_bed + 60, 40.4)];
      await _sync(r);
      final once = await _stored();
      expect([for (final (t, _) in once) t], [_bed + 30, _bed + 60]);
      expect(once.last.$2, closeTo(40.4, .003));
      await _sync(r);
      expect(await _stored(), once);
    });

    test('a record that is not understood stores nothing', () async {
      await _sync([_event(kOuraEvtSleepMovement, _bed + 60, [1, 2, 3])]);
      expect(await _stored(), isEmpty);
    });
  });

  group('the night', () {
    test('is estimated across midnight, reading at the start awake', () async {
      await bed();
      await _sync(night());
      final day = await _derive();
      expect(_steps(day), want);
      final e = day['sleep_estimate'] as Map;
      expect((e['method'], e['start_ts'], e['end_ts'], e['in_bed_sec']),
          (kOuraSleepEstimateMethod, _bed, _up, _up - _bed));
      expect(e['efficiency_pct'], closeTo(100 * want.$1 / n, 1e-9));
      expect(_awake(day), awake);
    });

    test('gives an awake stretch from five minutes on, also over midnight',
        () async {
      await bed();
      final twelve = _sec(DateTime(2026, 10, 4));
      final two = _sec(DateTime(2026, 10, 4, 2));
      bool tosses(int t) =>
          t > twelve - 420 && t <= twelve + 480 || // 15 min
          t > two && t <= two + 270 || // 4.5 min
          t > five && t <= five + 300 || // 5 min
          t > _up - 720; // to the end
      await _sync([
        ..._night(_bed, _up, (t) => tosses(t) ? 2 : 0),
        ..._turns(_bed, _up, (t) => tosses(t) ? 50 : .2),
      ]);
      final day = await _derive();
      expect(_awake(day), [
        (twelve - 420, twelve + 480), (five, five + 300), (_up - 720, _up), //
      ]);
      expect(_steps(day), (n - 73, 73, 0));
    });

    test('ends an awake stretch where nothing was recorded', () async {
      await bed();
      final a = _bed + 7200;
      // 6 minutes awake, 5 unknown, 4 awake.
      int? moves(int t) => t <= a || t > a + 900
          ? 0
          : (t > a + 360 && t <= a + 660 ? null : 2);
      await _sync([
        ..._night(_bed, a + 360, (t) => moves(t)!),
        ..._night(a + 660, _up, (t) => moves(t)!),
        ..._turns(_bed, _up, (t) => switch (moves(t)) {
              null => null, 0 => .2, _ => 50, //
            }),
      ]);
      final day = await _derive();
      expect(_awake(day), [(a, a + 360)]);
      expect(_steps(day), (n - 30, 20, 10));
    });

    test('without an angle goes by the level', () async {
      await bed();
      final quiet = (_bed + 7200, _bed + 7800);
      bool gone(int t) =>
          t > quiet.$1 && t <= quiet.$2 || t > five && t <= five + 600;
      await _sync([
        ..._night(_bed, _up, level),
        ..._turns(_bed, _up, (t) => gone(t) ? null : angle(t)),
      ]);
      expect(_steps(await _derive()), want);
    });

    test('with neither is unknown, and too much of that is no estimate', () async {
      await bed();
      Future<(int, int, int)?> without(int steps) async {
        final a = _bed + 7200, b = a + steps * 30;
        final db = await LocalDb.instance;
        await db.delete('decoded_onehz',
            where: 'hr IS NULL AND (dev_max_angle_deg IS NOT NULL '
                'OR dev_movement_level IS NOT NULL)');
        await db.update('decoded_onehz',
            {'dev_max_angle_deg': null, 'dev_movement_level': null});
        await _sync([
          ..._night(_bed, a, level),
          ..._night(b, _up, level),
          ..._turns(_bed, _up, (t) => t > a && t <= b ? null : angle(t)),
        ]);
        return _steps(await _derive());
      }

      expect(await without(40), (want.$1 - 40, want.$2, 40));
      expect(await without(60), isNull);
    });

    test('synced before the angles were stored has none', () async {
      await bed();
      await _sync(_night(_bed, _up, level));
      expect(await _derive(), isNot(contains('sleep_estimate')));
    });

    test('read twice, the second time 2 s off, stays the same', () async {
      await bed();
      await _sync(night());
      final once = await _derive();
      await _sync(night(), late: 2);
      expect((await _stored()).length, greaterThan(1800), reason: 'both copies');
      expect((await _derive())['sleep_estimate'], once['sleep_estimate']);
    });

    test("the user's own times are what it divides", () async {
      await bed();
      await _sync(night());
      await LocalDb.putSleepOverride(
          dayId: _day, onsetTs: _bed + 3600, offsetTs: _up, source: 'manual');
      final day = await _derive();
      expect((day['sleep_estimate'] as Map)['start_ts'], _bed + 3600);
      expect(_awake(day), [awake.last]);
      expect(_steps(day), (n - 120 - 27, 27, 0));
      await LocalDb.putSleepOverride(
          dayId: _day, onsetTs: 0, offsetTs: 0, source: 'rejected');
      expect(await _derive(), isNot(contains('sleep_estimate')));
    });

    test('a preliminary night has none until the ring reports it', () async {
      // Worn through the afternoon without a heart rate of its own: its own at
      // night then means rest.
      await _hr(_bed - 8 * 3600, _bed - 1800, own: false);
      await _hr(_up + 1800, _now, own: false);
      await bed(report: false);
      await _sync(night());
      final first = await _derive();
      expect(first['sleep_source'], kDeviceRestNightSource);
      expect(first, contains('movement_night'));
      expect(first, isNot(contains('sleep_estimate')));
      await LocalDb.putVendorSleepEpochs([VendorEpoch(_bed, _up, 'light')],
          deviceId: _ring, source: kDeviceBedtimeNightSource);
      expect(_steps(await _derive()), want);
    });
  });

  test('nothing else of the day moves, stored or served', () async {
    await _hr(_bed - 8 * 3600, _bed - 1800, own: false);
    await bed();
    await _sync(_night(_bed, _up, level));
    final db = await LocalDb.instance;
    final repo = LocalRepositoryImpl(getProfileMap: () => const {});
    Future<String> all() async {
      final day = await _derive()
        ..remove('sleep_estimate');
      final screen = await repo.getDaySleepV2(_day)
        ..remove('sleep_estimate');
      return jsonEncode([
        day,
        screen,
        await db.query('metric_series', orderBy: 'date, key'),
        await db.query('metric_method', orderBy: 'date, key'),
        await db.query('device_coverage', orderBy: 'device_id, signal, start_ts'),
        // What the coach may read, every view of it.
        for (final v in await db.query('sqlite_master',
            columns: ['name'],
            where: "type = 'view' AND name GLOB 'v_*'",
            orderBy: 'name'))
          [
            v['name'],
            for (final r in await db.query('${v['name']}'))
              '${{...r}..remove('updated_at')}',
          ]
            ..sort((a, b) => '$a'.compareTo('$b')),
        // What the exports read off a stored day.
        heartRateCsvFromPayloads(
            [((await LocalDb.dayResult(_day))!['payload_json'], null)]),
        await LocalDb.newestReadingSec(_ring),
        await ouraEdgeSec(_ring),
        '${await ouraRests(_ring, _bed - 6 * 3600, _now)}',
      ]);
    }

    await all();
    final before = await all();
    // On through the morning, where it reads no heart rate.
    await _sync(_turns(_bed, _now - 600, angle));
    final day = await _derive();
    expect(_steps(day), want);
    expect(_awake(day), awake);
    expect(await all(), before);

    final served = await repo.getDaySleepV2(_day);
    expect(served['sleep_estimate'], day['sleep_estimate']);
    expect((served['in_bed_only'], served['duration_min'], served['efficiency'],
        served['total_asleep_min']), (true, null, null, null));
    expect(served['hypnogram'], isEmpty);
    for (final k in ['tst_min', 'efficiency', 'longest_sleep_min', 'sol_min',
      'light_min', 'deep_min', 'rem_min']) {
      expect((day['scalars'] as Map)[k], isNull, reason: k);
    }
    // What Home and the widget read.
    final today = await repo.getToday();
    expect(jsonEncode(today), isNot(contains('estimate')));
    expect(jsonEncode(today), isNot(contains('awake_stretches')));
  });

  test('only Sleep reads it: no other file of the app names it', () {
    List<String> naming(Pattern what) => [
          for (final f in Directory('lib').listSync(recursive: true))
            if (f is File && f.path.endsWith('.dart'))
              if (f.readAsStringSync().contains(what))
                f.path.replaceAll(r'\', '/'),
        ]..sort();
    expect(naming('sleep_estimate'), [
      'lib/compute/derivation_engine.dart', // stores it
      'lib/compute/oura_sleep_estimate_backfill.dart', // fills it in
      'lib/data/local_repository_impl.dart', // passes it on
      'lib/ui2/screens/sleep_detail.dart', // shows it
    ]);
    expect(naming('awake_stretches'), [
      'lib/compute/inputs/oura_inputs.dart', // names its keys
      'lib/compute/oura_sleep_estimate_backfill.dart',
      'lib/ui2/screens/sleep_detail.dart',
    ]);
    expect(naming(RegExp(r'\b(sleepEstimate|presumedAwake)\b')),
        ['lib/compute/derivation_engine.dart', 'lib/ui2/screens/sleep_detail.dart']);
  });

  test("another device's day has no such key", () async {
    const watch = 'garmin-1';
    await LocalDb.upsertDevice(id: watch, adapterId: 'garmin', remoteId: 'AA:08');
    await LocalDb.setCursor(kActiveWearableCursor, watch);
    await LocalDb.setCursor(wearableEnabledCursor('garmin'), '1');
    await LocalDb.commitSyncBatch(const [], const [],
        deviceId: watch,
        deviceFamily: 'garmin',
        neutrals: [
          for (var t = _bed - 6 * 3600; t < _up + 7200; t += 60)
            NeutralSample(
                anchor: TimeAnchor.measured,
                tsEpoch: t,
                hr: t >= _bed && t < _up ? 52 + t ~/ 60 % 3 : 78 + t ~/ 60 % 9),
        ]);
    await _sync(night());
    expect(await _derive(), isNot(contains('sleep_estimate')));
  });

  test('kept with the rest: export and restore, archive, delete', () async {
    await _sync(_turns(_bed, _bed + 3600, (t) => (t ~/ 30 % 50).toDouble()));
    final want = await _stored();
    expect(want, hasLength(120));
    final tmp = await Directory.systemTemp.createTemp('oura_estimate');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(tmp.path);
    addTearDown(() async {
      PathProviderPlatform.instance = paths;
      await tmp.delete(recursive: true);
    });
    final file = await LocalDb.exportDaysDb({'2026-10-03', _day});
    await _open('oura_estimate_restore_test.db');
    await LocalDb.importFromDbFile(file);
    expect(await _stored(), want);

    await LocalDb.pruneDecodedBeforeRecTs(_up,
        archive: const SubstrateArchivePolicy(365));
    expect(await _stored(), isEmpty);
    final kept = <(int, double)>[];
    for (final r in await (await LocalDb.instance)
        .query('substrate_archive', orderBy: 'utc_day')) {
      final b = SubstrateArchiveCodec.decode(r['blob'] as Uint8List)!.onehz;
      for (var i = 0; i < b.rowCount; i++) {
        kept.add((b.valueAt('rec_ts', i) as int,
            (b.valueAt('dev_max_angle_deg', i) as num).toDouble()));
      }
    }
    expect(kept, want);

    await _open('oura_estimate_restore_test.db');
    await LocalDb.importFromDbFile(file);
    await LocalDb.deleteDays({'2026-10-03', _day});
    expect(await _stored(), isEmpty);
  });
}
