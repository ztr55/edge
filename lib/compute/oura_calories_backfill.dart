// ONE-SHOT BACKFILL: an Oura's active calories, out of the archive, for the days synced
// before this app kept the ring's activity level per minute (kAlgoVersion 157).
//
// As oura_movement_backfill.dart, whose pieces it uses. Beside the raw rows where those
// are still on the phone, so that a day derived again has the levels; and into every
// stored day of the ring, which held a hidden figure off heart rate until now: that goes
// also where there is nothing to put in its place. Nothing else of a day moves.

import 'dart:convert';
import 'dart:isolate';

import 'package:openstrap_protocol/openstrap_protocol.dart';

import '../ble/adapters/_registry.dart' show TimeAnchor;
import '../ble/adapters/adapter.dart' show NeutralSample;
import '../ble/adapters/oura.dart' show ouraMetMinutes;
import '../data/day_label.dart';
import '../data/db.dart';
import '../sync/reset_gate.dart';
import 'inputs/canonical.dart' show activeWearable;
import 'inputs/oura_inputs.dart';
import 'onehz_pipeline.dart'
    show MetCalories, kDeviceMetMethod, kNoTotalFromMetNote;
import 'oura_archive_replay.dart';
import 'oura_movement_backfill.dart';

/// `compute_freshness` key marking it done. A repeat changes nothing.
const String kOuraCaloriesBackfillKey = 'oura_calories_backfill_v1';

/// Bank the active Oura's archived activity levels and give each stored day of its own
/// its active calories for a wearer of [weightKg]. Returns how many stored days
/// changed. Runs once, and once more when the profile had no weight then and has one
/// now; not marked done while there is no active Oura, or while it cannot tell which
/// days the user deleted. Cut off, it starts over.
Future<int> backfillOuraCaloriesOnce(double? weightKg) async {
  final done = await LocalDb.computeFreshness(kOuraCaloriesBackfillKey);
  if (done != null &&
      (weightKg == null ||
          (jsonDecode(done['payload_json'] as String) as Map)['weight'] ==
              true)) {
    return 0;
  }
  final active = await activeWearable();
  if (active == null || active.$2 != kOuraFamily) return 0;
  final id = active.$1;
  final reset = ResetGate.generation;

  final replay = OuraArchiveReplay({kOuraEvtActivityInfo});
  if (!await LocalDb.eachArchivedFrame(id, replay.reasons, replay.add)) return 0;
  await replay.finish();
  // Read after the archive, which takes the time: a day deleted meanwhile counts.
  final deleted = await LocalDb.redriveExcludedWindows();
  if (deleted == null) return 0;

  final records = replay.records;
  final stored = [
    for (final (sec, x) in await storedOuraSteps(id, 'dev_met'))
      (sec, x.toDouble()),
  ];
  final (add, all) = await Isolate.run(
      () => newMovementLevels(ouraMetOf(records), stored, deleted));

  final from = await ouraRowsFrom(id);
  final rows = [
    for (final (sec, met) in add)
      if (from != null && sec >= from)
        NeutralSample(
            anchor: TimeAnchor.measured, tsEpoch: sec, activityMet: met),
  ];
  await bankOuraRows(id, rows, reset);

  var changed = 0;
  for (final day in {
    ...ouraDaysOf(all),
    for (final r in await LocalDb.metricSeriesVersions())
      if (r['device_family'] == kOuraFamily) r['date'] as String,
  }) {
    if (ResetGate.changedSince(reset)) return changed;
    if (await _giveCalories(day, all, weightKg)) changed++;
  }
  await LocalDb.putComputeFreshness(
      kOuraCaloriesBackfillKey,
      jsonEncode({
        'done': true,
        'weight': weightKg != null,
        'rows': rows.length,
        'days': changed,
      }));
  return changed;
}

/// Every minute in [records] with its activity level, as the adapter stamps it.
List<(int, double)> ouraMetOf(
        List<({int ms, int capturedAtMs, OuraEvent event})> records) =>
    [
      for (final r in records)
        // No record is from after it was received.
        if (r.ms <= r.capturedAtMs + kOuraReceivedSlackMs)
          if (decodeActivityInfo(r.event) case final a?)
            ...ouraMetMinutes(r.ms ~/ 1000, a.met),
    ];

/// Put [day]'s active calories into its stored result and its trend values.
Future<bool> _giveCalories(
    String day, List<(int, double)> all, double? weightKg) async {
  final from = localDayStartSec(day), to = localDayEndSec(day);
  if (from == null || to == null) return false;
  final c = ouraMetCaloriesOf(all, from, to, weightKg);
  return changeStoredDay(day, (json) => withMetCalories(json, c),
      series: {'calories': c.kcal, 'calories_total': null});
}

/// The stored result [json] of an Oura's day with the active calories [c], or null when
/// there is nothing to change: another device's day, or one that has as much off the
/// activity level already.
String? withMetCalories(String json, MetCalories c) {
  final Object? payload;
  try {
    payload = jsonDecode(json);
  } catch (_) {
    return null;
  }
  if (payload is! Map || payload['device_family'] != kOuraFamily) return null;
  final scalars = payload['scalars'];
  if (scalars is! Map) return null;
  // More minutes only ever add, and the archive can be another phone's.
  final had = ouraCalories(payload), kcal = c.kcal;
  if (had != null && (kcal == null || kcal <= had)) return null;
  final was = jsonEncode(payload);
  final notes = payload['absent_notes'];
  payload
    // Rounded, as the pipeline leaves it beside the scalar.
    ..['calories'] = kcal?.roundToDouble()
    ..['calories_method'] = kDeviceMetMethod
    ..['absent_notes'] = {
      if (notes is Map) ...notes,
      'calories_total': kNoTotalFromMetNote,
      'calories': ?c.absent,
    }
    ..remove('calories_total');
  if (c.absent == null) (payload['absent_notes'] as Map).remove('calories');
  scalars
    ..['calories'] = kcal
    ..remove('calories_total');
  final next = jsonEncode(payload);
  return next == was ? null : next;
}
