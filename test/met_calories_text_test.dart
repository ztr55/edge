// On a day whose active energy comes off the device's own activity level, no text says
// heart rate: not the method under Nerd stats, and not the reason for a missing value.
// Every language has the sentences.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/onehz_pipeline.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/l10n/display_text.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _pump(WidgetTester t, Widget home, [Locale? locale]) async {
  t.view.physicalSize = const Size(390 * 3, 3000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    locale: locale,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: home,
  ));
  await t.pumpAndSettle();
}

void main() {
  const ring = InvestigateData(
      day: '2026-10-04', series: [120, 180], metCalories: true);
  const band = InvestigateData(day: '2026-10-04', series: [120, 180]);

  testWidgets('the method is the one of the day', (t) async {
    await _pump(t, const Investigate('calories', data: ring));
    expect(find.text(kMetCaloriesSpec.method), findsOneWidget);
    expect(find.textContaining('Keytel'), findsNothing);
    await _pump(t, Investigate('calories', key: UniqueKey(), data: band));
    expect(find.text(kMetCaloriesSpec.method), findsNothing);
    expect(find.textContaining('Keytel'), findsOneWidget);
  });

  testWidgets('a missing value says why, translated', (t) async {
    final why = whyFromNote(needInputNote('device_met'))!;
    await _pump(
        t,
        Scaffold(
            body: StatusCard.forMetric(
                'x', Metric.parse({'value': '—', 'note': needInputNote('device_met')}))),
        const Locale('de'));
    final de = localizedText(lookupAppLocalizations(const Locale('de')), why);
    expect(de, isNot(why));
    expect(find.textContaining(de), findsOneWidget);
  });

  test('every language has every sentence', () {
    for (final locale in AppLocalizations.supportedLocales) {
      if (locale.languageCode == 'en') continue;
      final l = lookupAppLocalizations(locale);
      for (final text in [
        whyFromNote(needInputNote('device_met'))!,
        whyFromNote(kNoTotalFromMetNote)!,
        kMetCaloriesSpec.method,
      ]) {
        expect(localizedText(l, text), isNot(text), reason: '$locale');
      }
    }
  });
}
