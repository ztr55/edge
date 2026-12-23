// The sync of the ACTIVE WEARABLE (a ring or watch) on an install without a
// band. A band holds a live link and is caught up by its own session; a
// wearable is connected, drained and let go, so something has to decide when.
//
// Two triggers, one path ([WearableAutoSync.run]): the app coming to the
// foreground, and the hourly Android wake ([WearableWake]). When a run is due
// is [WearableSyncPolicy]'s decision.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../ble/adapters/_registry.dart';
import '../ble/colmi_link.dart';
import '../ble/coros_link.dart';
import '../ble/garmin_link.dart';
import '../ble/helio_strap_link.dart';
import '../ble/miband_link.dart';
import '../ble/oura_link.dart';
import '../ble/pebble_link.dart';
import '../ble/polar_loop_link.dart';
import '../ble/ultrahuman_link.dart';
import '../compute/inputs/canonical.dart' show activeWearable;
import '../data/db.dart';
import 'file_log.dart';
import 'headless_gate.dart';
import 'paired_device.dart';
import 'reset_gate.dart';
import 'sync_policy.dart';

/// Each wearable's sync by adapter id, in the order a headless wake runs them.
/// Every one no-ops when its device is not paired.
final Map<String, Future<bool> Function()> kWearableSyncs = {
  kOura.id: () => OuraLink.instance.sync(),
  kCoros.id: () => CorosLink.instance.sync(),
  kGarmin.id: () => GarminLink.instance.sync(),
  kUltrahuman.id: () => UltrahumanLink.instance.sync(),
  kMiBand234.id: () => MiBand234Link.instance.sync(),
  kPebble.id: () => PebbleLink.instance.sync(),
  kPolarLoop.id: () => PolarLoopLink.instance.sync(),
  kColmi.id: () => ColmiLink.instance.sync(),
  kHelioStrap.id: () => HelioStrapLink.instance.sync(),
};

/// Unix second of [adapterId]'s last COMPLETE sync. Not the device row's
/// `last_seen`: that moves with every committed batch, so a sync that broke off
/// halfway looks like a finished one there.
String wearableSyncedCursor(String adapterId) => 'wearable_synced_at:$adapterId';

/// Run [adapterId]'s sync and remember when it completed. Every caller goes
/// through here, so an automatic sync knows about a manual one.
Future<bool> syncWearable(String adapterId) async {
  final gen = ResetGate.generation;
  final ok = await (kWearableSyncs[adapterId]?.call() ?? Future.value(false));
  // Not into a store "delete everything" emptied meanwhile.
  if (ok && !ResetGate.changedSince(gen)) {
    await LocalDb.setCursor(
        wearableSyncedCursor(adapterId), '${_nowSec()}');
  }
  return ok;
}

/// Also into the on-device log: a background run has no console attached.
/// Times and outcomes only, never a reading.
void _log(String m) {
  debugPrint('[wearable-sync] $m');
  unawaited(FileLog.write(
      '${DateTime.now().toIso8601String()} [wearable-sync] $m'));
}

int _nowSec() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// Syncs the active wearable when it is due.
class WearableAutoSync {
  WearableAutoSync._();

  static Future<bool>? _running;

  /// When the last automatic attempt started. In memory only: a new process
  /// may always try once.
  static int? _lastTrySec;

  /// Sync the active wearable if [WearableSyncPolicy.due]. True when a sync
  /// ran and completed. Never throws. A call during a run joins it, so the
  /// Android wake keeps its process alive for a sync the app started.
  static Future<bool> run(String trigger) =>
      _running ??= _run(trigger).whenComplete(() => _running = null);

  static Future<bool> _run(String trigger) async {
    try {
      if (ResetGate.active) return false;
      // The band's own paths sync the paired wearables too.
      if (await PairedDevice.load() != null) return false;
      final adapter = (await activeWearable())?.$2;
      if (adapter == null) return false;
      final now = _nowSec();
      final done = await LocalDb.getCursorInt(wearableSyncedCursor(adapter));
      if (!WearableSyncPolicy.due(
          nowSec: now, lastCompleteSec: done, lastTrySec: _lastTrySec)) {
        return false;
      }
      _lastTrySec = now;
      _log('$adapter: start ($trigger), last complete '
          'sync ${done == null ? 'never' : '${(now - done) ~/ 60} min ago'}');
      final ok = await syncWearable(adapter);
      _log('$adapter: '
          '${ok ? 'complete' : 'NOT complete'} after ${_nowSec() - now} s');
      return ok;
    } catch (e) {
      _log('skipped: $e');
      return false;
    }
  }

  @visibleForTesting
  static void resetForTest() {
    _running = null;
    _lastTrySec = null;
  }
}

/// The hourly Android wake (WearableSyncWorker.kt). It runs in the app's own
/// engine and isolate, so it shares [WearableAutoSync] and every link's state
/// with the app. iOS has its own background task (ios_bg_task.dart).
class WearableWake {
  WearableWake._();

  static const _ch = MethodChannel('openstrap/wearable_sync');
  static const String gateOwner = 'android_wearable_wake';

  /// Call once from main(): listens for wakes, and takes the one that started
  /// this process, if any.
  static Future<void> init() async {
    if (!Platform.isAndroid) return;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'wake') unawaited(onWake());
    });
    unawaited(onWake());
  }

  /// Take a waiting wake and run the sync. The worker is released either way.
  @visibleForTesting
  static Future<void> onWake() async {
    try {
      if (await _ch.invokeMethod<bool>('takeWake') != true) return;
      try {
        await HeadlessSyncGate.tryRun<bool>(
            gateOwner, () => WearableAutoSync.run('hourly'));
      } finally {
        await _ch.invokeMethod<void>('wakeDone');
      }
    } catch (e) {
      _log('wake failed: $e');
    }
  }

  /// Keep the hourly schedule while a wearable is the only source, drop it
  /// otherwise. Safe to call repeatedly.
  static Future<void> setScheduled(bool on) async {
    if (!Platform.isAndroid) return;
    try {
      await _ch.invokeMethod<void>(on ? 'schedule' : 'cancel');
    } catch (e) {
      _log('schedule failed: $e');
    }
  }
}
