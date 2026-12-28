// With a ring as the only source, every sync through the day ends in a derive.
// The card "Crunching last night's numbers" has no place on Home then, once the
// night is final.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/data/day_label.dart';
import 'package:openstrap_edge/models/metric.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/ui2/screens/screens.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';

class _Deriving extends AppState {
  _Deriving() : super.forTesting();
  @override
  bool get deriving => true;
}

void main() {
  for (final (state, shown) in [
    ('final', false),
    ('provisional', true),
    ('night_in_progress', true),
    (null, true),
  ]) {
    testWidgets('a derive with recovery $state: card ${shown ? '' : 'not '}shown',
        (t) async {
      t.view.physicalSize = const Size(411, 3000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final app = _Deriving();
      addTearDown(app.dispose);
      const m = Metric(value: 55, confidence: .8, tier: MetricTier.high);
      await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
        value: app,
        child: MaterialApp(
          theme: buildTheme(Brightness.light),
          home: Scaffold(
            body: HomeScreen(
              hour: 14,
              data: HomeData(
                dayId: todayLabel(),
                recoveryState: state,
                readiness: m,
                inBedMin: const Metric(
                    value: 463, confidence: .8, tier: MetricTier.high),
              ),
            ),
          ),
        ),
      ));
      await t.pump();
      expect(find.text("Crunching last night's numbers"),
          shown ? findsOneWidget : findsNothing);
    });
  }
}
