// An Oura's archived radio frames read back into dated records, for the one-shot
// backfills (the oura_*_backfill.dart beside it).

import 'dart:isolate';
import 'dart:typed_data';

import 'package:openstrap_protocol/openstrap_protocol.dart';

/// How far after its receipt a record may seem to be written: the two clocks
/// differ by seconds. Beyond that the date is wrong.
const int kOuraReceivedSlackMs = 300000;

/// The longest envelope taken for one. An Oura Ring 5's stay well below it; a
/// length read at the wrong place is mostly far above.
const int kOuraMaxEnvelope = 4096;

/// Reads archived frames, in the order they arrived, into the records of the
/// wanted kinds, dated. Every frame the ring sent is there, but as it came over the radio: chunks
/// of a transfer, with the ring's own clock and no date. The records are put back
/// together as the adapter does, and dated by the clock records among them.
///
/// The archive keeps a frame once however often it came, so a sync that asked
/// again for what a broken one had begun can be there without its first chunks.
/// A plain reader would then take data for a length and lose its place for good.
class OuraArchiveReplay {
  /// The record types taken.
  final Set<int> tags;

  OuraArchiveReplay(this.tags);

  /// The records, each with when it was written and when it was received (epoch
  /// ms), in no order. One dated after it was received is the reader's to refuse
  /// ([kOuraReceivedSlackMs]).
  final List<({int ms, int capturedAtMs, OuraEvent event})> records = [];

  /// The archive's reasons such a record can be under.
  List<String> get reasons => [
        for (final t in [0x2f, kOuraEvtRingStart, kOuraEvtTimeSync, ...tags])
          'oura_evt_0x${t.toRadixString(16)}',
      ];

  int _lastCapturedMs = 0;

  /// The transfer bytes of the sync being read, and what the one before it left
  /// unfinished.
  final _bytes = BytesBuilder(copy: false);
  Uint8List _rest = Uint8List(0);

  /// This boot's wanted records with when they were received, and clock records
  /// `(ds, unix)`: the counter restarts with the ring, so neither reaches past.
  final _held = <(OuraEvent, int)>[];
  final _clocks = <(int, int)>[];

  Future<void> add(List<int> bytes, int capturedAtMs) async {
    // A minute between two frames is the next sync.
    if ((capturedAtMs - _lastCapturedMs).abs() > 60000) await _endTransfer();
    _lastCapturedMs = capturedAtMs;
    for (final f in parseOuraNotification(bytes) ?? const <OuraFrame>[]) {
      final chunk = ouraExtChunkData(f);
      if (chunk != null) {
        _bytes.add(chunk);
      } else if (parseOuraEvent(f) case final e? when _wanted(e.tag, tags)) {
        // The older download: one record a frame.
        await _endTransfer();
        _event(e);
      }
    }
  }

  Future<void> _endTransfer() async {
    if (_bytes.isEmpty) return;
    final now = _bytes.takeBytes();
    final rest = _rest, tags = this.tags;
    // Off this isolate where it is a long one.
    final (events, left) = now.length > 32 * 1024
        ? await Isolate.run(() => _read(rest, now, tags))
        : _read(rest, now, tags);
    _rest = left;
    events.forEach(_event);
  }

  /// The wanted records in [now], read on from [rest] or afresh, whichever finds
  /// more; and the unfinished end. A tie is afresh: reading on where it belongs
  /// finishes one envelope more, and where it does not it spoils the first.
  static (List<OuraEvent>, Uint8List) _read(
      Uint8List rest, Uint8List now, Set<int> tags) {
    final fresh = _split(now, tags);
    if (rest.isEmpty) return (fresh.$1, fresh.$3);
    final on = _split(Uint8List.fromList([...rest, ...now]), tags);
    return on.$2 > fresh.$2 ? (on.$1, on.$3) : (fresh.$1, fresh.$3);
  }

  /// Walk [b] envelope by envelope: the wanted records, how many there were in
  /// all, and the unfinished end. Where one does not divide into records the
  /// place is lost, and it is found again where two in a row do.
  static (List<OuraEvent>, int, Uint8List) _split(
      Uint8List b, Set<int> tags) {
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
        if (_wanted(r.tag, tags)) out.add(r.toEvent());
      }
      o = next;
    }
    return (out, all, Uint8List(0));
  }

  static bool _wanted(int tag, Set<int> tags) =>
      tags.contains(tag) || tag == kOuraEvtTimeSync || tag == kOuraEvtRingStart;

  void _event(OuraEvent e) {
    if (ouraRingStartResetsClock(e)) {
      _date();
    } else if (decodeTimeSync(e) case final unix?) {
      if (unix * 1000 <= _lastCapturedMs + kOuraReceivedSlackMs) _clocks.add((e.tsDs, unix));
    } else if (tags.contains(e.tag)) {
      _held.add((e, _lastCapturedMs));
    }
  }

  /// Date what is held by the nearest clock record; without one it is dropped.
  void _date() {
    if (_clocks.isEmpty) _held.clear();
    for (final (event, capturedAtMs) in _held) {
      final ds = event.tsDs;
      final c = _clocks.reduce(
          (a, b) => (a.$1 - ds).abs() <= (b.$1 - ds).abs() ? a : b);
      records.add((
        ms: c.$2 * 1000 + (ds - c.$1) * 100,
        capturedAtMs: capturedAtMs,
        event: event,
      ));
    }
    _held.clear();
    _clocks.clear();
  }

  Future<void> finish() async {
    await _endTransfer();
    _date();
  }
}
