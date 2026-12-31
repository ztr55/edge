// The estimate of the time asleep on Sleep, for a night of time in bed only: marked,
// rounded, adding up to the time in bed, and gone where Settings hides estimates.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/vendor_sleep.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/locale_controller.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/ui2/profile/wearable_numbers.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/bundled_fonts.dart';

final _bed = DateTime(2026, 5, 19, 22, 40).millisecondsSinceEpoch ~/ 1000;

/// A night of [bed] minutes in bed, [asleep] and [unknown] of them.
SleepData _data(double bed, {double? asleep, double unknown = 0, bool own = false}) =>
    SleepData(
      day: '2026-05-20',
      night: {
        if (own) ...{
          'duration_min': 412,
          'efficiency': .91,
          'sleep_source': 'vendor_staged',
        } else ...{
          'in_bed_only': true,
          'sleep_source': kDeviceBedtimeNightSource,
        },
        'in_bed_min': bed.round(),
        'onset_ts': _bed,
        'wake_ts': _bed + (bed * 60).round(),
        if (asleep != null)
          'sleep_estimate': {
            'method': 'device_movement_30s',
            'start_ts': _bed,
            'end_ts': _bed + (bed * 60).round(),
            'in_bed_sec': (bed * 60).round(),
            'asleep_sec': (asleep * 60).round(),
            'awake_sec': ((bed - asleep - unknown) * 60).round(),
            'unknown_sec': (unknown * 60).round(),
            'efficiency_pct': 100 * asleep / bed,
          },
      },
      timeline: const {},
    );

Future<void> _pump(WidgetTester t, SleepData d,
    {String lang = 'en',
    double scale = 1,
    double width = 390,
    Brightness light = Brightness.light}) async {
  t.view.physicalSize = Size(width * 3, 5200 * 3 * scale);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    locale: Locale(lang),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: buildTheme(light),
    builder: (c, child) => MediaQuery(
      data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
      child: child!,
    ),
    home: SleepDetail(data: d),
  ));
  await t.pumpAndSettle();
}

Finder get _mark => find.text('Estimated sleep');

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs.ensureLoaded();
  });

  testWidgets('time in bed stays, asleep, awake and efficiency are marked',
      (t) async {
    await _pump(t, _data(463.4, asleep: 411.6));
    expect(find.text('Time in bed'), findsOneWidget);
    expect(find.text('7h 43m'), findsOneWidget);
    expect(_mark, findsOneWidget);
    // Over the values it speaks of, a line between it and the time in bed, and no
    // warning: it is there every night.
    expect(find.widgetWithText(Pill, 'Estimated'), findsNothing);
    double top(Finder f) => t.getTopLeft(f).dy;
    final line = find.byType(Divider).first;
    expect(top(line), greaterThan(t.getBottomLeft(find.text('Time in bed')).dy));
    expect(top(_mark), greaterThan(top(line)));
    expect(top(find.text('ASLEEP')), greaterThan(top(_mark)));
    expect(t.widget<Text>(_mark).style!.color, P.of(t.element(_mark)).ink2);
    for (final (label, value) in [
      ('ASLEEP', '6h 50m'), ('AWAKE', '55m'), ('EFFICIENCY', '89%'), //
    ]) {
      expect(find.text(label), findsOneWidget);
      expect(find.text(value), findsOneWidget, reason: label);
    }
    expect(find.textContaining('Lying awake quietly counts as sleep'),
        findsOneWidget);
    expect(find.textContaining('Not recorded'), findsNothing);
    // What the screen says about the night is still true beside it.
    expect(find.textContaining('no time asleep is shown'), findsNothing);
    expect(find.textContaining('The time asleep above is an estimate'),
        findsOneWidget);
    expect(find.textContaining('Only your time in bed is known'), findsNothing);
    expect(find.text('Total sleep'), findsNothing);
  });

  test('the parts add up to the time in bed, each within 7.5 minutes', () {
    for (var bed = 180.0; bed < 700; bed += 13.7) {
      for (var share = 0.0; share <= 1; share += .083) {
        for (final gone in [0.0, bed * .02, bed * .05]) {
          final asleep = (bed - gone) * share;
          final e = _data(bed, asleep: asleep, unknown: gone).sleepEstimate!;
          expect(e.asleep + e.awake + e.unknown,
              ((bed * 60).round() / 300).round() * 5);
          expect((e.asleep + e.awake + e.unknown - bed).abs(), lessThan(2.6));
          for (final x in [e.asleep, e.awake, e.unknown]) {
            expect(x % 5, 0);
            expect(x, greaterThanOrEqualTo(0));
          }
          expect((e.asleep - asleep).abs(), lessThan(2.6));
          expect((e.awake - (bed - gone - asleep)).abs(), lessThan(7.6));
        }
      }
    }
  });

  test('the percentage is off the exact figures', () {
    // 407.2 of 460 min rounds to 89 %; the minutes shown, 405 of 460, would give 88.
    expect(_data(460, asleep: 407.2).sleepEstimate!.percent, 89);
    expect(_data(460, asleep: 406.8).sleepEstimate!.percent, 88);
  });

  // Green from 85 %, red up to 74 %, orange in between. Off the rounded value, so that
  // number and colour never disagree.
  for (final light in Brightness.values) {
    for (final (asleep, shown, accent) in [
      (765, '85%', C.green), (761, '85%', C.green), //
      (759, '84%', C.orange), (671, '75%', C.orange),
      (669, '74%', C.red), (405, '45%', C.red),
    ]) {
      testWidgets('${light.name}: $asleep of 900 min, only efficiency is coloured',
          (t) async {
        await _pump(t, _data(900, asleep: asleep.toDouble()), light: light);
        final p = P.of(t.element(find.text(shown)));
        Color ink(String s) => t.widget<Text>(find.text(s)).style!.color!;
        expect(ink(shown), p.on(accent));
        final e = _data(900, asleep: asleep.toDouble()).sleepEstimate!;
        expect(ink(hm(e.asleep)), p.ink);
        expect(ink(hm(e.awake)), p.ink);
        // And in words, whatever the colour.
        expect(find.text('good from 85%'), findsOneWidget);
      });
    }
  }

  testWidgets('two short sentences explain it, in every language', (t) async {
    for (final l in AppLocalizations.supportedLocales) {
      final text = lookupAppLocalizations(l).sleepDetailEstimateExplain;
      expect(text.length, lessThan(90), reason: '$l');
      // Thai sets no full stop.
      expect(RegExp('[.।。]').allMatches(text).length, l.languageCode == 'th' ? 0 : 2,
          reason: '$l');
    }
    await _pump(t, _data(480, asleep: 420));
    expect(
        find.text('Estimated from your movement. Lying awake quietly counts as sleep.'),
        findsOneWidget);
  });

  testWidgets('a German duration brings its own full stop', (t) async {
    final lc = LocaleController.seed('de')..useForPresentation();
    addTearDown(lc.dispose);
    await _pump(t, _data(480, asleep: 420, unknown: 15), lang: 'de');
    expect(find.textContaining('Nicht aufgezeichnet: 15 Min.'), findsOneWidget);
    expect(find.textContaining('Min..'), findsNothing);
  });

  testWidgets('a stretch without data is named', (t) async {
    await _pump(t, _data(480, asleep: 420, unknown: 15));
    expect(find.textContaining('Not recorded: 15m.'), findsOneWidget);
    expect(find.text('45m'), findsOneWidget);
  });

  testWidgets('without an estimate the night is as before', (t) async {
    await _pump(t, _data(463.4));
    expect(_mark, findsNothing);
    for (final s in ['ASLEEP', 'AWAKE', 'EFFICIENCY']) {
      expect(find.text(s), findsNothing);
    }
    expect(find.textContaining('no time asleep is shown'), findsOneWidget);
    expect(find.textContaining('Only your time in bed is known'), findsOneWidget);
  });

  testWidgets('hidden estimates are hidden here too, at once', (t) async {
    await _pump(t, _data(463.4, asleep: 411.6));
    WearableDisplay.instance.setShowEstimates(false);
    await t.pumpAndSettle();
    expect(_mark, findsNothing);
    expect(find.text('6h 50m'), findsNothing);
    expect(find.textContaining('no time asleep is shown'), findsOneWidget);
    WearableDisplay.instance.setShowEstimates(true);
    await t.pumpAndSettle();
    expect(_mark, findsOneWidget);
  });

  for (final asleep in [null, 411.6]) {
    testWidgets('a time in bed says once that it has no stages, estimate: $asleep',
        (t) async {
      await _pump(t, _data(463.4, asleep: asleep));
      expect(find.text('No hypnogram for this night'), findsNothing);
      expect(find.textContaining('One was missing'), findsNothing);
      expect(find.text('No stage split for this night'), findsOneWidget);
      expect(find.textContaining('not enough to work out sleep stages yet'),
          findsOneWidget);
    });
  }

  testWidgets('a night asleep without a chart still says what was missing',
      (t) async {
    await _pump(t, _data(450, own: true));
    expect(find.text('No hypnogram for this night'), findsOneWidget);
  });

  testWidgets('a night with a time asleep of its own shows no estimate', (t) async {
    await _pump(t, _data(450, asleep: 300, own: true));
    expect(_mark, findsNothing);
    expect(find.text('6h 52m'), findsWidgets);
    expect(find.text('5h 00m'), findsNothing);
  });

  test('a broken estimate is none', () {
    for (final e in [
      'x', {}, {'in_bed_sec': 0, 'asleep_sec': 0, 'unknown_sec': 0, 'efficiency_pct': 0},
      {'in_bed_sec': 30000, 'asleep_sec': null, 'unknown_sec': 0, 'efficiency_pct': 5},
    ]) {
      final d = _data(500);
      d.night['sleep_estimate'] = e;
      expect(d.sleepEstimate, isNull);
    }
  });

  for (final lang in ['de', 'en', 'es', 'fr', 'hi', 'pt', 'ru', 'th', 'zh']) {
    testWidgets('$lang fits a narrow phone at large text', (t) async {
      await _pump(t, _data(480, asleep: 420, unknown: 15),
          lang: lang, scale: 1.3, width: 320);
      expect(t.takeException(), isNull);
    });
  }

  // The longest usual figures, in the real fonts: "10 Std. 45 Min." beside
  // "2 Std. 35 Min.".
  for (final lang in ['de', 'en', 'es', 'fr', 'hi', 'pt', 'ru', 'th', 'zh']) {
    for (final scale in [1.0, 1.3]) {
      testWidgets('$lang at $scale: no figure runs into the next', (t) async {
        final lc = LocaleController.seed(lang)..useForPresentation();
        addTearDown(lc.dispose);
        await t.runAsync(loadFonts);
        await _pump(t, _data(800, asleep: 645), lang: lang, scale: scale, width: 360);
        final values = [hm(645), hm(155), '81%'];
        final at = [for (final v in values) t.getRect(find.text(v))];
        final card = t.getRect(
            find.ancestor(of: find.text(values.last), matching: find.byType(Surface)));
        for (final (i, v) in values.indexed) {
          expect(at[i].right, lessThanOrEqualTo(card.right - S.x4), reason: v);
          // Whole and at its own size, on one line.
          expect(find.ancestor(of: find.text(v), matching: find.byType(FittedBox)),
              findsNothing);
          expect(at[i].height, lessThan(17 * scale * 1.8), reason: v);
          for (final next in at.skip(i + 1)) {
            expect(next.left - at[i].right >= S.x5 - .1 || next.top >= at[i].bottom,
                isTrue,
                reason: '$v touches the next one');
          }
        }
        expect(t.takeException(), isNull);
      });
    }
  }
}
