// ONE-SHOT BACKFILL: an Oura's steps out of the archive, for the days synced
// before this app could read them (kAlgoVersion 154).
//
// The records are read back by [OuraArchiveReplay]. Only the step counts are taken.
//
// A day still derived takes the new rows as any other input. One whose raw is
// pruned cannot be derived again, so its stored result gets its steps, and
// nothing else in it moves.

import 'dart:convert';

import 'package:openstrap_protocol/openstrap_protocol.dart';

import '../data/db.dart';
import '../data/observation.dart';
import 'derivation_engine.dart' show DerivationEngine;
import 'inputs/canonical.dart' show activeWearable, seriesMethodFor;
import 'inputs/oura_inputs.dart';
import 'oura_archive_replay.dart';

/// `compute_freshness` key marking it done. A repeat changes nothing.
const String kOuraStepBackfillKey = 'oura_step_backfill_v1';

/// Bank the active Oura's archived step counts and give each stored day of its
/// own its steps. Returns how many stored days changed. Runs once; not marked
/// done while there is no active Oura, or while it cannot tell which days the
/// user deleted.
Future<int> backfillOuraStepsOnce() async {
  if (await LocalDb.computeFreshness(kOuraStepBackfillKey) != null) return 0;
  final active = await activeWearable();
  if (active == null || active.$2 != kOuraFamily) return 0;
  final id = active.$1;
  final deleted = await LocalDb.redriveExcludedWindows();
  if (deleted == null) return 0;

  final replay = OuraArchiveReplay({kOuraEvtActivityInfo});
  if (!await LocalDb.eachArchivedFrame(id, replay.reasons, replay.add)) return 0;
  await replay.finish();
  final steps = <(int, int)>[
    for (final r in replay.records)
      if (decodeActivityInfo(r.event) case final a? when a.steps > 0)
        // As the adapter stamps it: inside the last minute. No record is from
        // after it was received.
        if (r.ms - 60000 <= r.capturedAtMs + kOuraReceivedSlackMs)
          (r.ms - 60000, a.steps),
  ]..sort((a, b) => a.$1.compareTo(b.$1));

  // Records already banked, by a sync or by a pass that was cut off, stay as
  // they are.
  final have = (await LocalDb.deviceObservationValues(id, 'steps')).keys.toList()
    ..sort();
  final rows = <Observation>[];
  var i = 0;
  int? last;
  for (final (ms, n) in steps) {
    while (i < have.length && have[i] <= ms - kOuraSameRecordMs) {
      i++;
    }
    if (i < have.length && (have[i] - ms).abs() < kOuraSameRecordMs) continue;
    if (last != null && ms - last < kOuraSameRecordMs) continue;
    last = ms;
    if (deleted.any((w) => ms ~/ 1000 >= w.$1 && ms ~/ 1000 < w.$2)) continue;
    rows.add(Observation(
      at: DateTime.fromMillisecondsSinceEpoch(ms),
      sourceKind: ObservationSource.vendor,
      key: 'steps',
      value: n,
      unit: 'steps',
      attribution: 'Oura',
    ));
  }
  await LocalDb.putObservations(rows, deviceId: id);

  var changed = 0;
  for (final day in {for (final r in rows) r.date}) {
    if (await _giveSteps(id, day)) changed++;
  }
  await LocalDb.putComputeFreshness(
      kOuraStepBackfillKey, jsonEncode({'done': true, 'records': rows.length}));
  return changed;
}

/// Put [day]'s ring steps into its stored result, by the rule a derive uses.
Future<bool> _giveSteps(String id, String day) async {
  final row = await LocalDb.dayResult(day);
  if (row == null || (row['skipped'] as num?)?.toInt() == 1) return false;
  final Object? decoded;
  try {
    decoded = jsonDecode(row['payload_json'] as String);
  } catch (_) {
    return false;
  }
  if (decoded is! Map || decoded['device_family'] != kOuraFamily) return false;
  final payload = decoded.cast<String, dynamic>();
  final steps = ouraStepSum(id, await LocalDb.observationsForDay(day));
  if (steps == null || !DerivationEngine.putWearableSteps(payload, steps)) {
    return false;
  }
  double? d(String k) => (row[k] as num?)?.toDouble();
  final stamp = (await LocalDb.metricSeriesVersions())
      .where((r) => r['date'] == day)
      .firstOrNull;
  await LocalDb.putDayResult(
    dayId: day,
    // Its own version: the rest of the day is still that version's.
    algoVersion: (row['algo_version'] as num).toInt(),
    payloadJson: jsonEncode(payload),
    windowJson: (row['window_json'] as String?) ?? '{}',
    finalized: (row['finalized'] as num?)?.toInt() == 1,
    partial: (row['partial'] as num?)?.toInt() == 1,
    rhr: d('rhr'),
    rmssd: d('rmssd'),
    readiness: d('readiness'),
    series: {'steps': (payload['scalars'] as Map)['steps'] as double?},
    seriesMethod: seriesMethodFor(kOuraFamily),
    // This write owns the day's stamp; without these its night would no longer
    // count as the ring's in the ring's own baselines.
    source: stamp?['source'] as String? ?? 'band',
    deviceFamily: kOuraFamily,
    coverageDevices: stamp?['coverage_devices'] as String?,
    priorityHash: stamp?['priority_hash'] as String?,
  );
  return true;
}
