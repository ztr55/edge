// What an Oura ring says about itself at a sync is kept and shown on its page:
// firmware, model, and which of its measuring features are switched on.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/oura_link.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/profile/devices.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart' show SetRow;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';
const _now = 1786000000;

List<int> _f(int tag, List<int> payload) => [tag, payload.length, ...payload];

/// A ring that answers everything but, when not [talkative], the battery.
List<List<int>> _answer(List<int> v, {bool talkative = true}) => switch (v) {
      [0x2f, _, 0x2b, ...] => [_f(0x2f, [0x2c, ...List.filled(15, 7)])],
      [0x2f, _, 0x2d, ...] => [_f(0x2f, [0x2e, 0])],
      [0x2f, _, 0x01, ...] => [_f(0x2f, [0x02, 1, 0x02, 5, 0x04, 6])],
      [0x2f, _, 0x20, final id] => [_f(0x2f, [0x21, id, id == 2 ? 1 : 0, 0, 0, 0])],
      [0x08, ...] => [_f(0x09, [2, 1, 0, 2, 1, 3, 1, 0, 1, 9, 3, 41])],
      [0x0c, ...] => talkative ? [_f(0x0d, [57, 0, 0])] : const [],
      [0x18, _, 0x18, ...] => [_f(0x19, [0, ...'COR_05'.codeUnits, 0, 0])],
      [0x18, _, 0x28, ...] => [_f(0x19, [0, 1, 0, 0, 0, 10, 0, 0, 0, 4])],
      [0x10, ...] => [_f(0x11, [0, 0, 0, 0, 0, 0])],
      _ => const [],
    };

Future<void> _sync({bool talkative = true}) => OuraLink.instance.ingestForTest(
      _ring,
      List.filled(16, 1),
      (_, v) => _answer(v, talkative: talkative),
      nowSeconds: () => _now,
      timeouts: const Duration(milliseconds: 100),
      capabilityTimeout: const Duration(milliseconds: 100),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_ring_info_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
  });
  tearDown(LocalDb.close);

  test('the answers are kept; a sync that got fewer keeps the rest', () async {
    expect(await ouraRingInfo(_ring), isNull);
    await _sync();
    const all = {
      'firmware': '2.1.3',
      'battery': 57,
      'features': {'2': 1, '4': 0},
      'hardware': 'COR_05',
      'size': 10,
      'at': _now,
    };
    expect(await ouraRingInfo(_ring), all);
    final row = (await (await LocalDb.instance).query('device')).single;
    expect(row['battery_pct'], 57);
    await _sync(talkative: false);
    expect(await ouraRingInfo(_ring), all);
  });

  testWidgets('its page says what is on and what is off', (t) async {
    t.view.physicalSize = const Size(411, 3000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    Future<void> open(Map<String, dynamic>? info) => t.pumpWidget(MaterialApp(
          locale: const Locale('de'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: DeviceDetailView(
            const HealthSource(
              name: 'Oura',
              kind: 'Oura Ring',
              tier: null,
              icon: Icons.circle_outlined,
              connected: false,
              deviceId: _ring,
              family: 'oura',
              batteryPct: 57,
            ),
            ringInfo: info,
          ),
        ));
    Finder value(String label, String text) => find.descendant(
        of: find.widgetWithText(SetRow, label), matching: find.text(text));

    await open({
      'firmware': '2.1.3',
      'hardware': 'COR_05',
      'size': 10,
      'features': {'2': 1, '4': 0, '8': 9, '13': 1},
    });
    await t.pump();
    expect(value('Firmwareversion', '2.1.3'), findsOneWidget);
    expect(value('Akku', '57%'), findsOneWidget);
    expect(value('Modell', 'Oura Ring 5'), findsOneWidget);
    expect(value('Modell', 'Größe 10'), findsOneWidget);
    expect(value('Puls am Tag', 'Automatisch'), findsOneWidget);
    expect(value('Blutsauerstoff', 'Aus'), findsOneWidget);
    expect(value('Ruhepuls', 'Unbekannt'), findsOneWidget);
    expect(find.text('Puls beim Training'), findsNothing);

    await open(null);
    await t.pump();
    expect(value('Firmwareversion', 'Nicht verfügbar'), findsOneWidget);
    expect(find.text('Was der Ring misst'), findsNothing);
    // The page's own reads: let their database timers run out.
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 11));
  });
}
