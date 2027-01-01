// An Oura ring as the day's wearable: its stored rows mapped onto the
// canonical signals at the resolution the ring actually stores them.
//
// What the ring gives us, and where it lands:
//   * its heart rate (`decoded_onehz.hr`, family 'oura': the night's 5-minute
//     pairs and the daytime bursts) and, for the 5 minutes it sent none, the
//     rate of the beats it banked in them ([ouraHr]) -> the substrate's HR, so
//     resting HR, the dip, the HR-led window, readiness and the circadian
//     rhythm are ours at `hr_5min`, as on the other rings. A Ring 5 sends its
//     own heart rate only for the night; the day comes as beats.
//   * its beat intervals (`decoded_rr`) -> the substrate's beats, so the
//     night's HRV, respiration and stress are ours off the ring's own beats
//     ([kRrRingMethod]).
//   * its temperature events (`decoded_onehz.skin_temp_c`) -> the
//     substrate's skin temperature (centi-°C), so the nightly skin
//     temperature, its z and its baseline against the ring's own nights are
//     ours.
//   * its own hypnogram (`vendor_sleep_epoch`) -> the night, through the
//     existing `vendor_staged` rung; it reports wake, so efficiency and
//     awakenings are ours off it, and sleep debt, need and regularity follow
//     from its nights.
//   * where it staged none, the time in bed it reported (its 0x76 record, also
//     in `vendor_sleep_epoch`, as [kDeviceBedtimeNightSource]) -> the night's
//     window alone. The figures read inside a night are ours off it; it is no
//     time asleep, so nothing about sleep itself is. The only night a Ring 5
//     sends: the Oura app stages it on the phone. It comes hours after the
//     night unless a sync asks for it, and one asked for before the night was
//     over ends there and is passed over; until then the stretch the ring kept
//     its own heart rate over stands in ([ouraRests]). No night is guessed off
//     the heart rate's level.
//   * its stage minutes, RMSSD and SpO2 (`observation`) -> [kDeviceValueSlot],
//     served beside ours, never read here.
//   * its step counts (`observation` 'steps', one per record) -> the day's steps
//     when they are more than the phone's ([ouraStepSum]).
//   * its movement level per 30 s (`decoded_onehz.dev_movement_level`) -> the bars
//     of the night's movement chart ([ouraMovementNight]); and with its highest
//     change of angle per 30 s (`dev_max_angle_deg`) -> an estimate of the time
//     asleep in the time in bed, and when its wearer was presumably awake
//     ([ouraSleepEstimate]), shown on Sleep and read by nothing else. The rows
//     that hold only these are no reading ([kReadingRowSql]).
//   * its activity level per minute (`dev_met`, a multiple of rest) and the weight in
//     the profile -> the day's active calories ([ouraMetCalories]), in place of ours
//     off heart rate: by day the ring has too little of one. Rows with only a level
//     are no reading either.
// The rest of its motion and its raw PPG are banked verbatim in `raw_archive`
// and not decoded, so the rows resting on them are unavailable with
// [Why.notDecoded].
// None of it has met a real ring (rule R6): the flag stays off by default.

import 'dart:math' as math;

import 'package:openstrap_analytics/onehz.dart' as ana;

import '../../data/day_label.dart';
import '../../data/db.dart';
import '../../sync/wearable_sync.dart' show wearableSyncedCursor;
import '../onehz_pipeline.dart'
    show MetCalories, kDeviceMetMethod, needInputNote;
import '../substrate.dart';
import 'canonical.dart';
import '../vendor_sleep.dart';
import 'garmin_inputs.dart';
import 'pebble_inputs.dart' show rhrOnlyReadiness;

const String kOuraFamily = 'oura';

/// The method of a value read off the ring's own beat intervals.
const String kRrRingMethod = 'rr_ring';

/// The method tag of our skin temperature off the ring's temperature events.
const String kOuraSkinMethod = 'skin_temp_c_event';

/// [deviceId]'s temperature rows over `[from, to]` (or all of them), oldest
/// first. Readings outside 30-42 °C are not skin on a finger: dropped, as on
/// the other rings.
Future<List<Map<String, Object?>>> _ouraTempRows(
  String deviceId, [
  int? from,
  int? to,
]) async {
  final db = await LocalDb.instance;
  return db.rawQuery(
    'SELECT rec_ts, skin_temp_c FROM decoded_onehz '
    'WHERE device_id = ? AND device_family = ? '
    'AND skin_temp_c >= 30 AND skin_temp_c <= 42 '
    '${from == null ? '' : 'AND rec_ts >= $from AND rec_ts <= $to '}'
    'ORDER BY rec_ts',
    [deviceId, kOuraFamily],
  );
}

/// The ring's heart rate over `[from, to]`, at most one value per
/// [kHrCadenceSec] on that grid: the ring's own reading where it sent one,
/// else the rate of its beats ([ana.hrFromBeats]). The ONE heart rate every
/// figure of ours is read off. Empty when there is neither.
///
/// Both cover the 5 minutes before their stamp and agree closely
/// (checked on an Oura Ring 5), so the two can sit in one series.
/// A reading is moved to the nearest grid point: two series a few seconds out
/// of step would otherwise leave a slot empty where one takes over from the
/// other, and the HR-led window counts an empty slot as a hole.
Future<Substrate> ouraHr(String deviceId, int from, int to) async {
  final c = kHrCadenceSec[kOuraFamily]!;
  final db = await LocalDb.instance;
  final args = [deviceId, kOuraFamily, from - c, to + c];
  final own = await db.rawQuery(
    'SELECT rec_ts, hr FROM decoded_onehz WHERE device_id = ? '
    'AND device_family = ? AND rec_ts >= ? AND rec_ts <= ? AND hr > 0 '
    'ORDER BY rec_ts',
    args,
  );
  final beats = await db.rawQuery(
    'SELECT COALESCE(beat_ts_ms, rr_ts_ms) AS t, rr_ms AS rr FROM decoded_rr '
    'WHERE device_id = ? AND device_family = ? AND rec_ts >= ? AND rec_ts <= ?',
    args,
  );
  if (own.isEmpty && beats.isEmpty) return Substrate.empty;
  // The 5 minutes the ring is still in have no rate yet: it would be stamped
  // ahead of the newest data.
  final newest = (await db.rawQuery(
    'SELECT MAX(ts_ms) AS t FROM decoded_rr WHERE device_id = ?',
    [deviceId],
  )).first['t'] as num?;
  return constructWearable(
      () => _ouraHr(deviceId, own, beats, newest, c, from, to));
}

Substrate _ouraHr(String deviceId, List<Map<String, Object?>> own,
    List<Map<String, Object?>> beats, num? newestMs, int c, int from, int to) {
  final at = <int, int>{
    for (final h in ana.hrFromBeats(
      [for (final b in beats) (b['rr'] as num).toDouble()],
      [for (final b in beats) (b['t'] as num).toDouble()],
      windowSec: c,
    ))
      if (h.endSec * 1000 <= (newestMs ?? 0)) h.endSec: h.bpm.round(),
    for (final r in own)
      ((r['rec_ts'] as num) / c).round() * c: (r['hr'] as num).toInt(),
  }..removeWhere((t, _) => t < from || t > to);
  if (at.isEmpty) return Substrate.empty;
  final ts = at.keys.toList()..sort();
  return _ouraColumns(deviceId, ts, [for (final t in ts) at[t]!],
      List<int>.filled(ts.length, 0));
}

/// The ring's day over `[from, to]` as a substrate: its heart rate
/// ([ouraHr]) with the skin temperature of the reading nearest
/// each (within [kHrCadenceSec], centi-°C, 0 = none) and its own beats; with
/// no HR, its temperature rows alone ([_ouraTempSubstrate]). Empty when
/// there is neither.
Future<Substrate> ouraSubstrate(String deviceId, int from, int to) async {
  final sub = await ouraHr(deviceId, from, to);
  if (sub.isEmpty) return _ouraTempSubstrate(deviceId, from, to);
  final c = kHrCadenceSec[kOuraFamily]!;
  final temps = await _ouraTempRows(deviceId, from - c, to + c);
  final db = await LocalDb.instance;
  final beats = await db.rawQuery(
    'SELECT COALESCE(beat_ts_ms, rr_ts_ms) AS t, rr_ms AS rr FROM decoded_rr '
    'WHERE device_id = ? AND device_family = ? AND rec_ts >= ? AND rec_ts <= ? '
    'ORDER BY t, beat_index',
    [deviceId, kOuraFamily, from, to],
  );
  return constructWearable(() => _ouraSubstrate(sub, temps, beats, c));
}

Substrate _ouraSubstrate(Substrate sub, List<Map<String, Object?>> temps,
    List<Map<String, Object?>> beats, int c) {
  final skin = <int>[];
  var j = 0;
  for (final t in sub.tsSec) {
    while (j + 1 < temps.length &&
        ((temps[j + 1]['rec_ts'] as num) - t).abs() <=
            ((temps[j]['rec_ts'] as num) - t).abs()) {
      j++;
    }
    final near = j < temps.length &&
        ((temps[j]['rec_ts'] as num) - t).abs() <= c;
    skin.add(near ? ((temps[j]['skin_temp_c'] as num) * 100).round() : 0);
  }
  final rr = [
    for (final b in beats)
      if (plausibleRrOrNull(b['rr'] as num) case final ms?)
        ((b['t'] as num).toDouble(), ms),
  ];
  return Substrate.fromJson(sub.toJson()
    ..['skin_temp'] = skin
    ..['rr_ts_ms'] = [for (final b in rr) b.$1]
    ..['rr_ms'] = [for (final b in rr) b.$2]);
}

/// The ring's temperature rows for [deviceId] over `[from, to]` as a
/// substrate: skin temperature in centi-°C, no HR (0), absent gravity, no
/// beats. Empty when there are none.
Future<Substrate> _ouraTempSubstrate(String deviceId, int from, int to) async {
  final rows = await _ouraTempRows(deviceId, from, to);
  if (rows.isEmpty) return Substrate.empty;
  return constructWearable(() => _ouraColumns(
        deviceId,
        [for (final r in rows) (r['rec_ts'] as num).toInt()],
        List<int>.filled(rows.length, 0),
        [for (final r in rows) ((r['skin_temp_c'] as num) * 100).round()],
      ));
}

/// The ring's per-reading columns as a substrate: HR (0 = none) and skin
/// temperature (centi-°C, 0 = none), absent gravity, no beats.
Substrate _ouraColumns(
    String deviceId, List<int> tsSec, List<int> hr, List<int> skinTemp) {
  final n = tsSec.length;
  final zeros = List<double>.filled(n, 0);
  final none = List<int>.filled(n, -1);
  return Substrate(
    tsSec: tsSec,
    hr: hr,
    rrTsMs: const [],
    rrMs: const [],
    ax: zeros,
    ay: zeros,
    az: zeros,
    spo2Red: List<int>.filled(n, 0),
    spo2Ir: List<int>.filled(n, 0),
    skinTemp: skinTemp,
    skinContact: List<int>.filled(n, 0),
    stepCount: none,
    hrValid: none,
    bandSleepState: none,
    deviceFamily: kOuraFamily,
    deviceIds: {deviceId},
  );
}

/// `{local day -> last HR, beat or temperature second}` over [deviceId]'s
/// rows: the days this ring alone can put up for derivation.
Future<Map<String, int>> ouraRecTsMaxByDay(String deviceId) async {
  final out = await sparseHrRecTsMaxByDay(kOuraFamily, deviceId);
  // The last beat per 5 minutes is enough to name the day.
  final beats = await (await LocalDb.instance).rawQuery(
    'SELECT MAX(rec_ts) AS rec_ts FROM decoded_rr '
    'WHERE device_id = ? AND device_family = ? GROUP BY rec_ts / 300',
    [deviceId, kOuraFamily],
  );
  for (final r in [...beats, ...await _ouraTempRows(deviceId)]) {
    final t = (r['rec_ts'] as num).toInt();
    final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(t * 1000));
    if (t > (out[day] ?? 0)) out[day] = t;
  }
  return out;
}

/// Two of the ring's step records closer than this are one: a record covers a
/// minute at least, and one read again under a later clock record is stamped a
/// second or two off its first copy.
const int kOuraSameRecordMs = 30 * 1000;

/// [deviceId]'s steps in [rows] (one day's `observation` rows), or null when it
/// sent none. Every other device banks its day's total, so the newest row is it;
/// the ring sends a count per record, and the day is their sum.
int? ouraStepSum(String deviceId, Iterable<Map<String, Object?>> rows) {
  final own = [
    for (final o in rows)
      if (o['device_id'] == deviceId && o['key'] == 'steps' && o['value'] is num)
        ((o['ts_ms'] as num).toInt(), o['value'] as num),
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  num sum = 0;
  int? last;
  for (final (t, n) in own) {
    if (last != null && t - last < kOuraSameRecordMs) continue;
    last = t;
    sum += n;
  }
  return sum > 0 ? sum.round() : null;
}

/// Ring [deviceId]'s active calories on [date] for a wearer of [weightKg], off the
/// activity levels stored for that day's minutes.
Future<MetCalories> ouraMetCalories(
    String? deviceId, String date, double? weightKg) async {
  final from = localDayStartSec(date), to = localDayEndSec(date);
  final rows = deviceId == null || from == null || to == null
      ? const <Map<String, Object?>>[]
      : await (await LocalDb.instance).rawQuery(
          'SELECT rec_ts, dev_met FROM decoded_onehz '
          'WHERE device_id = ? AND device_family = ? AND rec_ts > ? '
          'AND rec_ts < ? AND dev_met IS NOT NULL ORDER BY rec_ts',
          [deviceId, kOuraFamily, from - kOuraSameRecordMs ~/ 1000, to],
        );
  return ouraMetCaloriesOf([
    for (final r in rows)
      ((r['rec_ts'] as num).toInt(), (r['dev_met'] as num).toDouble()),
  ], from ?? 0, to ?? 0, weightKg);
}

/// [ouraMetCalories] of the day `[from, to)` off [minutes], oldest first: when each
/// was (epoch seconds) and its level. What a minute has above 1.5 times rest counts
/// ([ana.Calories.activeMetMinutes]). One read twice, under two clocks, is stamped a
/// second or two apart and counts once, on the day of its first stamp.
MetCalories ouraMetCaloriesOf(
    List<(int, double)> minutes, int from, int to, double? weightKg) {
  final levels = <double>[];
  int? last;
  for (final (sec, met) in minutes) {
    if (last != null && (sec - last) * 1000 < kOuraSameRecordMs) continue;
    last = sec;
    if (sec >= from && sec < to) levels.add(met);
  }
  if (levels.isEmpty) return (kcal: null, absent: needInputNote('device_met'));
  final kcal = ana.Calories.activeKcalFromMetMinutes(
      ana.Calories.activeMetMinutes(levels), weightKg);
  return (kcal: kcal, absent: kcal == null ? needInputNote('weight_kg') : null);
}

/// The active calories in a ring's stored [day], or null. One stored before they came
/// off the activity level holds a figure off heart rate, which is not the ring's.
num? ouraCalories(Map day) =>
    day['calories_method'] == kDeviceMetMethod ? scalar(day, 'calories') : null;

/// The longest hole between two of the ring's own heart rates inside one rest.
/// They come every 5 minutes. A limit of our own, checked on an Oura Ring 5: a rest
/// in the evening is to stay apart from the night after it.
const int kOuraRestGapSec = 15 * 60;

/// The same for judging a time in bed the ring reported (`wholeBedtimes`). Where a
/// sync closed the report in the middle of a night, the ring's next heart rate comes
/// sooner than this; where the night was over, a rest after it begins later. Inside a
/// night a hole can be longer, so this is no measure of how long one is. A limit of
/// our own, checked on an Oura Ring 5.
const int kOuraReportGapSec = 10 * 60;

/// How long after a rest's last heart rate it counts as over. The ring sends
/// them up to six at a time, so a night still going can look half an hour old.
const int kOuraRestOverSec = 45 * 60;

/// How long the ring must have been worn in the window WITHOUT sending a heart
/// rate for its sending one to mean rest.
const int kOuraSilentWornSec = 3 * 3600;

/// The newest second [deviceId] was read to: its last row, or its last complete
/// sync when it had nothing newer to send (the ring was taken off).
Future<int> ouraEdgeSec(String deviceId) async => math.max(
      await _newestRowSec(deviceId),
      await LocalDb.getCursorInt(wearableSyncedCursor(kOuraFamily)) ?? 0,
    );

Future<int> _newestRowSec(String deviceId) async {
  final newest = await (await LocalDb.instance).rawQuery(
    'SELECT MAX(t) AS t FROM ('
    'SELECT MAX(ts_ms) AS t FROM decoded_onehz WHERE device_id = ? '
    'AND $kReadingRowSql '
    'UNION ALL SELECT MAX(ts_ms) FROM decoded_rr WHERE device_id = ?)',
    [deviceId, deviceId],
  );
  return ((newest.first['t'] as num?) ?? 0) ~/ 1000;
}

/// The stretches in `[from, to]` over which the ring kept sending its OWN heart
/// rate, oldest first, and its newest row's second. A Ring 5 does so only while
/// its wearer rests: a stretch can begin well after the time in bed the ring reports
/// hours later, and ends about where that does.
///
/// Empty where that does not hold: a ring that measures around the clock is
/// never worn for [kOuraSilentWornSec] without a heart rate. A stretch still
/// going at [to] runs past it, so it is not taken for one that ended there.
Future<({List<({int startSec, int endSec})> rests, int newestSec})> ouraRests(
    String deviceId, int from, int to, {int gapSec = kOuraRestGapSec}) async {
  final db = await LocalDb.instance;
  final args = [deviceId, kOuraFamily, from, to + gapSec];
  final hr = await db.rawQuery(
    'SELECT rec_ts FROM decoded_onehz WHERE device_id = ? '
    'AND device_family = ? AND rec_ts >= ? AND rec_ts <= ? AND hr > 0 '
    'ORDER BY rec_ts',
    args,
  );
  if (hr.isEmpty) return (rests: const <({int startSec, int endSec})>[], newestSec: 0);
  final c = kHrCadenceSec[kOuraFamily]!;
  final rests = <({int startSec, int endSec})>[];
  for (final r in hr) {
    // Each covers the 5 minutes before its stamp.
    final t = (r['rec_ts'] as num).toInt();
    if (rests.isNotEmpty && t - rests.last.endSec <= gapSec) {
      rests.add((startSec: rests.removeLast().startSec, endSec: t));
    } else {
      rests.add((startSec: t - c, endSec: t));
    }
  }
  final worn = <int>{
    for (final r in await db.rawQuery(
      'SELECT DISTINCT rec_ts / $c AS s FROM decoded_onehz WHERE device_id = ? '
      'AND device_family = ? AND rec_ts >= ? AND rec_ts <= ? '
      'AND skin_temp_c >= 30 AND skin_temp_c <= 42 '
      'UNION SELECT DISTINCT rec_ts / $c FROM decoded_rr WHERE device_id = ? '
      'AND device_family = ? AND rec_ts >= ? AND rec_ts <= ?',
      [...args, ...args],
    ))
      (r['s'] as num).toInt() * c,
  };
  final silent = worn
      .where((t) => !rests.any((r) => t + c > r.startSec && t <= r.endSec))
      .length;
  if (silent * c < kOuraSilentWornSec) {
    return (rests: const <({int startSec, int endSec})>[], newestSec: 0);
  }
  return (rests: rests, newestSec: await _newestRowSec(deviceId));
}

/// The ring's night over `[from, to]` (a day's search window) off [ouraRests],
/// for one it neither staged nor reported yet: the longest that is over and
/// ended on the day, as one epoch without stages. Null when there is none of a
/// night's length.
Future<VendorNight?> ouraNight(String deviceId, int from, int to) async {
  final (:rests, :newestSec) = await ouraRests(deviceId, from, to);
  final day = dayLabelOf(DateTime.fromMillisecondsSinceEpoch(to * 1000));
  ({int startSec, int endSec})? best;
  for (final r in rests) {
    if (r.endSec > to ||
        newestSec - r.endSec < kOuraRestOverSec ||
        r.endSec - r.startSec < kVendorNightMinSec ||
        dayLabelOf(DateTime.fromMillisecondsSinceEpoch(r.endSec * 1000)) != day) {
      continue;
    }
    if (best == null ||
        r.endSec - r.startSec > best.endSec - best.startSec) {
      best = r;
    }
  }
  return best == null
      ? null
      : VendorNight(
          deviceId: deviceId,
          source: kDeviceRestNightSource,
          decodedAtSec: newestSec,
          epochs: [VendorEpoch(best.startSec, best.endSec, 'light')],
        );
}

/// The method of [ouraMovementNight].
const String kOuraMovementMethod = 'device_levels_30s';

/// How much the wearer of ring [deviceId] moved over the night in [window] (a
/// stored sleep window: its envelope, or its value), a level per 5 minutes off the
/// ring's own per 30 s ([ana.movementBars]): 0 still to 3 active, null where too
/// little is known. Null with no window, or no level in it.
///
/// Its own shape, not our `restlessness`: that is read off acceleration, which the
/// ring keeps to itself. It covers the time in bed, asleep or not.
Future<Map<String, Object?>?> ouraMovementNight(
    String deviceId, Object? window) async {
  final night = nightWindowSec(window);
  if (night == null) return null;
  final (from, to) = night;
  final rows = await (await LocalDb.instance).rawQuery(
    'SELECT rec_ts, dev_movement_level AS x FROM decoded_onehz '
    'WHERE device_id = ? AND device_family = ? AND rec_ts >= ? '
    'AND rec_ts <= ? AND dev_movement_level IS NOT NULL ORDER BY rec_ts',
    [deviceId, kOuraFamily, from, to + ana.kMovementStepSec],
  );
  return ouraMovementBars([
    for (final r in rows)
      ((r['rec_ts'] as num).toInt(), (r['x'] as num).toInt()),
  ], from, to);
}

/// The method of [ouraSleepEstimate].
const String kOuraSleepEstimateMethod = 'device_movement_30s';

/// How long the wearer of ring [deviceId] was asleep in the night in [window] (a
/// stored sleep window: its envelope, or its value), ESTIMATED from the ring's own
/// movement levels and changes of angle ([ana.sleepFromMovement]): seconds asleep,
/// awake and unknown, the efficiency, and the stretches presumed awake
/// (`awake_stretches`). Null where there is no estimate.
///
/// Only for a time in bed that stands: the one the ring reported, or the user's own
/// ([sleepSource]). The stretch that stands in until the report arrives
/// ([kDeviceRestNightSource]) may still grow.
///
/// KEPT APART ON PURPOSE. It is not the night's `tst_sec`, efficiency or stages, and
/// goes into no series: about half of the time awake is missed, and a third to a half
/// of the single stretches were mostly sleep in sleep labs. Good enough to look at, not
/// to calculate a sleep debt or count awakenings from.
Future<Map<String, Object?>?> ouraSleepEstimate(
    String deviceId, Object? window, String? sleepSource) async {
  final night = nightWindowSec(window);
  if (night == null || !ouraTimeInBedStands(sleepSource)) return null;
  final (from, to) = night;
  final rows = await (await LocalDb.instance).rawQuery(
    'SELECT rec_ts, dev_movement_level AS level, dev_max_angle_deg AS angle '
    'FROM decoded_onehz WHERE device_id = ? AND device_family = ? '
    'AND rec_ts >= ? AND rec_ts <= ? '
    'AND (dev_movement_level IS NOT NULL OR dev_max_angle_deg IS NOT NULL) '
    'ORDER BY rec_ts',
    [deviceId, kOuraFamily, from, to + ana.kMovementSleepStepSec],
  );
  return ouraSleepEstimateOf([
    for (final r in rows)
      if (r['level'] case final num x) ((r['rec_ts'] as num).toInt(), x.toInt()),
  ], [
    for (final r in rows)
      if (r['angle'] case final num x)
        ((r['rec_ts'] as num).toInt(), x.toDouble()),
  ], from, to);
}

/// Whether a night from [sleepSource] is a time in bed there is an estimate for: the
/// ring's report or the user's own, see [ouraSleepEstimate].
bool ouraTimeInBedStands(String? sleepSource) =>
    sleepSource != kDeviceRestNightSource &&
    inBedOnlyNight(sleepSource, kOuraFamily);

/// [ouraSleepEstimate] over `[from, to]` off [levels] and [angles]: when each ended
/// (epoch seconds) and its value. Pure, so a backfill can run it off this isolate.
Map<String, Object?>? ouraSleepEstimateOf(
    List<(int, int)> levels, List<(int, double)> angles, int from, int to) {
  final m = ana.sleepFromMovement(
    levels: [for (final (_, x) in levels) x],
    levelEndSec: [for (final (end, _) in levels) end],
    maxAngleDeg: [for (final (_, x) in angles) x],
    angleEndSec: [for (final (end, _) in angles) end],
    fromSec: from,
    toSec: to,
  );
  return m.value == null
      ? null
      : {
          'method': kOuraSleepEstimateMethod,
          'start_ts': from,
          'end_ts': to,
          ...m.value!.toJson(),
        };
}

/// The first and last second of the night in [window] (a stored sleep window: its
/// envelope, or its value), or null when it holds none.
(int, int)? nightWindowSec(Object? window) {
  final v = window is Map && window['value'] is Map ? window['value'] : window;
  if (v is! Map) return null;
  final on = v['onset_ms'], off = v['offset_ms'];
  if (on is! num || off is! num) return null;
  return ((on / 1000).round(), (off / 1000).round());
}

/// [ouraMovementNight] over `[from, to]` off [steps]: when each ended (epoch
/// seconds) and its level. Pure, so a backfill can run it off this isolate.
Map<String, Object?>? ouraMovementBars(
    List<(int, int)> steps, int from, int to) {
  final bars = ana.movementBars(
    [for (final (_, level) in steps) level],
    [for (final (end, _) in steps) end],
    fromSec: from,
    toSec: to,
  );
  if (bars.every((b) => b.level == null)) return null;
  return {
    'method': kOuraMovementMethod,
    'start_ts': from,
    'end_ts': to,
    'bar_sec': ana.kMovementBarSec,
    'levels': [for (final b in bars) b.level?.index],
  };
}

/// Oura's column of the metric x device table (PLAN §3b, §8), as served.
final Map<String, Cell> kOuraColumn = {
  // The ring's own: the night it staged, the time in bed it reported, or the
  // stretch it measured its wearer at rest.
  'sleep_window': Cell(
    device: 'in_bed_min',
    reason: Why.noNight,
  ),
  'efficiency_awakenings': Cell(
    ours: (d, _) => scalar(d, 'efficiency'),
    ourMethod: 'device_stages',
    reason: Why.noNight,
  ),
  // The ring's own stages. Ours beside them needs its motion, of which only a
  // level per 30 s is decoded.
  'sleep_stages': Cell(device: 'deep_min', reason: Why.noStagedNight),
  'naps': const Cell(reason: Why.notDecoded),
  'sleep_debt_need_sri': Cell(
    ours: (_, x) => at(x, ['sleep_debt', 'value', 'debt_hours']),
    ourMethod: 'device_stages',
    reason: Why.needsThreeNights,
  ),
  'resting_hr': Cell(
    ours: (d, _) => scalar(d, 'rhr'),
    reason: Why.noNightHr,
  ),
  'nadir_dip': Cell(
    ours: (d, _) => scalar(d, 'sleeping_hr_nadir'),
    reason: Why.noNightHr,
  ),
  // Ours off the ring's own beats (a strap's, where one was worn, owns its
  // minutes: [withStrapSessions]); the ring's own RMSSD beside it.
  'hrv': Cell(
    ours: (d, _) => scalar(d, 'rmssd'),
    ourMethod: kRrRingMethod,
    device: 'rmssd',
    reason: Why.noDeviceHrv,
  ),
  'respiratory_rate': Cell(
    ours: (d, _) => scalar(d, 'resp_rate'),
    ourMethod: kRrRingMethod,
    reason: Why.needsBeats,
  ),
  'spo2': Cell(device: 'spo2', reason: Why.noDeviceSpo2),
  'stress': Cell(
    ours: (d, _) => scalar(d, 'stress'),
    ourMethod: kRrRingMethod,
    reason: Why.needsBeats,
  ),
  'skin_temp': Cell(
    ours: (d, _) => scalar(d, 'skin_temp_z'),
    ourMethod: kOuraSkinMethod,
    provisionalAt: const ['wellness', 'skin_temp', 'provisional'],
    reason: Why.needsThreeNightsTemp,
  ),
  // The composite over what we measure off the ring (resting HR, skin
  // temperature, and its beats' HRV where they cover the night); its
  // temperature gate rests on the provisional ring settle band. Until the
  // inputs have 14 nights of baseline, the resting-HR part is estimated.
  'readiness': Cell(
    ours: (d, _) => scalar(d, 'readiness'),
    provisionalAt: const ['clinical', 'readiness_composite', 'provisional'],
    estimated: (d, _) => rhrOnlyReadiness(d),
    estimatedMethod: 'rhr_only_partial',
    reason: Why.needsRhrBaseline,
  ),
  // PLAN §3b: '-'. Not off the ring's beats; and a strap's beats laid over
  // the ring's night are not told apart from the ring's in the substrate, so
  // not the strap's here either.
  // ponytail: serve a strap's once beats carry their source into the night.
  'irregular_rhythm': const Cell(reason: Why.beatsNotSeparated),
  'steps': wearableStepsCell,
  // PLAN §3b: '-'. The ring's own activity level does not stand in for heart rate here.
  'strain': const Cell(reason: Why.notDecoded),
  // Off the ring's activity level and the profile's weight, so no measurement: what
  // the ring serves at best is an estimate, and the method says so.
  'calories': Cell(
    ours: (d, _) => ouraCalories(d),
    ourMethod: kDeviceMetMethod,
    best: MetricClass.estimated,
    reason: Why.noActivityLevelOrWeight,
  ),
  'movement': const Cell(reason: Why.notDecoded),
  'auto_workouts': const Cell(reason: Why.tooSparseForWorkouts),
  'workouts_with_strap': strapWorkoutsCell,
  'hrr': strapHrrCell,
  'baselines_load_illness': Cell(
    ours: (d, _) => at(d, ['baselines', 'resting_hr', 'baseline']),
    reason: Why.needsHistory,
  ),
  'circadian': Cell(
    ours: (_, x) => at(x, ['circadian_cosinor', 'value', 'acrophase_hours']),
    reason: Why.needsThreeDaysHr,
  ),
};

/// [kOuraColumn] for a night a strap's beats own ([ouraStrapOwnsNight]): the
/// rows read off the night's beats are the strap's, not the ring's.
final Map<String, Cell> kOuraStrapNightColumn = {
  ...kOuraColumn,
  for (final row in const ['hrv', 'respiratory_rate', 'stress'])
    row: Cell(
      ours: kOuraColumn[row]!.ours,
      ourMethod: kRrStrapMethod,
      device: kOuraColumn[row]!.device,
      reason: kOuraColumn[row]!.reason,
    ),
};

/// Whether a flagged-on strap's beats own most of ring [deviceId]'s night in
/// [window] (a stored sleep window: its envelope, or its value), by the rule
/// [withStrapSessions] merges them by: one source per [kBeatSourceBucketMs],
/// the one with most beats in it, ties to the ring.
Future<bool> ouraStrapOwnsNight(String deviceId, Object? window) async {
  final ids = LocalDb.sessionSensorSources;
  final v = window is Map && window['value'] is Map ? window['value'] : window;
  if (ids.isEmpty || v is! Map) return false;
  final on = v['onset_ms'], off = v['offset_ms'];
  if (on is! num || off is! num) return false;
  final db = await LocalDb.instance;
  final rows = await db.rawQuery(
    "SELECT CASE WHEN source IN (${ids.map((s) => "'$s'").join(', ')}) "
    "THEN source ELSE '' END AS src, "
    'COALESCE(beat_ts_ms, rr_ts_ms) AS t, rr_ms AS rr FROM decoded_rr '
    'WHERE ((device_id = ? AND device_family = ?) '
    'OR source IN (${ids.map((s) => "'$s'").join(', ')})) '
    'AND rec_ts >= ? AND rec_ts <= ?',
    [deviceId, kOuraFamily, on ~/ 1000 - 60, off ~/ 1000 + 60],
  );
  final beats = [
    for (final r in rows)
      if (plausibleRrOrNull(r['rr'] as num) != null &&
          (r['t'] as num) >= on &&
          (r['t'] as num) <= off)
        ((r['t'] as num) ~/ kBeatSourceBucketMs, r['src']),
  ];
  final owner = ownerBy(beats);
  var strap = 0;
  for (final (g, src) in beats) {
    if (owner[g] == src) strap += src == '' ? -1 : 1;
  }
  return strap > 0;
}
