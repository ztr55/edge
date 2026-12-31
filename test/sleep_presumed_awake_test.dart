// When the estimate of the time asleep calls its wearer awake, under "Through the
// night": a strip of the movement lane on the night's own clock, named as presumed,
// told apart from a hole in the recording, and gone where Settings hides estimates.

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/vendor_sleep.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 22:40 to 6:41 and 10 s: 96 bars, and one of a minute and 10 s.
final _bed = DateTime(2026, 5, 19, 22, 40).millisecondsSinceEpoch ~/ 1000;
final int _up = _bed + 481 * 60 + 10;

/// Awake in bed for 20 minutes, from 23:50 to 0:15, and for the last 10 minutes.
final _awake = [
  (_bed, _bed + 1200),
  (_bed + 4200, _bed + 5700),
  (_up - 10 - 600, _up - 10),
];

/// The bars of the night, bars 40 to 42 missing.
final _levels = <int?>[
  for (var i = 0; i < 97; i++)
    i >= 40 && i < 43 ? null : (i < 4 || i == 14 || i > 94 ? 2 : 0),
];

SleepData _data({
  List<(int, int)>? awake,
  bool estimate = true,
  bool own = false,
  bool movement = true,
}) =>
    SleepData(
      day: '2026-05-20',
      night: {
        if (own) ...{
          'duration_min': 412,
          'sleep_source': 'vendor_staged',
        } else ...{
          'in_bed_only': true,
          'sleep_source': kDeviceBedtimeNightSource,
        },
        'in_bed_min': 481,
        'onset_ts': _bed,
        'wake_ts': _up,
        if (movement)
          'movement_night': {
            'start_ts': _bed,
            'end_ts': _up,
            'bar_sec': 300,
            'levels': _levels,
          },
        if (estimate)
          'sleep_estimate': {
            'method': 'device_movement_30s',
            'start_ts': _bed,
            'end_ts': _up,
            'in_bed_sec': _up - _bed,
            'asleep_sec': 420 * 60,
            'awake_sec': 61 * 60,
            'unknown_sec': 0,
            'efficiency_pct': 87.3,
            if (awake != null)
              'awake_stretches': [
                for (final (a, b) in awake) {'start_ts': a, 'end_ts': b},
              ],
          },
      },
      timeline: {
        'hr': [
          for (var t = _bed; t <= _up; t += 60) {'t': t, 'v': 52 + t ~/ 60 % 5},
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
Scrubber _slider(WidgetTester t) => t.widget<Scrubber>(find.byWidgetPredicate(
    (w) => w is Scrubber && w.label == 'Through the night'));
Finder get _uncertain => find.textContaining('single awake times');

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  testWidgets('are marked at their own times, across midnight too', (t) async {
    await _pump(t, _data(awake: _awake));
    final marks = _painter(t).awake;
    expect(marks, hasLength(3));
    for (final (i, (from, to)) in _awake.indexed) {
      expect(marks[i].$1, closeTo((from - _bed) / (_up - _bed), 1e-9));
      expect(marks[i].$2, closeTo((to - _bed) / (_up - _bed), 1e-9));
    }
    // The clock of the bars above them: the second begins with the 14th bar.
    expect(marks[1].$1, closeTo(_painter(t).bars[14].$1, 1e-9));
    // And of the heart rate: as wide, and at the same place.
    final lines = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is NightStack);
    expect(t.getSize(_lane).width, t.getSize(lines).width);
    expect(t.getTopLeft(_lane).dx, t.getTopLeft(lines).dx);
    expect(t.getSize(_lane).height,
        MovementLane.height + MovementLane.awakeHeight);
    expect(find.text('Presumably awake'), findsNWidgets(2),
        reason: 'the legend, and the panel at waking');
    expect(find.text('Not recorded'), findsOneWidget, reason: 'beside it');
    expect(_uncertain, findsOneWidget);
  });

  testWidgets('the slider says so inside one and nothing outside', (t) async {
    await _pump(t, _data(awake: _awake));
    bool at(int sec) => _slider(t)
        .describe((sec - _bed) / (_up - _bed))
        .contains('Presumably awake');
    expect(at(_bed), isTrue);
    expect(at(_awake[0].$2 - 30), isTrue);
    expect(at(_awake[0].$2 + 30), isFalse);
    expect(at(_awake[1].$1 - 30), isFalse);
    expect(at(_awake[1].$1 + 30), isTrue);
    expect(at(_awake[1].$2 + 30), isFalse);
    expect(at(_bed + 41 * 300 + 150), isFalse, reason: 'in the hole');
    expect(at(_up), isTrue, reason: 'past the last whole half minute');
  });

  testWidgets('the panel says it at the cursor and keeps its size', (t) async {
    await _pump(t, _data(awake: _awake));
    final panel = find.byKey(ChartPanel.panelKey).last;
    String note() => t
        .widget<Text>(find.descendant(
            of: panel, matching: find.byKey(ChartPanel.noteKey)))
        .data!;
    expect(note(), 'Presumably awake', reason: 'at waking');
    final size = t.getSize(panel);
    _slider(t).onChanged((_awake[1].$1 + 600 - _bed) / (_up - _bed));
    await t.pumpAndSettle();
    expect(note(), 'Presumably awake');
    expect(t.getSize(panel), size);
    _slider(t).onChanged(.5);
    await t.pumpAndSettle();
    expect(note().trim(), isEmpty);
    expect(t.getSize(panel), size);
  });

  testWidgets('one at waking is not claimed when the night ends asleep',
      (t) async {
    await _pump(t, _data(awake: [_awake[0]]));
    expect(find.text('Presumably awake'), findsOneWidget, reason: 'the legend');
    expect(_slider(t).describe(1), isNot(contains('Presumably awake')));
  });

  testWidgets('hidden with the estimate, at once', (t) async {
    await _pump(t, _data(awake: _awake));
    WearableDisplay.instance.setShowEstimates(false);
    await t.pumpAndSettle();
    expect(_painter(t).awake, isEmpty);
    expect(t.getSize(_lane).height, MovementLane.height);
    expect(find.text('Presumably awake'), findsNothing);
    expect(_uncertain, findsNothing);
    expect(_slider(t).describe(0), isNot(contains('Presumably')));
    WearableDisplay.instance.setShowEstimates(true);
    await t.pumpAndSettle();
    expect(_painter(t).awake, hasLength(3));
  });

  for (final (what, night) in [
    ('stored without them', _data()),
    ('awake at no time', _data(awake: [])),
    ('without an estimate', _data(estimate: false)),
    ('with a time asleep of its own', _data(awake: _awake, own: true)),
  ]) {
    testWidgets('a night $what is as before', (t) async {
      await _pump(t, night);
      expect(_painter(t).awake, isEmpty);
      expect(t.getSize(_lane).height, MovementLane.height);
      expect(find.textContaining('Presumably'), findsNothing);
      expect(_uncertain, findsNothing);
      expect(find.byKey(ChartPanel.noteKey), findsNothing);
      expect(_slider(t).describe(0), isNot(contains('Presumably')));
    });
  }

  testWidgets('no movement lane, no marks and no word of them', (t) async {
    await _pump(t, _data(awake: _awake, movement: false));
    expect(_lane, findsNothing);
    expect(find.textContaining('Presumably'), findsNothing);
    expect(_uncertain, findsNothing);
    expect(find.text('ASLEEP'), findsOneWidget);
  });

  test('a broken stretch is left out', () {
    final d = _data(awake: _awake);
    (d.night['sleep_estimate'] as Map)['awake_stretches'] = [
      'x', null, {}, {'start_ts': _bed}, {'start_ts': _bed + 60, 'end_ts': _bed},
      {'start_ts': _bed, 'end_ts': _bed + 600}, //
    ];
    expect(d.presumedAwake, [(_bed, _bed + 600)]);
    (d.night['sleep_estimate'] as Map)['awake_stretches'] = 'x';
    expect(d.presumedAwake, isEmpty);
  });

  testWidgets('a hole runs on through the strip, and is no mark', (t) async {
    const h = MovementLane.height + MovementLane.awakeHeight;
    const p = P(false);
    final lane = MovementLane(
        const [(0, .5, 0), (.5, .75, null), (.75, 1, 0)], p,
        awake: const [(.25, .4), (.9, .9001)]);
    await t.runAsync(() async {
      final rec = ui.PictureRecorder();
      final cv = Canvas(rec)..drawColor(p.card, BlendMode.src);
      lane.paint(cv, const Size(400, h));
      final img = await rec.endRecording().toImage(400, h.round());
      final px = (await img.toByteData())!;
      int at(int x, int y) => px.getUint32((y * 400 + x) * 4);
      int rgba(Color c) => c.toARGB32() << 8 & 0xffffffff | 0xff;
      const strip = 48; // rows 44 to 52
      expect(at(130, strip), rgba(MovementLane.awakeInk(p)));
      expect(at(250, strip), rgba(p.card2), reason: 'not recorded');
      expect(at(50, strip), rgba(p.card), reason: 'asleep, or awake for less');
      expect(at(360, strip), rgba(MovementLane.awakeInk(p)),
          reason: 'a short one is still a pixel wide');
      expect(at(130, 20), rgba(p.card), reason: 'the bars stay free');
    });
  });

  for (final lang in ['de', 'en', 'es', 'fr', 'hi', 'pt', 'ru', 'th', 'zh']) {
    testWidgets('$lang fits a narrow phone at large text', (t) async {
      await _pump(t, _data(awake: _awake), lang: lang, scale: 1.3, width: 320);
      expect(t.takeException(), isNull);
      expect(_painter(t).awake, hasLength(3));
    });
  }
}
