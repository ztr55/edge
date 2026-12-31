// The lines of "Through the night" start at bedtime. A timeline is one calendar day,
// so a night that began before midnight has its first hours in the day before.

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/data/local_repository_impl.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/process_tz.dart';

const _day = '2026-05-20', _before = '2026-05-19';
int _sec(DateTime t) => t.millisecondsSinceEpoch ~/ 1000;
final int _midnight = _sec(DateTime(2026, 5, 20));
final int _wake = _sec(DateTime(2026, 5, 20, 6, 30));

/// A value per 5 minutes over [from, to).
List<Map<String, num>> _line(int from, int to, num v) =>
    [for (var t = from; t < to; t += 300) {'t': t, 'v': v}];

/// A day's timeline as the repository serves it: its own calendar day.
Map<String, dynamic> _timeline(String day,
        {String? family = 'gen4', String? served, num v = 50}) =>
    {
      for (final (i, k) in ['hr', 'hrv', 'resp', 'skin_temp'].indexed)
        k: _line(localDayStartSec(served ?? day)!, localDayEndSec(served ?? day)!,
            v + i),
      'date': served ?? day,
      'day_start': localDayStartSec(served ?? day),
      'device_family': ?family,
      'highs': {'avg_hr': {'v': v}},
    };

class _Repo extends LocalRepository {
  _Repo({required this.onset, required this.timelines, this.today = '2026-05-22'});
  final int onset;
  final String today;

  /// By day; a function so a read can fail.
  final Map<String, Map<String, dynamic> Function()> timelines;
  final asked = <String>[];

  @override
  Future<Map<String, dynamic>> getToday() async => {
        'status': {'today_day': today},
      };
  @override
  Future<List<String>> availableDays() async => [today, _day, _before];
  @override
  Future<Map<String, dynamic>> getDaySleepV2(String date) async => {
        'duration_min': (_wake - onset) ~/ 60,
        'in_bed_min': (_wake - onset) ~/ 60,
        'onset_ts': onset,
        'wake_ts': _wake,
      };
  @override
  Future<Map<String, dynamic>> getDayTimeline(String date) async {
    asked.add(date);
    return timelines[date]?.call() ?? const {};
  }

  @override
  Future<Map<String, dynamic>> getInsights() async => {};
  @override
  Future<Map<String, dynamic>> getChart(String metric,
          {int? from, int? to, Set<String> signals = const {}}) async =>
      {};
  @override
  Future<List<Map<String, dynamic>>> sleepWindows(
          {int days = 60, String? before}) async =>
      [];
}

List<int> _times(SleepData d, String key) =>
    [for (final e in d.timeline[key] as List) (e as Map)['t'] as int];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final bed = _sec(DateTime(2026, 5, 19, 22, 40));

  Future<(SleepData, _Repo)> load(
      {int? onset, Map<String, dynamic> Function()? before, Map<String, dynamic>? own}) async {
    final repo = _Repo(onset: onset ?? bed, timelines: {
      _day: () => own ?? _timeline(_day),
      _before: before ?? () => _timeline(_before, v: 60),
    });
    return (await SleepData.load(repo, want: _day), repo);
  }

  test('a night from before midnight has its lines from bedtime on', () async {
    final (d, _) = await load();
    final own = _timeline(_day);
    for (final k in ['hr', 'hrv', 'resp']) {
      final t = _times(d, k);
      expect(t.first, inInclusiveRange(bed, bed + 299), reason: k);
      expect(t.where((x) => x < _midnight), hasLength(16), reason: k);
      // Each time once, in order, and the day's own points as they were.
      expect(t, [...t.toSet()]..sort(), reason: k);
      expect((d.timeline[k] as List).skip(16), own[k], reason: k);
    }
    expect((d.timeline['hr'] as List).first['v'], 60);
    expect(d.timeline['highs'], own['highs']);
    expect((d.timeline['date'], d.timeline['day_start']), (_day, _midnight));
  });

  test('skin temperature is not carried over: its zero is the day\'s own', () async {
    final (d, _) = await load();
    expect(d.timeline['skin_temp'], _timeline(_day)['skin_temp']);
  });

  test('a night from after midnight reads no second day', () async {
    for (final onset in [_midnight, _midnight + 1800]) {
      final (d, repo) = await load(onset: onset);
      expect(repo.asked, [_day]);
      expect(d.timeline, _timeline(_day));
    }
  });

  test('another device, or an unknown one, the day before: nothing of it',
      () async {
    for (final f in ['garmin', null]) {
      final (d, _) = await load(before: () => _timeline(_before, family: f));
      expect(d.timeline, _timeline(_day), reason: '$f');
    }
    // A day of several devices names none.
    final own = _timeline(_day, family: null);
    final (d, repo) =
        await load(own: own, before: () => _timeline(_before, family: null));
    expect((d.timeline, repo.asked.length), (own, 1));
  });

  test('no day before, an empty one, a failing read: as without it', () async {
    for (final before in <Map<String, dynamic> Function()>[
      () => const {},
      () => {
            ..._timeline(_before),
            for (final k in ['hr', 'hrv', 'resp']) k: const [],
          },
      () => throw const FormatException('database is locked'),
      // A read that served some other day.
      () => {..._timeline(_before), 'date': '2026-05-17'},
    ]) {
      final (d, _) = await load(before: before);
      for (final k in ['hr', 'hrv', 'resp', 'skin_temp']) {
        expect(d.timeline[k], _timeline(_day)[k]);
      }
    }
  });

  test('a day that starts early at the seam is not doubled', () async {
    // The day's own line begins at 23:50 already.
    final own = _timeline(_day);
    own['hr'] = [..._line(_midnight - 600, _midnight, 50), ...own['hr'] as List];
    final (d, _) = await load(own: own);
    final t = _times(d, 'hr');
    expect(t, [...t.toSet()]..sort());
    expect(t.where((x) => x < _midnight), hasLength(16));
  });

  test('a today still without a row goes by the day that was served', () async {
    // Asked for the 21st, the repository answers with the 20th.
    final repo = _Repo(onset: bed, today: '2026-05-21', timelines: {
      '2026-05-21': () => _timeline('2026-05-21', served: _day),
      _before: () => _timeline(_before, v: 60),
    });
    final d = await SleepData.load(repo, want: '2026-05-21');
    expect(repo.asked, ['2026-05-21', _before]);
    expect(_times(d, 'hr').first, lessThan(bed + 300));
  });

  group('drawn', () {
    Future<void> pump(WidgetTester t, SleepData d) async {
      t.view.physicalSize = const Size(390 * 3, 5200 * 3);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(MaterialApp(
          theme: buildTheme(Brightness.light), home: SleepDetail(data: d)));
      await t.pumpAndSettle();
    }

    Scrubber night(WidgetTester t) => t.widget<Scrubber>(find.byWidgetPredicate(
        (w) => w is Scrubber && w.label == 'Through the night'));

    testWidgets('the lane fills the chart, its range and the cursor with it',
        (t) async {
      final (d, _) = (await t.runAsync(load))!;
      await pump(t, d);
      final stack = t
          .widget<CustomPaint>(find.byWidgetPredicate(
              (w) => w is CustomPaint && w.painter is NightStack))
          .painter as NightStack;
      for (final lane in stack.series.take(3)) {
        expect(lane.first, isNotNull);
        expect(lane.last, isNotNull);
      }
      expect(find.textContaining('50–60'), findsOneWidget);
      // 23:00, an hour before the woken day.
      final at = (_midnight - 3600 - bed) / (_wake - bed);
      expect(night(t).describe(at), contains('Heart rate 60 bpm'));
      expect(night(t).describe(at), contains('Temp (rel.) No record'));
    });

    testWidgets('without the day before it is drawn as it was', (t) async {
      final (d, _) = (await t.runAsync(() => load(before: () => const {})))!;
      await pump(t, d);
      final at = (_midnight - 3600 - bed) / (_wake - bed);
      expect(night(t).describe(at), contains('Heart rate No record'));
      expect(t.takeException(), isNull);
    });
  });

  group('off the stored days', () {
    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await LocalDb.close();
      LocalDb.dbName = 'sleep_evening_lines_test.db';
      await databaseFactory.deleteDatabase(
          p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
    });
    tearDown(LocalDb.close);

    Future<void> store(String day, int onset, int wake, {String? family = 'gen5'}) =>
        LocalDb.putDayResult(
          dayId: day,
          algoVersion: 100,
          payloadJson: jsonEncode({
            'date': day,
            'device_family': family,
            'sleep': {
              'window': {
                'value': {'onset_ms': onset * 1000, 'offset_ms': wake * 1000},
              },
              'accounting': {'value': {'tst_sec': wake - onset}},
            },
            'series': {
              'hr_curve': _line(localDayStartSec(day)!, localDayEndSec(day)!, 55),
            },
          }),
          windowJson: '{}',
        );

    // The night over a clock change, both ways: the day before is 24 h long, the
    // woken one is not; and the night after it, where the day before is not.
    for (final (night, what) in [
      (DateTime(2026, 3, 28, 23), 'into the short day'),
      (DateTime(2026, 3, 29, 23), 'after the short day'),
      (DateTime(2026, 10, 24, 23), 'into the long day'),
      (DateTime(2026, 10, 25, 23), 'after the long day'),
    ]) {
      test('a clock change, $what', () async {
        setProcessTz('Europe/Berlin');
        addTearDown(() => setProcessTz(Platform.environment['TZ']));
        final onset = _sec(DateTime(night.year, night.month, night.day, 23));
        final wake = _sec(DateTime(night.year, night.month, night.day + 1, 7));
        final day = dayLabelOf(DateTime(night.year, night.month, night.day + 1));
        await store(dayLabelOf(night), onset - 86400, onset - 60000);
        await store(day, onset, wake);
        final d = await SleepData.load(
            LocalRepositoryImpl(getProfileMap: () => const {}),
            want: day);
        final t = _times(d, 'hr');
        expect(t.first, onset);
        expect(t.where((x) => x < localDayStartSec(day)!), hasLength(12));
        expect(t, [...t.toSet()]..sort());
      });
    }

    test('one day of the repository is still one day', () async {
      await store(_before, bed - 86400, bed - 60000);
      await store(_day, bed, _wake);
      final repo = LocalRepositoryImpl(getProfileMap: () => const {});
      final one = await repo.getDayTimeline(_day);
      expect((one['hr'] as List).first['t'], _midnight);
      expect(one['device_family'], 'gen5');
      final d = await SleepData.load(repo, want: _day);
      expect(_times(d, 'hr').first, bed);
    });
  });
}
