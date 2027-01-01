// ONE-SHOT BACKFILL: how much an Oura's wearer moved, out of the archive, for the
// nights synced before this app could read it (kAlgoVersion 155).
//
// The records are read back by [OuraArchiveReplay]. Only the movement levels are
// taken.
//
// Two places hold a night. Where its raw rows are still on the phone the levels go
// beside them, as a sync stores them, so a night derived again has them. Every
// stored night of the ring gets its bars in its result as well: one whose raw is
// pruned is never derived again, and of those that could be, a finished one is not
// derived until something else asks for it. Nothing else of a result moves.

import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:openstrap_protocol/openstrap_protocol.dart';

import '../ble/adapters/_registry.dart' show TimeAnchor;
import '../ble/adapters/adapter.dart' show NeutralSample;
import '../data/day_label.dart';
import '../data/db.dart';
import '../sync/reset_gate.dart';
import 'inputs/canonical.dart' show activeWearable, seriesMethodFor;
import 'inputs/oura_inputs.dart';
import 'oura_archive_replay.dart';

/// `compute_freshness` key marking it done. A repeat changes nothing.
const String kOuraMovementBackfillKey = 'oura_movement_backfill_v1';

/// When a level's 30 s ended (epoch seconds) -> the level.
typedef OuraLevels = List<(int, int)>;

/// How many rows one transaction writes, so a sync waiting for the database waits
/// for that many at most.
const int _kRowsPerCommit = 1000;

/// Bank the active Oura's archived movement levels and give each stored night of
/// its own its bars. Returns how many stored nights changed. Runs once; not marked
/// done while there is no active Oura, or while it cannot tell which days the user
/// deleted. Cut off, it starts over, and passes over what is already there.
Future<int> backfillOuraMovementOnce() async {
  if (await LocalDb.computeFreshness(kOuraMovementBackfillKey) != null) return 0;
  final active = await activeWearable();
  if (active == null || active.$2 != kOuraFamily) return 0;
  final id = active.$1;
  final reset = ResetGate.generation;

  final replay = OuraArchiveReplay({kOuraEvtMovementTimeline});
  if (!await LocalDb.eachArchivedFrame(id, replay.reasons, replay.add)) return 0;
  await replay.finish();
  // Read after the archive, which takes the time: a day deleted meanwhile counts.
  final deleted = await LocalDb.redriveExcludedWindows();
  if (deleted == null) return 0;

  final records = replay.records;
  final stored = [
    for (final (sec, x) in await storedOuraSteps(id, 'dev_movement_level'))
      (sec, x.toInt()),
  ];
  final (add, all) = await Isolate.run(
      () => newMovementLevels(ouraLevelsOf(records), stored, deleted));

  final from = await ouraRowsFrom(id);
  final rows = [
    for (final (sec, level) in add)
      if (from != null && sec >= from)
        NeutralSample(
            anchor: TimeAnchor.measured, tsEpoch: sec, movementLevel: level),
  ];
  await bankOuraRows(id, rows, reset);

  var changed = 0;
  for (final day in ouraDaysOf(all)) {
    if (ResetGate.changedSince(reset)) return changed;
    if (await _giveMovement(day, all)) changed++;
  }
  await LocalDb.putComputeFreshness(kOuraMovementBackfillKey,
      jsonEncode({'done': true, 'rows': rows.length, 'nights': changed}));
  return changed;
}

/// Store [rows] of ring [id] beside what is there, as a sync does, in the store of
/// [reset] or not at all.
Future<void> bankOuraRows(String id, List<NeutralSample> rows, int reset) async {
  for (var i = 0; i < rows.length; i += _kRowsPerCommit) {
    await LocalDb.commitSyncBatch(const [], const [],
        deviceId: id,
        deviceFamily: kOuraFamily,
        resetGeneration: reset,
        neutrals: rows.sublist(i, math.min(i + _kRowsPerCommit, rows.length)));
  }
}

/// Every level in [records], when its 30 s ended, as the adapter stamps it.
OuraLevels ouraLevelsOf(
        List<({int ms, int capturedAtMs, OuraEvent event})> records) =>
    [
      for (final r in records)
        // No record is from after it was received.
        if (r.ms <= r.capturedAtMs + kOuraReceivedSlackMs)
          if (decodeMovementTimeline(r.event) case final levels?)
            for (final (i, level) in levels.indexed)
              (
                r.ms ~/ 1000 - (levels.length - 1 - i) * kOuraMovementStepSec,
                level,
              ),
    ];

/// What of [read] is new beside the [stored] rows, and both together, oldest first.
/// Nothing from a [deleted] window is taken. Levels, or any other value per 30 s of
/// which the higher one counts.
///
/// A record can be there twice, stamped a second or two apart by two clocks, and
/// the bars take two steps less than half a step apart for one, with the higher
/// level. So a step beside one that says as much already adds nothing.
(List<(int, T)>, List<(int, T)>) newMovementLevels<T extends num>(
    List<(int, T)> read, List<(int, T)> stored, List<(int, int)> deleted) {
  const near = kOuraMovementStepSec ~/ 2;
  final all = SplayTreeMap<int, T>.fromIterables(
      [for (final (sec, _) in stored) sec], [for (final (_, x) in stored) x]);
  final add = SplayTreeMap<int, T>();
  for (final (sec, level) in read) {
    if (deleted.any((w) => sec >= w.$1 && sec < w.$2)) continue;
    var known = false;
    for (int? t = all.lastKeyBefore(sec + near);
        t != null && t > sec - near;
        t = all.lastKeyBefore(t)) {
      if (all[t]! >= level) known = true;
    }
    if (known) continue;
    all[sec] = level;
    add[sec] = level;
  }
  List<(int, T)> list(Map<int, T> m) =>
      [for (final MapEntry(:key, :value) in m.entries) (key, value)];
  return (list(add), list(all));
}

/// What ring [id]'s raw rows hold in [column] (one of `decoded_onehz`), oldest first.
Future<List<(int, num)>> storedOuraSteps(String id, String column) async => [
      for (final r in await (await LocalDb.instance).rawQuery(
        'SELECT rec_ts, $column AS x FROM decoded_onehz '
        'WHERE device_id = ? AND $column IS NOT NULL '
        'ORDER BY rec_ts',
        [id],
      ))
        ((r['rec_ts'] as num).toInt(), r['x'] as num),
    ];

/// The second from which ring [id]'s raw rows are still kept, so that a value gets
/// a row of its own only where it has such rows for company: what the prune took
/// must not come back. Null when none are.
Future<int?> ouraRowsFrom(String id) async {
  final first = (await (await LocalDb.instance).rawQuery(
    'SELECT rec_ts FROM decoded_onehz WHERE device_id = ? '
    'AND $kReadingRowSql ORDER BY ts_ms LIMIT 1',
    [id],
  )).firstOrNull?['rec_ts'] as num?;
  if (first == null) return null;
  final day = dayLabelOf(
      DateTime.fromMillisecondsSinceEpoch(first.toInt() * 1000));
  return math.max(localDayStartSec(day) ?? first.toInt(),
      await LocalDb.getCursorInt(LocalDb.kDecodedPrunedBeforeCursor) ?? 0);
}

/// The local days a night in [steps] can end on.
List<String> ouraDaysOf(List<(int, num)> steps) {
  if (steps.isEmpty) return const [];
  DateTime at(int sec) => DateTime.fromMillisecondsSinceEpoch(sec * 1000);
  final first = at(steps.first.$1), last = at(steps.last.$1);
  final end = DateTime(last.year, last.month, last.day + 1);
  return [
    for (var d = DateTime(first.year, first.month, first.day);
        !d.isAfter(end);
        d = DateTime(d.year, d.month, d.day + 1))
      dayLabelOf(d),
  ];
}

/// Put the bars of [day]'s night into its stored result.
Future<bool> _giveMovement(String day, OuraLevels all) {
  final around = ouraStepsAround(day, all);
  return around.isEmpty
      ? Future.value(false)
      : changeStoredDay(day, (json) => withMovementNight(json, around));
}

/// Those of [steps] the night ending on [day] can hold.
List<(int, T)> ouraStepsAround<T extends num>(String day, List<(int, T)> steps) {
  // A night belongs to the day it ends on, and begins the day before.
  final noon = DateTime.parse('$day 12:00:00').millisecondsSinceEpoch ~/ 1000;
  return [
    for (final s in steps)
      if ((s.$1 - noon).abs() <= 48 * 3600) s,
  ];
}

/// Replace [day]'s stored result by what [change] makes of it, off this isolate, and
/// its trend values by [series]; null leaves both. Returns whether it changed.
Future<bool> changeStoredDay(String day, String? Function(String json) change,
    {Map<String, double?> series = const {}}) async {
  final row = await LocalDb.dayResult(day);
  if (row == null || (row['skipped'] as num?)?.toInt() == 1) return false;
  final json = row['payload_json'] as String;
  final next = await Isolate.run(() => change(json));
  if (next == null) return false;
  // In place: its version, its stamps and its other columns stay.
  await LocalDb.rewriteDayPayload(
      day, (row['algo_version'] as num).toInt(), next,
      series: series, seriesMethod: seriesMethodFor(kOuraFamily));
  return true;
}

/// The stored result [json] of an Oura's day with the bars of its night off
/// [levels], or null when there is nothing to change: another device's day, no
/// night, no level in it, or bars that are complete already.
String? withMovementNight(String json, OuraLevels levels) {
  final Object? payload;
  try {
    payload = jsonDecode(json);
  } catch (_) {
    return null;
  }
  if (payload is! Map || payload['device_family'] != kOuraFamily) return null;
  final sleep = payload['sleep'];
  // The window it is shown with: the user's own times where they set them.
  final night = nightWindowSec(sleep is Map ? sleep['window'] : null);
  if (night == null) return null;
  final next = ouraMovementBars(levels, night.$1, night.$2);
  if (next == null) return null;
  final had = payload['movement_night'];
  if (had is Map &&
      had['start_ts'] == next['start_ts'] &&
      had['end_ts'] == next['end_ts']) {
    final was = had['levels'];
    final bars = next['levels'] as List<int?>;
    if (was is List && was.length == bars.length) {
      if (!was.contains(null)) return null;
      // More steps only ever raise a bar, so the higher one knew more.
      for (final (i, x) in was.indexed) {
        if (x is int && x > (bars[i] ?? -1)) bars[i] = x;
      }
      if (was.indexed.every((e) => e.$2 == bars[e.$1])) return null;
    }
  }
  payload['movement_night'] = next;
  return jsonEncode(payload);
}
