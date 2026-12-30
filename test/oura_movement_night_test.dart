// How much its wearer moved through the night, off an Oura Ring 5's own levels (its
// 0x6b records): stored once, drawn from bedtime on, and evidence of nothing else.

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
// 463 minutes, so 92 bars of 5 minutes and one of 3.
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

Future<List<(int, int)>> _stored() async => [
      for (final r in await (await LocalDb.instance).query('decoded_onehz',
          where: 'dev_movement_level IS NOT NULL', orderBy: 'device_id, rec_ts'))
        (r['rec_ts'] as int, r['dev_movement_level'] as int),
    ];

Future<Map> _derive([String day = _day]) async {
  await DerivationEngine().runDays(_profile, {day}, force: true);
  return jsonDecode((await LocalDb.dayResult(day))!['payload_json'] as String)
      as Map;
}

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
    await _open('oura_movement_night_test.db');
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
    await LocalDb.setCursor(wearableSyncedCursor('oura'), '$_now');
  });
  tearDown(LocalDb.close);

  group('stored', () {
    test('a row per level, at the second it ended', () async {
      await _sync([_move(_bed + 180, [0, 1, 2, 3, 0, 1])]);
      expect(await _stored(), [
        (_bed + 30, 0), (_bed + 60, 1), (_bed + 90, 2), //
        (_bed + 120, 3), (_bed + 150, 0), (_bed + 180, 1),
      ]);
    });

    test('a record read twice is stored once', () async {
      final r = [_move(_bed + 180, [0, 1, 2, 3, 0, 1])];
      await _sync(r);
      final once = await _stored();
      await _sync(r);
      expect(await _stored(), once);
    });

    test('a level joins what was read at its second, and takes nothing', () async {
      await LocalDb.commitSyncBatch(const [], const [],
          deviceId: _ring,
          deviceFamily: 'oura',
          neutrals: [
            NeutralSample(
                anchor: TimeAnchor.measured,
                tsEpoch: _bed + 60,
                hr: 54,
                rrMs: const [1070, 1080]),
          ]);
      final db = await LocalDb.instance;
      final beats = await db.query('decoded_rr', orderBy: 'ts_ms');
      await _sync([_move(_bed + 60, [3, 2])]);
      final row = (await db.query('decoded_onehz',
              where: 'rec_ts = ?', whereArgs: [_bed + 60]))
          .single;
      expect((row['hr'], row['dev_movement_level']), (54, 2));
      expect(await db.query('decoded_rr', orderBy: 'ts_ms'), beats);
    });

    test('a record that is not understood stores nothing', () async {
      await _sync([_event(kOuraEvtMovementTimeline, _bed + 60, [0x40, 0xff])]);
      expect(await _stored(), isEmpty);
    });
  });

  group('the night', () {
    setUp(() async {
      await _hr(_bed, _up);
      await LocalDb.putVendorSleepEpochs([VendorEpoch(_bed, _up, 'light')],
          deviceId: _ring, source: kDeviceBedtimeNightSource);
    });

    List<Object?> levels(Map day) => (day['movement_night'] as Map)['levels'] as List;

    test('is a bar per 5 minutes from bedtime on, across midnight', () async {
      // Tossing at 23:00, active at 0:30, restless for 2 of 5 minutes at 5:00.
      int at(DateTime t) => _sec(t);
      final eleven = at(DateTime(2026, 10, 3, 23, 0)) + 30;
      final half = at(DateTime(2026, 10, 4, 0, 30)) + 30;
      final five = at(DateTime(2026, 10, 4, 5, 0));
      await _sync(_night(_bed, _up, (t) => t == eleven
          ? 2
          : t == half
              ? 3
              : t > five && t <= five + 120
                  ? 1
                  : 0));
      final m = (await _derive())['movement_night'] as Map;
      expect((m['method'], m['start_ts'], m['end_ts'], m['bar_sec']),
          (kOuraMovementMethod, _bed, _up, 300));
      final x = m['levels'] as List;
      expect(x, hasLength(93));
      int bar(int sec) => (sec - _bed) ~/ 300;
      expect({
        for (final (i, v) in x.indexed)
          if (v != 0) i: v,
      }, {
        bar(eleven - 15): 2,
        bar(half - 15): 3,
        // 5:00 lies in the bar from 4:58.
        bar(five): 1,
      });
    });

    test('a stretch without records is missing, not still', () async {
      final hole = (_bed + 3600, _bed + 5400);
      await _sync([
        ..._night(_bed, hole.$1, (_) => 0),
        ..._night(hole.$2, _up, (_) => 0),
      ]);
      final x = levels(await _derive());
      expect([for (final (i, v) in x.indexed) if (v == null) i],
          [12, 13, 14, 15, 16, 17]);
      expect(x.nonNulls.toSet(), {0});
    });

    test('a sync in the middle of a bar leaves the same bars', () async {
      // Moves in the middle of a bar: the record the sync closes is dated 20 s after
      // its last whole step, which can carry a step over the edge of a bar.
      int level(int t) {
        final step = (t - _bed) ~/ 30 - 1, bar = step ~/ 10;
        return step % 10 >= 3 && step % 10 <= 6 ? bar % 4 : 0;
      }

      await _sync(_night(_bed, _up, level));
      final whole = levels(await _derive());
      await (await LocalDb.instance)
          .delete('decoded_onehz', where: 'dev_movement_level IS NOT NULL AND hr IS NULL');
      await (await LocalDb.instance)
          .update('decoded_onehz', {'dev_movement_level': null});
      // 2 min into a bar, and 20 s after the last whole step.
      final cut = _bed + 4 * 3600 + 120;
      await _sync([
        for (final r in _night(_bed, cut, level).take(9)) r,
        _move(cut + 20, [
          for (var t = _bed + 9 * 52 * 30 + 30; t <= cut; t += 30) level(t),
        ]),
      ]);
      expect(levels(await _derive()).sublist(48).nonNulls.length,
          lessThanOrEqualTo(1), reason: 'nothing past the sync yet');
      await _sync(_night(cut, _up, level));
      expect(levels(await _derive()), whole);
    });

    test('a night read twice, the second time 2 s off, stays the same', () async {
      final r = _night(_bed, _up, (t) => t ~/ 30 % 7 == 0 ? 1 : 0);
      await _sync(r);
      final once = await _derive();
      await _sync(r, late: 2);
      expect((await _stored()).length, greaterThan(1800), reason: 'both copies');
      expect((await _derive())['movement_night'], once['movement_night']);
    });

    test('without the ring\'s levels has none', () async {
      expect(await _derive(), isNot(contains('movement_night')));
    });

    test("the user's own times are its window", () async {
      await _sync(_night(_bed, _up, (_) => 0));
      await LocalDb.putSleepOverride(
          dayId: _day, onsetTs: _bed + 3600, offsetTs: _up, source: 'manual');
      final m = (await _derive())['movement_night'] as Map;
      expect(m['start_ts'], _bed + 3600);
      expect(m['levels'], hasLength(81));
      await LocalDb.putSleepOverride(
          dayId: _day, onsetTs: 0, offsetTs: 0, source: 'rejected');
      expect(await _derive(), isNot(contains('movement_night')));
    });

    test('reaches the Sleep screen, and fills nothing of ours', () async {
      await _sync(_night(_bed, _up, (_) => 2));
      final day = await _derive();
      final n = await LocalRepositoryImpl(getProfileMap: () => const {})
          .getDaySleepV2(_day);
      expect(n['movement_night'], day['movement_night']);
      expect(n['restlessness_map'], anyOf(isNull, isEmpty));
      expect((day['restlessness'] as Map?)?['restless_min'], isNull);
    });
  });

  group('is no reading of the wearer', () {
    // The ring logs movement on through a morning it reads no heart rate in.
    Future<void> morning() => _sync(_night(_bed, _now - 600, (_) => 1));

    test('the newest reading and the ring\'s edge stay where they were', () async {
      await _hr(_bed, _up);
      await LocalDb.setCursor(wearableSyncedCursor('oura'), '0');
      Future<Object?> newestRaw() async {
        await LocalDb.refreshComputeFreshness();
        final c = (await LocalDb.computeFreshness('capture'))!;
        return (jsonDecode(c['payload_json'] as String) as Map)['latest_raw_rec_ts'];
      }

      await refreshSessionSensorSources();
      addTearDown(() {
        LocalDb.sessionWearableSource = null;
        LocalDb.sessionWearableDeviceId = null;
      });
      Future<List<Object?>> edges() async => [
            await LocalDb.newestReadingSec(_ring),
            await ouraEdgeSec(_ring),
            await wearableLastTs(),
            await newestRaw(),
            (await ouraRests(_ring, _bed - 6 * 3600, _now)).toString(),
            await ouraRecTsMaxByDay(_ring),
          ];
      final before = await edges();
      expect(before.first, isNotNull);
      expect(before[3], before.first, reason: 'the ring is the active wearable');
      await morning();
      expect(await edges(), before);
    });

    test('a second with beats alone still counts', () async {
      await LocalDb.commitSyncBatch(const [], const [],
          deviceId: _ring,
          deviceFamily: 'oura',
          neutrals: [
            NeutralSample(anchor: TimeAnchor.measured, tsEpoch: _up, rrMs: const [900]),
            NeutralSample(anchor: TimeAnchor.measured, tsEpoch: _up, movementLevel: 1),
            NeutralSample(anchor: TimeAnchor.measured, tsEpoch: _up + 30, movementLevel: 1),
          ]);
      expect(await LocalDb.newestReadingSec(_ring), _up);
    });

    test('a night still going does not look over', () async {
      // The last sync at 2:00: the ring kept its own heart rate up to then. Levels
      // up to the morning would make that rest look long over.
      final two = _sec(DateTime(2026, 10, 4, 2));
      await _hr(_bed - 8 * 3600, _bed - 1800, own: false);
      await _hr(_bed, two);
      await LocalDb.setCursor(wearableSyncedCursor('oura'), '0');
      expect((await ouraRests(_ring, _bed - 9 * 3600, _up)).rests, hasLength(1));
      expect(await ouraNight(_ring, _bed - 9 * 3600, _up), isNull);
      await morning();
      expect(await ouraNight(_ring, _bed - 9 * 3600, _up), isNull);
    });

    test('nothing else of the day moves', () async {
      await _hr(_bed, _up);
      await LocalDb.putVendorSleepEpochs([VendorEpoch(_bed, _up, 'light')],
          deviceId: _ring, source: kDeviceBedtimeNightSource);
      final db = await LocalDb.instance;
      Future<String> all() async {
        final day = await _derive()
          ..remove('movement_night');
        return jsonEncode([
          day,
          await db.query('metric_series', orderBy: 'date, key'),
          await db.query('device_coverage', orderBy: 'device_id, signal, start_ts'),
        ]);
      }

      final before = await all();
      await morning();
      expect(await _stored(), isNotEmpty);
      expect(await all(), before);
    });
  });

  test("another device's day has no such row and no such key", () async {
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
    expect(await _stored(), isEmpty);
    // The ring's own levels in the same hours are the ring's.
    await _sync(_night(_bed, _up, (_) => 3));
    expect(await _derive(), isNot(contains('movement_night')));
  });

  group('kept with the rest', () {
    setUp(() => _sync(_night(_bed, _bed + 7200, (t) => t ~/ 30 % 4)));

    test('an export of the days, and a restore into an empty app', () async {
      final want = await _stored();
      expect(want, hasLength(240));
      final tmp = await Directory.systemTemp.createTemp('oura_movement');
      final paths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(tmp.path);
      addTearDown(() async {
        PathProviderPlatform.instance = paths;
        await tmp.delete(recursive: true);
      });
      final file = await LocalDb.exportDaysDb({'2026-10-03', _day});
      await _open('oura_movement_restore_test.db');
      await LocalDb.importFromDbFile(file);
      expect(await _stored(), want);
    });

    test('the archive holds them after a prune', () async {
      final want = await _stored();
      await LocalDb.pruneDecodedBeforeRecTs(_up,
          archive: const SubstrateArchivePolicy(365));
      expect(await _stored(), isEmpty);
      final kept = <(int, int)>[];
      for (final r in await (await LocalDb.instance)
          .query('substrate_archive', orderBy: 'utc_day')) {
        final b = SubstrateArchiveCodec.decode(r['blob'] as Uint8List)!.onehz;
        for (var i = 0; i < b.rowCount; i++) {
          kept.add((b.valueAt('rec_ts', i) as int,
              b.valueAt('dev_movement_level', i) as int));
        }
      }
      expect(kept, want);
    });

    test('deleting the days deletes them', () async {
      await LocalDb.deleteDays({'2026-10-03', _day});
      expect(await _stored(), isEmpty);
    });
  });
}
