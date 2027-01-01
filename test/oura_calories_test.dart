// An Oura ring's active calories come off its own activity level per minute (its 0x50
// records) and the weight in the profile: every minute once, on its own day, in place of
// any figure off heart rate. Without a level or a weight there is none, and it says why.

@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart' show TimeAnchor;
import 'package:openstrap_edge/ble/adapters/adapter.dart';
import 'package:openstrap_edge/ble/adapters/oura.dart' show ouraMetMinutes;
import 'package:openstrap_edge/ble/oura_link.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/compute/vendor_sleep.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/health/health_export.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/sync/wearable_sync.dart' show wearableSyncedCursor;
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart';
import 'package:openstrap_edge/ui2/screens/investigate.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';
const _day = '2026-10-04';
const _eve = '2026-10-03';
const _profile = Profile(
    ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm', restingHrManual: 55);

int _at(int h, [int m = 0, int s = 0]) =>
    DateTime(2026, 10, 4, h, m, s).millisecondsSinceEpoch ~/ 1000;

List<int> _u32(int v) =>
    [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];
List<int> _frame(int tag, List<int> payload) =>
    [tag, payload.length, ...payload];
final int _origin = _at(0) - 86400;
List<int> _event(int tag, int unix, List<int> body) =>
    _frame(tag, [..._u32((unix - _origin) * 10), ...body]);

/// The ring's clock record. [off] seconds between its clock and the truth.
List<int> _clock(int unix, {int off = 0}) =>
    _event(0x42, unix, [..._u32(unix + off), 0, 0, 0, 0, 2]);

/// An activity record that ends at [end]: a level per minute, in tenths of rest.
List<int> _levels(int end, List<int> tenths, {int steps = 0}) =>
    _event(0x50, end, [steps, ...tenths]);

/// [minutes] at [tenths] from [from] on, in records of up to 13.
List<List<int>> _span(int from, int minutes, int tenths) => [
      for (var i = 0; i < minutes; i += 13)
        () {
          final n = minutes - i < 13 ? minutes - i : 13;
          return _levels(from + (i + n) * 60, List.filled(n, tenths));
        }(),
    ];

/// What [minutes] at [met] times rest come to at [kg].
double _kcal(int minutes, double met, [double kg = 72]) =>
    minutes * (met - 1.5) * 0.0175 * kg;

Future<void> _sync(List<List<int>> events, {int off = 0}) async {
  // From the start of the ring's history, as after a lost bookmark.
  await LocalDb.deleteCursor('oura_cursor_ds:$_ring');
  final all = [_clock(_at(15), off: off), ...events];
  var served = false;
  await OuraLink.instance.ingestForTest(_ring, List.filled(16, 1), (_, w) {
    if (w[0] == 0x2f && w[2] == 0x2b) {
      return [_frame(0x2f, [0x2c, ...List.filled(15, 7)])];
    }
    if (w[0] == 0x2f && w[2] == 0x2d) return [_frame(0x2f, [0x2e, 0])];
    if (w[0] != 0x10) return const [];
    final batch = served ? const <List<int>>[] : all;
    served = true;
    return [...batch, _frame(0x11, [batch.length, 0, 0, 0, 0, 0])];
  }, nowSeconds: () => _at(20));
}

/// Heart rate over `[from, to)`, one every 5 minutes, hard enough by day that a figure
/// off it would be large.
Future<void> _hr(int from, int to, {int bpm = 115, String id = _ring, String family = 'oura'}) =>
    LocalDb.commitSyncBatch(const [], const [],
        deviceId: id,
        deviceFamily: family,
        neutrals: [
          for (var t = from; t < to; t += 300)
            NeutralSample(anchor: TimeAnchor.measured, tsEpoch: t, hr: bpm),
        ]);

Future<Map> _derive([Profile profile = _profile, String day = _day]) async {
  await DerivationEngine().runDays(profile, {day}, force: true);
  return jsonDecode((await LocalDb.dayResult(day))!['payload_json'] as String)
      as Map;
}

num? _of(Map day) => (day['scalars'] as Map)['calories'] as num?;
Map _notes(Map day) => day['absent_notes'] as Map;

Future<Map<String, Object?>?> _row(String table, String key) async =>
    (await (await LocalDb.instance).query(table,
            where: 'date = ? AND key = ?', whereArgs: [_day, key]))
        .firstOrNull;

Future<List<(int, double)>> _stored() async => [
      for (final r in await (await LocalDb.instance)
          .query('decoded_onehz', where: 'dev_met IS NOT NULL', orderBy: 'rec_ts'))
        (r['rec_ts'] as int, r['dev_met'] as double),
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_calories_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
  });
  tearDown(LocalDb.close);

  Future<MetCalories> sum([String day = _day, double? kg = 72]) =>
      ouraMetCalories(_ring, day, kg);

  group('the minutes', () {
    test('are stored one by one, each inside itself, oldest first', () async {
      await _sync([_levels(_at(9, 3), [9, 20, 0x80 + 10])]);
      expect(await _stored(),
          [(_at(9, 0, 30), .9), (_at(9, 1, 30), 2.0), (_at(9, 2, 30), 14.8)]);
      expect(ouraMetMinutes(_at(9, 3), [.9, 2, 14.8]), await _stored());
    });

    test('count what they have above 1.5 times rest, times the weight', () async {
      await _sync([_levels(_at(9, 4), [9, 15, 25, 45])]);
      // 1.0 and 3.0 above.
      expect((await sum()).kcal, closeTo(4 * .0175 * 72, 1e-9));
      expect((await sum(_day, 90)).kcal, closeTo(4 * .0175 * 90, 1e-9));
    });

    test('of a record over midnight go to their own days', () async {
      await _sync([_levels(_at(0, 4), List.filled(10, 25))]);
      expect((await sum(_eve)).kcal, closeTo(_kcal(6, 2.5), 1e-9));
      expect((await sum()).kcal, closeTo(_kcal(4, 2.5), 1e-9));
    });

    test('read again count once, under a moved clock too', () async {
      final walk = _span(_at(9), 30, 40);
      await _sync(walk);
      final once = await sum();
      await _sync(walk);
      expect(await sum(), once);
      await _sync(walk, off: 2);
      expect(await _stored(), hasLength(60), reason: 'both copies are stored');
      expect(await sum(), once);
    });

    test('read again across midnight are not counted on both days', () async {
      // The last minute of the 3rd is stamped a second before midnight, and a second
      // after it once the clock moved.
      final r = [_levels(_at(0, 0, 29), [45])];
      await _sync(r);
      await _sync(r, off: 2);
      expect([for (final (t, _) in await _stored()) t],
          [_at(0) - 1, _at(0) + 1]);
      expect((await sum(_eve)).kcal, closeTo(_kcal(1, 4.5), 1e-9));
      expect((await sum()).kcal, isNull);
    });

    test('while the ring was off are missing, not rest', () async {
      await _sync([..._span(_at(9), 13, 30), ..._span(_at(13), 13, 30)]);
      expect(await _stored(), hasLength(26));
      expect((await sum()).kcal, closeTo(_kcal(26, 3), 1e-9));
    });
  });

  group('the day', () {
    setUp(() => _hr(_at(8), _at(19)));

    test('takes them, and no figure off its heart rate', () async {
      await _sync(_span(_at(9), 40, 35));
      final day = await _derive();
      final want = _kcal(40, 3.5);
      expect(_of(day), closeTo(want, 1e-9));
      expect(day['calories_method'], kDeviceMetMethod);
      expect(_notes(day), isNot(contains('calories')));
      final series = await _row('metric_series', 'calories');
      expect(series!['value'], closeTo(want, 1e-9));
      final m = await _row('metric_method', 'calories');
      expect((m!['method'], m['class']), (kDeviceMetMethod, 'ours'));
      // The early read of the same day.
      final wake = jsonDecode((await LocalDb.wakeDayFeatures(_day))![
          'payload_json'] as String) as Map;
      expect(wake['calories'], closeTo(want, 1e-9));
    });

    test('has no total, and says so', () async {
      await _sync(_span(_at(9), 40, 35));
      final day = await _derive();
      expect((day['scalars'] as Map)['calories_total'], isNull);
      expect(day, isNot(contains('calories_total')));
      expect((await _row('metric_series', 'calories_total'))?['value'], isNull);
      expect(_notes(day)['calories_total'], kNoTotalFromMetNote);
      expect(whyFromNote(kNoTotalFromMetNote), contains('only active energy'));
    });

    test('without a level has none, and says why', () async {
      final day = await _derive();
      expect(_of(day), isNull);
      expect(_notes(day)['calories'], needInputNote('device_met'));
      expect(whyFromNote(_notes(day)['calories'] as String),
          contains('no activity level'));
      expect((await _row('metric_series', 'calories'))?['value'], isNull);
      final cell = (await dayCells(_day))!['calories']!;
      expect((cell['class'], cell['reason']),
          ('unavailable', Why.noActivityLevelOrWeight.name));
    });

    test('without a weight has none, and says why', () async {
      await _sync(_span(_at(9), 40, 35));
      final day = await _derive(
          const Profile(ageYears: 32, heightCm: 176, sex: 'm', restingHrManual: 55));
      expect(_of(day), isNull);
      expect(_notes(day)['calories'], needInputNote('weight_kg'));
    });

    test('follows a changed weight when it is derived again', () async {
      await _sync(_span(_at(9), 40, 35));
      await _derive();
      final day = await _derive(const Profile(
          ageYears: 32, weightKg: 80, heightCm: 176, sex: 'm', restingHrManual: 55));
      expect(_of(day), closeTo(_kcal(40, 3.5, 80), 1e-9));
    });

    test('still going has what there is, and more after the next sync', () async {
      await _sync(_span(_at(9), 13, 35));
      expect(_of(await _derive()), closeTo(_kcal(13, 3.5), 1e-9));
      await _sync(_span(_at(9), 39, 35));
      expect(_of(await _derive()), closeTo(_kcal(39, 3.5), 1e-9));
    });

    test('of rest alone is 0, a value', () async {
      await _sync(_span(_at(9), 39, 10));
      expect(_of(await _derive()), 0);
    });

    test('adds no workout on top: the ring has counted it', () async {
      // A strap scored it while the ring sent no heart rate.
      await LocalDb.putSession({
        'id': 'strap', 'type': 'run', 'status': 'done', 'calories': 300.0, //
        'start_ts': _at(6), 'end_ts': _at(7), 'created_at': _at(7),
      });
      await _sync(_span(_at(6), 60, 80));
      expect(_of(await _derive()), closeTo(_kcal(60, 8), 1e-9));
    });

    test('nothing but the calories moves with them', () async {
      Future<String> rest() async {
        final day = await _derive()
          ..remove('calories');
        (day['scalars'] as Map).remove('calories');
        _notes(day).remove('calories');
        return jsonEncode([
          day,
          await (await LocalDb.instance).query('metric_series',
              where: "key != 'calories'", orderBy: 'date, key'),
        ]);
      }

      final before = await rest();
      await _sync(_span(_at(9), 40, 35));
      expect(await rest(), before);
    });
  });

  group('shown', () {
    setUp(() async {
      await _hr(_at(8), _at(19));
      await _sync(_span(_at(9), 40, 35));
      await _derive();
    });
    final want = _kcal(40, 3.5);
    final repo = LocalRepositoryImpl(getProfileMap: () => const {});

    test('as active energy, without a total beside it', () async {
      final day = await repo.getDayStrain(_day);
      expect(day['calories'], want.round());
      expect(day['calories_total'], isNull);
      // Strain stays the ring's gap.
      expect(day['strain'], isNull);
      expect((await repo.getChart('calories'))['points'], hasLength(1));
    });

    test("on the ring's card with its method, called an estimate", () async {
      final cell = (await dayCells(_day))!['calories']!;
      expect((cell['class'], cell['method']), ('ours', kDeviceMetMethod));
      expect(cell['value'], closeTo(want, 1e-9));
      final l = lookupAppLocalizations(const Locale('en'));
      expect(sourceLine(l, MetricClass.ours, kDeviceMetMethod, 'Oura Ring'),
          allOf(contains('activity level'), contains('estimate')));
      expect(capabilities(kOuraColumn)['calories'], MetricClass.estimated);
    });

    test('under Nerd stats as off the activity level', () async {
      expect((await InvestigateData.load(repo, 'calories', want: _day)).metCalories,
          isTrue);
      expect((await InvestigateData.load(repo, 'strain', want: _day)).metCalories,
          isFalse);
    });

    test('not for a day still stored with a figure off heart rate', () async {
      final row = (await LocalDb.dayResult(_day))!;
      final old = jsonDecode(row['payload_json'] as String) as Map
        ..remove('calories_method');
      (old['scalars'] as Map)
        ..['calories'] = 2200.0
        ..['calories_total'] = 4100.0;
      await LocalDb.rewriteDayPayload(
          _day, (row['algo_version'] as num).toInt(), jsonEncode(old));
      final day = await repo.getDayStrain(_day);
      expect((day['calories'], day['calories_total']), (null, null));
      expect((await dayCells(_day))!['calories']!['class'], 'unavailable');
    });
  });

  group('health export', () {
    const channel = MethodChannel('flutter_health');
    final energy = <String, double>{};
    setUp(() async {
      energy.clear();
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'writeData') {
          final a = call.arguments as Map;
          final key = '${a['dataTypeKey']}';
          if (key.contains('ENERGY')) {
            energy[key] = (energy[key] ?? 0) + (a['value'] as num).toDouble();
          }
        }
        return true;
      });
      m.setMockMethodCallHandler(
          const MethodChannel('openstrap/healthkit_sleep'), (_) async => true);
      await _hr(_at(8), _at(19));
    });
    tearDown(() {
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(channel, null);
      m.setMockMethodCallHandler(
          const MethodChannel('openstrap/healthkit_sleep'), null);
    });

    test('writes them as active energy, and no basal', () async {
      await _sync(_span(_at(9), 40, 35));
      await _derive();
      await HealthExporter().exportAll(forceRetry: true);
      expect(energy.keys, ['ACTIVE_ENERGY_BURNED']);
      expect(energy.values.single, closeTo(_kcal(40, 3.5), 1e-6));
    });

    test('writes nothing for a day without them', () async {
      await _derive();
      await HealthExporter().exportAll(forceRetry: true);
      expect(energy, isEmpty);
    });
  });

  group('is no reading of the wearer', () {
    final bed = _at(-2), up = _at(6), two = _at(2);

    test('a night still going does not look over', () async {
      // The ring kept its own heart rate up to 2:00. Levels up to the morning would
      // make that rest look long over.
      await LocalDb.commitSyncBatch(const [], const [],
          deviceId: _ring,
          deviceFamily: 'oura',
          neutrals: [
            for (var t = bed - 8 * 3600; t < bed - 1800; t += 300)
              NeutralSample(
                  anchor: TimeAnchor.arrival, tsEpoch: t, skinTempC: 34),
          ]);
      await _hr(bed, two, bpm: 54);
      await LocalDb.setCursor(wearableSyncedCursor('oura'), '0');
      Future<List<Object?>> edges() async => [
            await LocalDb.newestReadingSec(_ring),
            await ouraEdgeSec(_ring),
            await wearableLastTs(),
            await ouraRecTsMaxByDay(_ring),
            await ouraNight(_ring, bed - 9 * 3600, up),
          ];
      final before = await edges();
      expect((await ouraRests(_ring, bed - 9 * 3600, up)).rests, hasLength(1));
      expect(before.last, isNull);
      await _sync(_span(bed, (up - bed) ~/ 60, 9));
      await LocalDb.setCursor(wearableSyncedCursor('oura'), '0');
      expect((await _stored()).last.$1, greaterThan(up - 60));
      expect(await edges(), before);
    });

    test('and a finished one stays as it was', () async {
      await _hr(bed, up, bpm: 54);
      await LocalDb.putVendorSleepEpochs([VendorEpoch(bed, up, 'light')],
          deviceId: _ring, source: kDeviceBedtimeNightSource);
      await LocalDb.setCursor(wearableSyncedCursor('oura'), '${_at(10)}');
      Future<String> night() async {
        final day = await _derive();
        return jsonEncode([day['sleep'], day['sleep_source'], day['data_edge_sec']]);
      }

      final before = await night();
      await _sync(_span(bed, 600, 9));
      await LocalDb.setCursor(wearableSyncedCursor('oura'), '${_at(10)}');
      expect(await night(), before);
    });
  });

  test("another wearable's day keeps its calories off heart rate", () async {
    const watch = 'garmin-1';
    await LocalDb.upsertDevice(id: watch, adapterId: 'garmin', remoteId: 'AA:08');
    await LocalDb.setCursor(kActiveWearableCursor, watch);
    await LocalDb.setCursor(wearableEnabledCursor('garmin'), '1');
    await LocalDb.commitSyncBatch(const [], const [],
        deviceId: watch,
        deviceFamily: 'garmin',
        neutrals: [
          for (var t = _at(8); t < _at(19); t += 60)
            NeutralSample(anchor: TimeAnchor.measured, tsEpoch: t, hr: 115),
        ]);
    final before = await _derive();
    expect(_of(before), greaterThan(500));
    // The ring's levels in the same hours are the ring's.
    await _sync(_span(_at(9), 40, 35));
    final after = await _derive();
    expect(_of(after), _of(before));
    expect(after, isNot(contains('calories_method')));
    expect(_notes(after)['calories_total'], _notes(before)['calories_total']);
  });
}
