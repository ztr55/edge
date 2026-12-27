// The time in bed an Oura Ring 5 reports (its 0x76 record) as the night: the
// figures read inside a night come back, and nothing calls it time asleep.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show kOuraNotifyChar;
import 'package:openstrap_edge/ble/adapters/adapter.dart';
import 'package:openstrap_edge/ble/adapters/oura.dart';
import 'package:openstrap_edge/ble/oura_link.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/vendor_sleep.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/health/health_sleep_session.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart' show inBedMinOf;
import 'package:openstrap_edge/sync/wearable_sync.dart' show wearableSyncedCursor;
import 'package:openstrap_edge/ui2/screens/sleep_detail.dart';
import 'package:openstrap_protocol/openstrap_protocol.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';
const _day = '2026-10-04';
const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');
const _key = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];

int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
final int _bed = _sec(DateTime(2026, 10, 3, 22, 33));
final int _up = _sec(DateTime(2026, 10, 4, 6, 16));

/// The ring's clock at Unix second [unix], in deciseconds.
int _ds(int unix) => (unix - _sec(DateTime(2026, 9, 20))) * 10;

List<int> _u32(int v) =>
    [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];
List<int> _frame(int tag, List<int> payload) =>
    [tag, payload.length, ...payload];
List<int> _event(int tag, int unix, List<int> body) =>
    _frame(tag, [..._u32(_ds(unix)), ...body]);
List<int> _clock(int unix) =>
    _event(kOuraEvtTimeSync, unix, [..._u32(unix), 0, 0, 0, 0, 2]);
List<int> _bedtime(int from, int to, int written) => _event(
    kOuraEvtBedtimePeriod, written, [..._u32(_ds(from)), ..._u32(_ds(to))]);

/// Syncs a ring that serves [events] in one batch.
Future<void> _sync(List<List<int>> events) {
  var served = false;
  return OuraLink.instance.ingestForTest(_ring, _key, (_, w) {
    if (w[0] == 0x2f && w[2] == 0x2b) {
      return [_frame(0x2f, [0x2c, ...List.filled(15, 7)])];
    }
    if (w[0] == 0x2f && w[2] == 0x2d) return [_frame(0x2f, [0x2e, 0])];
    if (w[0] != 0x10) return const [];
    final batch = served ? const <List<int>>[] : events;
    served = true;
    return [...batch, _frame(0x11, [batch.length, 0, 0, 0, 0, 0])];
  }, nowSeconds: () => _up + 4 * 3600);
}

/// HR every 5 min and its beats over [from, to), as a night's.
Future<void> _hr(int from, int to) async {
  final batch = (await LocalDb.instance).batch();
  for (var t = from, i = 0; t < to; t += 300, i++) {
    final hr = 54 + i % 3;
    batch.insert('decoded_onehz', {
      'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
      'ts_ms': t * 1000, 'rec_ts': t, 'counter': 0, 'hr': hr, //
    });
    for (var k = 0; k < 280; k++) {
      final ms = t * 1000 + k * 1070;
      batch.insert('decoded_rr', {
        'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
        'ts_ms': ms ~/ 1000 * 1000, 'rec_ts': ms ~/ 1000,
        'beat_index': 0, 'rr_ms': 1070 + 25 * ((k * 7) % 5 - 2),
        'rr_ts_ms': ms ~/ 1000 * 1000, 'beat_ts_ms': ms, //
      });
    }
  }
  await batch.commit(noResult: true);
}

Future<List<VendorNight>> _nights() =>
    LocalDb.vendorSleepNights(_bed - 86400, _up + 86400);
Future<void> _bank(List<VendorEpoch> e, String source) =>
    LocalDb.putVendorSleepEpochs(e, deviceId: _ring, source: source);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_bedtime_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
    // The sync that brought the record, hours after the night (kBedtimeOpenSec).
    await LocalDb.setCursor(wearableSyncedCursor('oura'), '${_up + 4 * 3600}');
  });
  tearDown(LocalDb.close);

  Future<Map> derive() async {
    await DerivationEngine().runDays(_profile, {_day}, force: true);
    return jsonDecode((await LocalDb.dayResult(_day))!['payload_json'] as String)
        as Map;
  }

  group('from the ring', () {
    test('a record is banked at its own times, once', () async {
      final events = [
        _clock(_up + 4 * 3600 - 60),
        _bedtime(_bed, _up, _up + 4 * 3600 - 30),
      ];
      await _sync(events);
      await _sync(events);
      final n = (await _nights()).single;
      expect((n.source, n.onsetSec, n.offsetSec),
          (kDeviceBedtimeNightSource, _bed, _up));
    });

    test('one that arrives before the clock record waits for it', () async {
      final link = ReplayBandLink();
      final got = <VendorHypnogram>[];
      final a = OuraAdapter(
          key: _key, replyTimeout: const Duration(milliseconds: 50));
      final sub = a.run(link).listen((e) async {
        if (e is VendorHypnogram) got.add(e);
        if (e is OffloadCheckpoint) await e.confirm();
      });
      final ring = <int, List<List<int>>>{
        0: [_frame(0x2f, [0x2c, ...List.filled(15, 7)])],
        1: [_frame(0x2f, [0x2e, 0])],
        4: [
          _bedtime(_bed, _up, _up + 3 * 3600),
          _clock(_up + 4 * 3600),
          _frame(0x11, [2, 0, 0, 0, 0, 0]),
        ],
      };
      for (var i = 0, served = 0; i < 200; i++) {
        await Future<void>.delayed(Duration.zero);
        while (served < link.writes.length) {
          for (final f in ring[served] ?? const <List<int>>[]) {
            link.feed(kOuraNotifyChar, Uint8List.fromList(f),
                atSec: _up + 4 * 3600);
          }
          served++;
        }
      }
      await link.close();
      await sub.cancel();
      final e = got.single.epochs.single;
      expect((got.single.source, e.startSec, e.endSec),
          (kDeviceBedtimeNightSource, _bed, _up));
    });
  });

  group('stored', () {
    test('it never replaces stages, and stages replace it', () async {
      final stages = [
        for (var t = _bed; t + 30 <= _up; t += 30)
          VendorEpoch(t, t + 30, t % 90 == 0 ? 'deep' : 'light'),
      ];
      final bed = [VendorEpoch(_bed, _up, 'light')];
      await _bank(bed, kDeviceBedtimeNightSource);
      await _bank(stages, 'oura');
      expect((await _nights()).single.source, 'oura');
      await _bank(bed, kDeviceBedtimeNightSource);
      final n = (await _nights()).single;
      expect((n.source, n.epochs.length), ('oura', stages.length));
    });

    test('two close together stay two', () async {
      await _bank([
        VendorEpoch(_bed - 2400, _bed - 1200, 'light'),
        VendorEpoch(_bed, _up, 'light'),
      ], kDeviceBedtimeNightSource);
      expect([for (final n in await _nights()) n.onsetSec],
          [_bed - 2400, _bed]);
    });

    test('a night our own rows saw is not replaced by it', () {
      final n = VendorNight(
          deviceId: _ring,
          source: kDeviceBedtimeNightSource,
          decodedAtSec: _up + 1,
          epochs: [VendorEpoch(_bed, _up, 'light')]);
      String? why({required bool unclaimed}) => vendorNightRejection(n,
          dataStartSec: _bed - 1,
          dataEndSec: _up + 1,
          ours: (onsetSec: _bed, offsetSec: _up),
          unclaimed: unclaimed);
      expect(why(unclaimed: false), 'unstaged');
      expect(why(unclaimed: true), isNull);
    });
  });

  group('the day', () {
    setUp(() async {
      await _hr(_bed, _up);
      await _bank([VendorEpoch(_bed, _up, 'light')], kDeviceBedtimeNightSource);
    });

    test('has the night, and what is read inside one', () async {
      final day = await derive();
      expect(day['sleep_source'], kDeviceBedtimeNightSource);
      final cells = (await dayCells(_day))!;
      expect(cells['sleep_window'], containsPair('class', 'device'));
      expect(cells['sleep_window'], containsPair('value', 463));
      expect(cells['resting_hr']!['value'] as num, closeTo(55, 1.5));
      expect(cells['resting_hr']!['class'], 'ours');
      expect(cells['hrv']!['class'], 'ours');
    });

    test('has no time asleep, stages or debt', () async {
      final day = await derive();
      final scalars = day['scalars'] as Map;
      for (final k in const [
        'tst_min', 'longest_sleep_min', 'deep_min', 'rem_min', 'light_min', //
        'efficiency', 'awakenings',
      ]) {
        expect(scalars[k], isNull, reason: k);
      }
      expect((day['series'] as Map)['hypnogram'], isEmpty);
      expect(
          await (await LocalDb.instance).query('metric_series',
              where: "key = 'tst_min' AND value IS NOT NULL"),
          isEmpty);
      final cells = (await dayCells(_day))!;
      for (final r in const ['sleep_stages', 'efficiency_awakenings']) {
        expect(cells[r], containsPair('reason', Why.noStagedNight.name),
            reason: r);
      }
      // A health store gets no sleep out of it.
      final h = normalizeHealthSleepSession(day.cast<String, dynamic>())!;
      expect(h.stages, isEmpty);
    });

    test('a rest of minutes is no night', () async {
      await (await LocalDb.instance).delete('vendor_sleep_epoch');
      await _bank([VendorEpoch(_up + 7 * 3600, _up + 7 * 3600 + 900, 'light')],
          kDeviceBedtimeNightSource);
      expect((await derive())['sleep_source'], isNot(kDeviceBedtimeNightSource));
    });

    test('the record moving moves the night, shorter too', () async {
      await derive();
      await _bank([VendorEpoch(_bed + 1200, _up, 'light')],
          kDeviceBedtimeNightSource);
      await derive();
      expect((await dayCells(_day))!['sleep_window']!['value'], 443);
    });

    test("the user's own times outrank it", () async {
      await LocalDb.putSleepOverride(
          dayId: _day, onsetTs: _bed + 3600, offsetTs: _up, source: 'manual');
      final day = await derive();
      expect(day['sleep_source'], 'manual');
      final cells = (await dayCells(_day))!;
      expect(cells['sleep_window'], containsPair('class', 'ours'));
      expect(cells['sleep_window'], containsPair('value', 403));
      expect(cells['resting_hr']!['value'], isNotNull);
      final scalars = day['scalars'] as Map;
      for (final k in const ['tst_min', 'longest_sleep_min', 'sol_min']) {
        expect(scalars[k], isNull, reason: k);
      }
      await LocalDb.putSleepOverride(
          dayId: _day, onsetTs: 0, offsetTs: 0, source: 'rejected');
      expect((await derive())['sleep_source'], 'rejected');
    });
  });

  testWidgets('Sleep shows the time in bed under that name', (t) async {
    late Map<String, dynamic> night;
    late Map<String, dynamic> today;
    await t.runAsync(() async {
      await _hr(_bed, _up);
      await _bank([VendorEpoch(_bed, _up, 'light')], kDeviceBedtimeNightSource);
      await derive();
      final repo = LocalRepositoryImpl(getProfileMap: () => const {});
      night = await repo.getDaySleepV2(_day);
      today = await repo.getToday();
      expect(await repo.getDeviceNights(_day), isEmpty,
          reason: 'it is no second staging of the night');
    });
    expect(night['has_sleep'], isTrue);
    expect(night['duration_min'], isNull);
    expect(night['total_asleep_min'], isNull);
    expect(night.containsKey('debt_min'), isFalse);
    expect(today['sleep'], isNot(contains('duration_min')));
    expect(
        inBedMinOf({
          'sleep_provisional': {'in_bed_min': 463, 'provisional': true},
        }).value,
        463);

    t.view.physicalSize = const Size(390, 6000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
        home: SleepDetail(data: SleepData(day: _day, night: night))));
    await t.pumpAndSettle();
    expect(find.text('Time in bed'), findsOneWidget);
    expect(find.text('7h 43m'), findsWidgets);
    expect(find.text('Total sleep'), findsNothing);
    expect(find.text('No night to show'), findsNothing);
    expect(find.text('Your device reported this time in bed'), findsOneWidget);
  });
}
