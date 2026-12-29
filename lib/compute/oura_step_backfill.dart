// ONE-SHOT BACKFILL: an Oura's steps out of the archive, for the days synced
// before this app could read them (kAlgoVersion 154).
//
// Every frame the ring sent is in `raw_archive`, but as it came over the radio:
// chunks of a transfer, with the ring's own clock and no date. The records are
// put back together as the adapter does, and dated by the clock records among
// them. Only the step counts are taken.
//
// A day still derived takes the new rows as any other input. One whose raw is
// pruned cannot be derived again, so its stored result gets its steps, and
// nothing else in it moves.

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:openstrap_protocol/openstrap_protocol.dart';

import '../data/db.dart';
import '../data/observation.dart';
import 'derivation_engine.dart' show DerivationEngine;
import 'inputs/canonical.dart' show activeWearable, seriesMethodFor;
import 'inputs/oura_inputs.dart';

/// `compute_freshness` key marking it done. A repeat changes nothing.
const String kOuraStepBackfillKey = 'oura_step_backfill_v1';

/// The longest envelope taken for one. An Oura Ring 5's stay well below it; a
/// length read at the wrong place is mostly far above.
const int kOuraMaxEnvelope = 4096;

/// Reads archived frames, in the order they arrived, into dated step counts.
///
/// The archive keeps a frame once however often it came, so a sync that asked
/// again for what a broken one had begun can be there without its first chunks.
/// A plain reader would then take data for a length and lose its place for good.
class OuraStepReplay {
  /// `(epoch ms inside the record's last minute, steps)`.
  final List<(int, int)> steps = [];

  int _lastCapturedMs = 0;

  /// The transfer bytes of the sync being read, and what the one before it left
  /// unfinished.
  final _bytes = BytesBuilder(copy: false);
  Uint8List _rest = Uint8List(0);

  /// This boot's step records `(ds, steps, captured at)` and clock records
  /// `(ds, unix)`: the counter restarts with the ring, so neither reaches past.
  final _held = <(int, int, int)>[];
  final _clocks = <(int, int)>[];

  Future<void> add(List<int> bytes, int capturedAtMs) async {
    // A minute between two frames is the next sync.
    if ((capturedAtMs - _lastCapturedMs).abs() > 60000) await _endTransfer();
    _lastCapturedMs = capturedAtMs;
    for (final f in parseOuraNotification(bytes) ?? const <OuraFrame>[]) {
      final chunk = ouraExtChunkData(f);
      if (chunk != null) {
        _bytes.add(chunk);
      } else if (parseOuraEvent(f) case final e? when _wanted(e.tag)) {
        // The older download: one record a frame.
        await _endTransfer();
        _event(e);
      }
    }
  }

  Future<void> _endTransfer() async {
    if (_bytes.isEmpty) return;
    final now = _bytes.takeBytes();
    final rest = _rest;
    // Off this isolate where it is a long one.
    final (events, left) = now.length > 32 * 1024
        ? await Isolate.run(() => _read(rest, now))
        : _read(rest, now);
    _rest = left;
    events.forEach(_event);
  }

  /// The wanted records in [now], read on from [rest] or afresh, whichever finds
  /// more; and the unfinished end. A tie is afresh: reading on where it belongs
  /// finishes one envelope more, and where it does not it spoils the first.
  static (List<OuraEvent>, Uint8List) _read(Uint8List rest, Uint8List now) {
    final fresh = _split(now);
    if (rest.isEmpty) return (fresh.$1, fresh.$3);
    final on = _split(Uint8List.fromList([...rest, ...now]));
    return on.$2 > fresh.$2 ? (on.$1, on.$3) : (fresh.$1, fresh.$3);
  }

  /// Walk [b] envelope by envelope: the wanted records, how many there were in
  /// all, and the unfinished end. Where one does not divide into records the
  /// place is lost, and it is found again where two in a row do.
  static (List<OuraEvent>, int, Uint8List) _split(Uint8List b) {
    List<OuraExtRecord>? at(int o) {
      if (o + 2 > b.length) return null;
      final n = b[o] | b[o + 1] << 8;
      if (n < 4 || n > kOuraMaxEnvelope || o + 2 + n > b.length) return null;
      return decodeOuraExtEnvelope(Uint8List.sublistView(b, o + 2, o + 2 + n));
    }

    final out = <OuraEvent>[];
    var all = 0;
    var o = 0;
    var lost = false;
    while (o < b.length) {
      if (!lost) {
        final n = o + 2 > b.length ? 0 : b[o] | b[o + 1] << 8;
        if (n <= kOuraMaxEnvelope && o + 2 + n > b.length) {
          return (out, all, Uint8List.sublistView(b, o));
        }
      }
      final records = at(o);
      final next = o + 2 + (records == null ? 0 : b[o] | b[o + 1] << 8);
      if (records == null || (lost && next < b.length && at(next) == null)) {
        lost = true;
        o++;
        continue;
      }
      lost = false;
      all += records.length;
      for (final r in records) {
        if (_wanted(r.tag)) out.add(r.toEvent());
      }
      o = next;
    }
    return (out, all, Uint8List(0));
  }

  static bool _wanted(int tag) =>
      tag == kOuraEvtActivityInfo ||
      tag == kOuraEvtTimeSync ||
      tag == kOuraEvtRingStart;

  void _event(OuraEvent e) {
    if (ouraRingStartResetsClock(e)) {
      _date();
    } else if (decodeTimeSync(e) case final unix?) {
      if (unix * 1000 <= _lastCapturedMs + 300000) _clocks.add((e.tsDs, unix));
    } else if (decodeActivityInfo(e) case final a? when a.steps > 0) {
      _held.add((e.tsDs, a.steps, _lastCapturedMs));
    }
  }

  /// Date what is held by the nearest clock record; without one it is dropped.
  void _date() {
    if (_clocks.isEmpty) _held.clear();
    for (final (ds, n, capturedAtMs) in _held) {
      final c = _clocks.reduce(
          (a, b) => (a.$1 - ds).abs() <= (b.$1 - ds).abs() ? a : b);
      // As the adapter stamps it: inside the last minute.
      final ms = c.$2 * 1000 + (ds - c.$1) * 100 - 60000;
      // No record is from after it was received.
      if (ms <= capturedAtMs + 300000) steps.add((ms, n));
    }
    _held.clear();
    _clocks.clear();
  }

  Future<void> finish() async {
    await _endTransfer();
    _date();
  }
}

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

  final replay = OuraStepReplay();
  if (!await LocalDb.eachArchivedFrame(
      id,
      const ['oura_evt_0x2f', 'oura_evt_0x41', 'oura_evt_0x42', 'oura_evt_0x50'],
      replay.add)) {
    return 0;
  }
  await replay.finish();
  replay.steps.sort((a, b) => a.$1.compareTo(b.$1));

  // Records already banked, by a sync or by a pass that was cut off, stay as
  // they are.
  final have = (await LocalDb.deviceObservationValues(id, 'steps')).keys.toList()
    ..sort();
  final rows = <Observation>[];
  var i = 0;
  int? last;
  for (final (ms, n) in replay.steps) {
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
