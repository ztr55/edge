// A ring or watch as the main device: the screens say when it last synced, how
// far its data reaches and which rows it really filled, and never a claim the
// device has not borne out.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/ble/slot_comparison.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/ui2/pairing/device_slot_card.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart';
import 'package:openstrap_edge/ui2/screens/home_screen.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/pair_ui_support.dart';

const _ring = 'oura-0a1b2c3d';
final _synced = DateTime(2026, 10, 4, 9, 20);

HealthSource _src({
  DateTime? lastSync,
  bool live = false,
  bool connected = true,
  bool flagOff = false,
}) =>
    HealthSource(
      name: 'Oura Ring',
      kind: 'Oura Ring',
      tier: null,
      icon: LucideIcons.circleDot,
      deviceId: _ring,
      family: 'oura',
      connected: connected,
      lastSync: lastSync,
      live: live,
      flagOff: flagOff,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('state line', () {
    test('a ring is never "connected" by having synced', () {
      expect(sourceState(_src(lastSync: _synced)), 'Last sync');
      expect(sourceState(_src()), 'Not synced yet');
      expect(sourceState(_src(lastSync: _synced, live: true)), 'Connected');
    });

    test('sync time and newest reading are two things', () {
      final r = {
        'first_seen': 100,
        'last_seen': 5000,
        LocalDb.newestReadingKey: 900,
      };
      expect(sensorRowLastSync(r)!.millisecondsSinceEpoch, 5000 * 1000);
      expect(sensorRowLastData(r)!.millisecondsSinceEpoch, 900 * 1000);
      expect(sensorRowLastSync({'first_seen': 100, 'last_seen': 100}), isNull);
      expect(sensorRowLastData({...r, LocalDb.newestReadingKey: null}), isNull);
      // Any other sensor keeps the one time it has.
      expect(sensorRowLastData({'last_seen': 5000}), isNotNull);
    });
  });

  group('withServedRows', () {
    final claims = slotComparisonFor(kOura);
    CapabilityStatus? of(SlotComparison c, DeviceCapability k) =>
        c.everyDay.sends[k];

    test('a row without a value lately is not claimed', () {
      final c = withServedRows(claims, {'resting_hr'});
      expect(of(c, DeviceCapability.heartRate)!.kind, CapabilityKind.native);
      expect(of(c, DeviceCapability.recovery)!.reasonKey, kReasonNoValueLately);
      expect(c.everyDay.doesNotSend, claims.everyDay.doesNotSend);
    });

    test('sleep is credited to the ring\'s stages only when it sent some', () {
      expect(of(claims, DeviceCapability.sleep)!.reasonKey,
          kReasonOwnStagesRing);
      expect(of(withServedRows(claims, {'sleep_window'}),
              DeviceCapability.sleep)!.reasonKey,
          isNull);
      expect(
          of(withServedRows(claims, {'sleep_window', 'sleep_stages'}),
                  DeviceCapability.sleep)!
              .reasonKey,
          kReasonOwnStagesRing);
    });
  });

  testWidgets('the device card shows a clock, not a check, without a value',
      (t) async {
    await pumpPair(
        t,
        const Scaffold(
            body: SingleChildScrollView(
                child: DeviceSlotCard(
                    entry: kOura,
                    slot: DeviceSlot.everyDay,
                    served: {'resting_hr'}))),
        size: const Size(412, 1400));
    IconData icon(DeviceCapability k) => t
        .widget<Icon>(find.descendant(
            of: find.byKey(ValueKey('slot-everyDay-${k.name}')),
            matching: find.byType(Icon)))
        .icon!;
    expect(icon(DeviceCapability.heartRate), LucideIcons.check);
    expect(icon(DeviceCapability.sleep), LucideIcons.clock);
    expect(icon(DeviceCapability.steps), LucideIcons.clock);
    expect(icon(DeviceCapability.strain), LucideIcons.x);
    expect(find.textContaining('No value in the last 7 days'), findsWidgets);
    expect(find.textContaining('switch it on'), findsNothing);
  });

  testWidgets('what it unlocks: rows without a value leave their group',
      (t) async {
    await pumpPair(
        t,
        const Scaffold(
            body: SingleChildScrollView(
                child: WearableUnlocks('oura',
                    always: true, served: {'resting_hr'}))),
        size: const Size(412, 1400));
    expect(find.text('No value in the last 7 days'), findsOneWidget);
    expect(find.text('Its own values, labelled as its'), findsNothing);
    expect(find.text('Measured by us'), findsOneWidget);
  });

  group('My sources with a ring', () {
    Future<void> pump(WidgetTester t, HealthSource s) => pumpPair(
        t, MyDevicesView(sources: [s], onPair: () {}, onAddSensor: () {}),
        size: const Size(412, 1800));

    testWidgets('no band to pair beside it, and it stands on the ladder',
        (t) async {
      await pump(t, _src(lastSync: _synced));
      expect(find.byKey(const ValueKey('pair-band-card')), findsNothing);
      expect(find.textContaining('Last sync: '), findsOneWidget);
      final rungs = t.widgetList<TierRow>(find.byType(TierRow));
      expect({for (final r in rungs) r.tier: r.filled}, {
        SourceTier.beatToBeat: false,
        SourceTier.wristOptical: true,
        SourceTier.phone: false,
      });
    });

    testWidgets('a ring that is switched off leaves the band offer', (t) async {
      await pump(t, _src(connected: false, flagOff: true));
      expect(find.byKey(const ValueKey('pair-band-card')), findsOneWidget);
    });
  });

  test('a day that settled without sleep is no scored night', () {
    Map<String, dynamic> today(bool? slept) => {
          'status': {
            'showing_prior_overnight': true,
            'overnight_day': '2026-10-03',
            'overnight_slept': ?slept,
          }
        };
    expect(heldOverNightOf(today(false)), '2026-10-03');
    expect(lastScoredNightOf(today(false)), isNull);
    expect(lastScoredNightOf(today(true)), '2026-10-03');
    expect(lastScoredNightOf(today(null)), '2026-10-03');
  });

  test('today settling without sleep is not "nothing scored yet"', () {
    Map<String, dynamic> st(Map<String, Object?> s) => {'status': s};
    expect(
        settledWithoutSleepOf(
            st({'overnight_day': '2026-10-04', 'overnight_slept': false})),
        isTrue);
    expect(
        settledWithoutSleepOf(
            st({'overnight_day': '2026-10-04', 'overnight_slept': true})),
        isFalse);
    expect(
        settledWithoutSleepOf(
            st({'overnight_day': null, 'overnight_slept': false})),
        isFalse,
        reason: 'nothing ever settled');
  });

  group('off the store', () {
    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await LocalDb.close();
      LocalDb.dbName = 'wearable_truthful_test.db';
      await databaseFactory.deleteDatabase(
          p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
      await LocalDb.upsertDevice(id: _ring, adapterId: 'oura');
    });
    tearDown(LocalDb.close);

    test('the newest reading is this device\'s own', () async {
      expect(await LocalDb.newestReadingSec(_ring), isNull);
      final db = await LocalDb.instance;
      for (final (id, ts) in [(_ring, 1000), (_ring, 3000), ('other', 9000)]) {
        await db.insert('decoded_onehz',
            {'device_id': id, 'ts_ms': ts * 1000, 'rec_ts': ts, 'counter': 0});
      }
      expect(await LocalDb.newestReadingSec(_ring), 3000);
    });

    test('served rows: the active wearable\'s only', () async {
      expect(await rowsServedLately(_ring), isNull);
      await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
      expect(await rowsServedLately(_ring), isEmpty);
      expect(await rowsServedLately('other'), isNull);
    });
  });
}
