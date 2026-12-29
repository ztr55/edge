// An Oura ring sends a step count per activity record. A day's are summed, a
// record read twice counts once, and the day's steps are the ring's or the
// phone's, whichever counted more, never both added.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/oura_link.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/compute/inputs/oura_inputs.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';
const _day = '2026-10-04';
const _profile = Profile(ageYears: 32, weightKg: 72, heightCm: 176, sex: 'm');

int _at(int h, [int m = 0, int s = 0]) =>
    DateTime(2026, 10, 4, h, m, s).millisecondsSinceEpoch ~/ 1000;

List<int> _u32(int v) =>
    [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff];
List<int> _frame(int tag, List<int> payload) =>
    [tag, payload.length, ...payload];
final int _origin = _at(0) - 86400;
int _ds(int unix) => (unix - _origin) * 10;
List<int> _event(int tag, int unix, List<int> body) =>
    _frame(tag, [..._u32(_ds(unix)), ...body]);

/// The ring's clock record. [off] seconds between its clock and the truth.
List<int> _clock(int unix, {int off = 0}) =>
    _event(0x42, unix, [..._u32(unix + off), 0, 0, 0, 0, 2]);
List<int> _steps(int end, int steps, {int minutes = 2}) =>
    _event(0x50, end, [steps, ...List.filled(minutes, 38)]);

Future<void> _sync(List<List<int>> events) {
  var served = false;
  return OuraLink.instance.ingestForTest(_ring, List.filled(16, 1), (_, w) {
    if (w[0] == 0x2f && w[2] == 0x2b) {
      return [_frame(0x2f, [0x2c, ...List.filled(15, 7)])];
    }
    if (w[0] == 0x2f && w[2] == 0x2d) return [_frame(0x2f, [0x2e, 0])];
    if (w[0] != 0x10) return const [];
    final batch = served ? const <List<int>>[] : events;
    served = true;
    return [...batch, _frame(0x11, [batch.length, 0, 0, 0, 0, 0])];
  }, nowSeconds: () => _at(20));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDb.close();
    LocalDb.dbName = 'oura_steps_test.db';
    await databaseFactory.deleteDatabase(
        p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    await LocalDb.upsertDevice(id: _ring, adapterId: 'oura', remoteId: 'AA:07');
    await LocalDb.setCursor(kActiveWearableCursor, _ring);
    await LocalDb.setCursor(wearableEnabledCursor('oura'), '1');
  });
  tearDown(LocalDb.close);

  Future<int?> sum([String day = _day]) async =>
      ouraStepSum(_ring, await LocalDb.observationsForDay(day));

  // A walk of three records, and one without a step after it.
  final walk = [
    _clock(_at(15)),
    _steps(_at(16, 20), 120),
    _steps(_at(16, 22), 150),
    _steps(_at(16, 24), 130),
    _steps(_at(16, 37), 0, minutes: 13),
  ];

  test("a day's records add up; none is stored for no steps", () async {
    await _sync(walk);
    expect(await sum(), 400);
    final rows = await LocalDb.observationsForDay(_day);
    expect(rows, hasLength(3));
    expect(rows.every((r) => r['key'] == 'steps' && r['vendor_key'] == null),
        isTrue);
  });

  test('a record read again counts once, under a moved clock too', () async {
    // From the start of the ring's history again, as after a lost bookmark.
    Future<void> again(List<List<int>> events) async {
      await LocalDb.deleteCursor('oura_cursor_ds:$_ring');
      await _sync(events);
    }

    await _sync(walk);
    await again(walk);
    expect(await sum(), 400);
    await again([_clock(_at(15), off: 2), ...walk.skip(1)]);
    expect((await LocalDb.observationsForDay(_day)).length, 6);
    expect(await sum(), 400);
  });

  test('records of a minute each are not taken for one', () async {
    await _sync([
      _clock(_at(15)),
      _steps(_at(16, 1), 80, minutes: 1),
      _steps(_at(16, 2), 60, minutes: 1),
    ]);
    expect(await sum(), 140);
  });

  test('a record that ends at midnight stays on its day', () async {
    await _sync([_clock(_at(-2)), _steps(_at(0, 0, 5), 60)]);
    expect(await sum('2026-10-03'), 60);
    expect(await sum(), isNull);
  });

  test('another device on the same day is not in it', () async {
    await _sync(walk);
    expect(ouraStepSum('other', await LocalDb.observationsForDay(_day)), isNull);
  });

  test('the timeline lists the day once', () async {
    await _sync(walk);
    final rows = await timelineObservations(
        await LocalDb.observationsForDay(_day),
        date: _day);
    expect(rows.single['value'], 400);
  });

  group('the day', () {
    Future<Map> derive({int phone = 0}) async {
      final batch = (await LocalDb.instance).batch();
      for (var t = _at(8); t < _at(19); t += 300) {
        batch.insert('decoded_onehz', {
          'device_id': _ring, 'device_family': 'oura', 'source': 'oura',
          'ts_ms': t * 1000, 'rec_ts': t, 'counter': 0, 'hr': 70, //
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
      if (phone > 0) {
        await LocalDb.addLiveCoverage(_at(10), _at(11), phone, _day,
            source: LocalDb.kStepSourcePhone);
      }
      await DerivationEngine().runDays(_profile, {_day}, force: true);
      return jsonDecode(
          (await LocalDb.dayResult(_day))!['payload_json'] as String) as Map;
    }

    test("the ring's count is the day's steps", () async {
      await _sync(walk);
      expect(((await derive())['steps'] as Map)['value'], 400);
      final cell = (await dayCells(_day))!['steps']!;
      expect((cell['value'], cell['class']), (400, 'ours'));
    });

    test('beside the phone the larger one counts, never both', () async {
      await _sync(walk);
      final more = (await derive(phone: 3000))['steps'] as Map;
      expect((more['value'], more['wearable_measured']), (3000, 400));
    });

    test('a phone that counted less leaves it at the ring', () async {
      await _sync(walk);
      expect(((await derive(phone: 200))['steps'] as Map)['value'], 400);
    });
  });
}
