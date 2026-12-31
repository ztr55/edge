// ONE-SHOT BACKFILL: the estimate of the time asleep, out of the archive, for the
// nights synced before this app could read the ring's movement during sleep
// (kAlgoVersion 156).
//
// As oura_movement_backfill.dart, whose pieces it uses, and after it: that one brings
// back the movement levels, this one the highest changes of angle. Beside the raw rows
// where those are still on the phone, so that a night derived again has them; and into
// the stored result of every night whose time in bed stands. Nothing else of a result
// moves.

import 'dart:convert';
import 'dart:isolate';

import 'package:openstrap_protocol/openstrap_protocol.dart';

import '../ble/adapters/_registry.dart' show TimeAnchor;
import '../ble/adapters/adapter.dart' show NeutralSample;
import '../data/db.dart';
import '../sync/reset_gate.dart';
import 'inputs/canonical.dart' show activeWearable;
import 'inputs/oura_inputs.dart';
import 'oura_archive_replay.dart';
import 'oura_movement_backfill.dart';

/// `compute_freshness` key marking it done. A repeat changes nothing.
const String kOuraSleepEstimateBackfillKey = 'oura_sleep_estimate_backfill_v1';

/// When the 30 s ended (epoch seconds) -> the highest change of angle in them.
typedef OuraAngles = List<(int, double)>;

/// Bank the active Oura's archived changes of angle and give each stored night of
/// its own its estimate. Returns how many stored nights changed. Runs once; not
/// marked done while there is no active Oura, while the levels are still to come
/// ([backfillOuraMovementOnce]: a night derived again would lose its estimate
/// without them), or while it cannot tell which days the user deleted. Cut off, it
/// starts over.
Future<int> backfillOuraSleepEstimateOnce() async {
  if (await LocalDb.computeFreshness(kOuraSleepEstimateBackfillKey) != null ||
      await LocalDb.computeFreshness(kOuraMovementBackfillKey) == null) {
    return 0;
  }
  final active = await activeWearable();
  if (active == null || active.$2 != kOuraFamily) return 0;
  final id = active.$1;
  final reset = ResetGate.generation;

  // The levels too: a pruned night has none in the rows.
  final replay =
      OuraArchiveReplay({kOuraEvtMovementTimeline, kOuraEvtSleepMovement});
  if (!await LocalDb.eachArchivedFrame(id, replay.reasons, replay.add)) return 0;
  await replay.finish();
  // Read after the archive, which takes the time: a day deleted meanwhile counts.
  final deleted = await LocalDb.redriveExcludedWindows();
  if (deleted == null) return 0;

  final records = replay.records;
  final hadLevels = [
    for (final (sec, x) in await storedOuraSteps(id, 'dev_movement_level'))
      (sec, x.toInt()),
  ];
  final hadAngles = [
    for (final (sec, x) in await storedOuraSteps(id, 'dev_max_angle_deg'))
      (sec, x.toDouble()),
  ];
  final (levels, add, angles) = await Isolate.run(() {
    final (_, levels) =
        newMovementLevels(ouraLevelsOf(records), hadLevels, deleted);
    final (add, angles) =
        newMovementLevels(ouraAnglesOf(records), hadAngles, deleted);
    return (levels, add, angles);
  });

  final from = await ouraRowsFrom(id);
  final rows = [
    for (final (sec, deg) in add)
      if (from != null && sec >= from)
        NeutralSample(
            anchor: TimeAnchor.measured, tsEpoch: sec, maxAngleDeg: deg),
  ];
  await bankOuraRows(id, rows, reset);

  var changed = 0;
  for (final day in ouraDaysOf(angles)) {
    if (ResetGate.changedSince(reset)) return changed;
    if (await _giveEstimate(day, levels, angles, from)) changed++;
  }
  await LocalDb.putComputeFreshness(kOuraSleepEstimateBackfillKey,
      jsonEncode({'done': true, 'rows': rows.length, 'nights': changed}));
  return changed;
}

/// Every highest change of angle in [records], as the adapter stamps it.
OuraAngles ouraAnglesOf(
        List<({int ms, int capturedAtMs, OuraEvent event})> records) =>
    [
      for (final r in records)
        // No record is from after it was received.
        if (r.ms <= r.capturedAtMs + kOuraReceivedSlackMs)
          if (decodeSleepMovement(r.event) case final m?)
            (r.ms ~/ 1000, m.angleMaxDeg),
    ];

/// Put the estimate of [day]'s night into its stored result.
Future<bool> _giveEstimate(
    String day, OuraLevels levels, OuraAngles angles, int? rowsFrom) {
  final x = ouraStepsAround(day, levels), a = ouraStepsAround(day, angles);
  return x.isEmpty || a.isEmpty
      ? Future.value(false)
      : changeStoredDay(day, (json) => withSleepEstimate(json, x, a, rowsFrom));
}

/// The stored result [json] of an Oura's day with the estimate of its night off
/// [levels] and [angles], or null when there is nothing to change: another device's
/// day, no night, a time in bed that does not stand ([ouraTimeInBedStands]), no
/// estimate for it, or one that knows as much already.
///
/// [rowsFrom] is where the raw rows begin. A night in them that has an estimate is
/// brought to what a derive off them gives; it can lack the angles from before an
/// update without telling. An older one with nothing unknown stays.
String? withSleepEstimate(
    String json, OuraLevels levels, OuraAngles angles, int? rowsFrom) {
  final Object? payload;
  try {
    payload = jsonDecode(json);
  } catch (_) {
    return null;
  }
  if (payload is! Map || payload['device_family'] != kOuraFamily) return null;
  final source = payload['sleep_source'], sleep = payload['sleep'];
  if (source is! String || !ouraTimeInBedStands(source)) return null;
  // The window it is shown with: the user's own times where they set them.
  final night = nightWindowSec(sleep is Map ? sleep['window'] : null);
  if (night == null) return null;
  final next = ouraSleepEstimateOf(levels, angles, night.$1, night.$2);
  if (next == null) return null;
  final had = payload['sleep_estimate'];
  if (had is Map &&
      had['start_ts'] == next['start_ts'] &&
      had['end_ts'] == next['end_ts'] &&
      had['awake_stretches'] is List) {
    final was = had['unknown_sec'];
    if (was is num && was < (next['unknown_sec'] as int)) return null;
    if (was == 0 && (rowsFrom == null || night.$1 < rowsFrom)) return null;
    if (jsonEncode(had) == jsonEncode(next)) return null;
  }
  payload['sleep_estimate'] = next;
  return jsonEncode(payload);
}
