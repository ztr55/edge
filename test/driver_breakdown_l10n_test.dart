// The recovery breakdown under the night, in the reader's language: the names of what
// moved the score, the reason an input was left out, and what a screen reader hears.
// The stored result keeps its keys ("rhr", "need_baseline:…"); only the screen words them.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/ui2/screens/driver_breakdown.dart';
import 'package:openstrap_edge/ui2/ui2.dart';

Future<void> _pump(WidgetTester t, Locale locale, {int have = 3}) async {
  t.view.physicalSize = const Size(390 * 3, 3000 * 3);
  t.view.devicePixelRatio = 3;
  addTearDown(t.view.reset);
  await t.pumpWidget(MaterialApp(
    locale: locale,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: buildTheme(Brightness.light),
    home: Scaffold(
      body: SingleChildScrollView(
        child: DriverBreakdown(
          driverFacts(breakdown: [
            {'label': 'hrv', 'used': true, 'weight': .4, 'weighted_contribution': -6.2},
            {'label': 'rhr', 'used': true, 'weight': .3, 'weighted_contribution': 3.1},
            {'label': 'resp', 'used': true, 'weight': .15, 'weighted_contribution': 1.2},
            {
              'label': 'temp',
              'used': false,
              'weight': .15,
              'note': 'need_baseline:have=$have,need=7',
            },
          ], charts: {
            'resting_hr': {
              'points': [
                for (var i = 0; i < 9; i++)
                  {
                    't': DateTime.now()
                            .subtract(Duration(days: i))
                            .millisecondsSinceEpoch ~/
                        1000,
                    'v': 50.0 + i % 3,
                  },
              ],
            },
          }),
          initialOpen: 'rhr',
        ),
      ),
    ),
  ));
  await t.pumpAndSettle();
}

void main() {
  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('$locale: names and reasons are translated', (t) async {
      await _pump(t, locale);
      final l = lookupAppLocalizations(locale);
      expect(find.text(l.homeDriverHrv), findsOneWidget);
      // The open row: its name, and the title of its chart.
      expect(find.text(l.homeDriverRhr), findsNWidgets(2));
      expect(find.text(l.homeDriverResp), findsOneWidget);
      expect(find.text(l.homeDriverTemp), findsOneWidget);
      expect(find.text(l.supplementNeedNights(4)), findsOneWidget);
      expect(
          find.byWidgetPredicate((w) =>
              w is Pressable &&
              w.semanticLabel == l.driverBreakdownHideHistory(l.homeDriverRhr)),
          findsOneWidget);
      if (locale.languageCode == 'en') return;
      for (final english in [
        'Resting heart rate', 'Breathing rate', 'Skin temperature', 'more night', //
      ]) {
        expect(find.textContaining(english), findsNothing);
      }
    });
  }

  testWidgets('one night is one night', (t) async {
    await _pump(t, const Locale('de'), have: 6);
    expect(find.text('Noch 1 Nacht nötig'), findsOneWidget);
  });
}
