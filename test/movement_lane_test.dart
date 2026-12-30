// The movement lane under "Through the night": there when a device named levels, from
// bedtime on, with a missing stretch drawn as missing.

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _bed = DateTime(2026, 5, 19, 22, 40).millisecondsSinceEpoch ~/ 1000;
final _midnight = DateTime(2026, 5, 20).millisecondsSinceEpoch ~/ 1000;

/// A night of 20 bars and 2 minutes.
final int _up = _bed + 20 * 300 + 120;

SleepData _data({List<int?>? levels, bool lines = true}) => SleepData(
      day: '2026-05-20',
      night: {
        'in_bed_only': true,
        'in_bed_min': (_up - _bed) ~/ 60,
        'onset_ts': _bed,
        'wake_ts': _up,
        if (levels != null)
          'movement_night': {
            'method': 'device_levels_30s',
            'start_ts': _bed,
            'end_ts': _up,
            'bar_sec': 300,
            'levels': levels,
          },
      },
      // As the screen gets them: one calendar day, so from midnight on.
      timeline: {
        if (lines)
          'hr': [
            for (var t = _midnight; t <= _up; t += 60) {'t': t, 'v': 52 + t ~/ 60 % 5},
          ],
      },
    );

Future<void> _pump(WidgetTester t, SleepData d,
    {String lang = 'en', double scale = 1, double width = 390}) async {
  t.view.physicalSize = Size(width * 3, 5200 * 3 * scale);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    locale: Locale(lang),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: buildTheme(Brightness.light),
    builder: (c, child) => MediaQuery(
      data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
      child: child!,
    ),
    home: SleepDetail(data: d),
  ));
  await t.pumpAndSettle();
}

Finder get _lane => find.byWidgetPredicate(
    (w) => w is CustomPaint && w.painter is MovementLane);
MovementLane _painter(WidgetTester t) =>
    t.widget<CustomPaint>(_lane).painter! as MovementLane;

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final levels = <int?>[
    3, 1, 0, 0, 0, 2, 0, 0, null, null, 0, 0, 1, 0, 0, 0, 0, 0, 0, 2, 3, //
  ];

  testWidgets('covers the night from bedtime to waking', (t) async {
    await _pump(t, _data(levels: levels));
    final bars = _painter(t).bars;
    expect([for (final b in bars) b.$3], levels);
    expect(bars.first.$1, 0);
    expect(bars.last.$2, 1, reason: 'the short last bar ends at waking');
    for (var i = 1; i < bars.length; i++) {
      expect(bars[i].$1, closeTo(bars[i - 1].$2, 1e-9));
    }
    // It sits under the lines and is as wide as they are.
    final lines = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is NightStack);
    expect(t.getSize(_lane).width, t.getSize(lines).width);
    expect(t.getTopLeft(_lane).dy, t.getBottomLeft(lines).dy);
    expect(t.getTopLeft(_lane).dx, t.getTopLeft(lines).dx);
  });

  testWidgets('no levels, no lane and no word of it', (t) async {
    await _pump(t, _data());
    expect(_lane, findsNothing);
    expect(find.textContaining('Movement'), findsNothing);
  });

  testWidgets('stands alone when nothing else was recorded', (t) async {
    await _pump(t, _data(levels: levels, lines: false));
    expect(_lane, findsOneWidget);
    expect(find.text('No overnight signal lines'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('names a missing stretch', (t) async {
    await _pump(t, _data(levels: levels));
    expect(find.text('Not recorded'), findsOneWidget);
  });

  testWidgets('names none when there is none', (t) async {
    await _pump(t, _data(levels: [for (final x in levels) x ?? 0]));
    expect(find.text('Not recorded'), findsNothing);
  });

  testWidgets('the slider reads the level, and a dash or no record in a hole',
      (t) async {
    await _pump(t, _data(levels: levels));
    final s = t.widget<Scrubber>(find.byWidgetPredicate(
        (w) => w is Scrubber && w.label == 'Through the night'));
    String at(int bar) => s.describe((bar * 300 + 150) / (_up - _bed));
    expect(at(0), contains('Movement Active'));
    expect(at(1), contains('Movement Restless'));
    expect(at(2), contains('Movement Still'));
    expect(at(5), contains('Movement Tossing'));
    expect(at(8), contains('Movement No record'));
    expect(s.describe(1), contains('Movement Active'), reason: 'at waking');
  });

  testWidgets('stretches that touch are one mark, still and missing', (t) async {
    // 90 stretches on 326 points: hardly an edge on a whole pixel.
    final lane = MovementLane([
      for (var i = 0; i < 90; i++)
        (i / 90, (i + 1) / 90, i >= 40 && i < 55 ? null : (i == 20 ? 3 : 0)),
    ], const P(false));
    const size = Size(326, MovementLane.height);
    await t.runAsync(() async {
      final rec = ui.PictureRecorder();
      final cv = Canvas(rec)..drawColor(const Color(0xFFFFFFFF), BlendMode.src);
      lane.paint(cv, size);
      final img = await rec.endRecording().toImage(326, 44);
      final px = (await img.toByteData())!;
      Set<int> row(int y, int from, int to) =>
          {for (var x = from; x < to; x++) px.getUint32((y * 326 + x) * 4)};
      const foot = 44 - 6 - 1;
      expect(row(foot, 1, 72), hasLength(1), reason: 'before the bar');
      expect(row(foot, 77, 144), hasLength(1), reason: 'after it');
      expect(row(foot, 200, 325), hasLength(1), reason: 'after the hole');
      expect(row(20, 146, 199), hasLength(1), reason: 'the missing block');
      expect(row(foot, 146, 199), row(20, 146, 199), reason: 'no line in it');
      expect(row(foot, 1, 72), isNot(row(20, 1, 72)), reason: 'still has a line');
    });
  });

  testWidgets('a level never fills a stage or a number', (t) async {
    await _pump(t, _data(levels: levels));
    expect(find.text('Hypnogram'), findsNothing);
    expect(find.textContaining('%'), findsNothing);
  });

  for (final lang in ['de', 'en', 'es', 'fr', 'hi', 'pt', 'ru', 'th', 'zh']) {
    testWidgets('$lang fits a narrow phone at large text', (t) async {
      await _pump(t, _data(levels: levels), lang: lang, scale: 1.3, width: 320);
      expect(t.takeException(), isNull);
      expect(_lane, findsOneWidget);
    });
  }
}
