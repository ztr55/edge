// The automatic sync of a ring or watch on an install without a band: when it
// is due, what counts as complete, and that two triggers never run two syncs.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/ble/adapters/_registry.dart';
import 'package:openstrap_edge/compute/inputs/canonical.dart';
import 'package:openstrap_edge/data/db.dart';
import 'package:openstrap_edge/sync/background_sync.dart';
import 'package:openstrap_edge/sync/headless_gate.dart';
import 'package:openstrap_edge/sync/reset_gate.dart';
import 'package:openstrap_edge/sync/sync_policy.dart';
import 'package:openstrap_edge/sync/wearable_sync.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ring = 'oura-0a1b2c3d';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WearableSyncPolicy', () {
    bool due({int? done, int? tried}) => WearableSyncPolicy.due(
        nowSec: 100000, lastCompleteSec: done, lastTrySec: tried);

    test('a wearable that never synced is due', () => expect(due(), isTrue));
    test('not before 30 minutes after a complete sync', () {
      expect(due(done: 100000 - 1799), isFalse);
      expect(due(done: 100000 - 1800), isTrue);
    });
    test('an attempt that did not complete is retried after 2 minutes', () {
      expect(due(tried: 100000 - 119), isFalse);
      expect(due(tried: 100000 - 120), isTrue);
    });
    test('a time in the future does not block', () {
      expect(due(done: 100001, tried: 100001), isTrue);
    });
  });

  group('WearableAutoSync', () {
    late Map<String, Future<bool> Function()> real;
    var calls = 0;
    late Future<bool> Function() ringSync;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await LocalDb.close();
      LocalDb.dbName = 'wearable_auto_sync_test.db';
      await databaseFactory.deleteDatabase(
          p.join(await databaseFactory.getDatabasesPath(), LocalDb.dbName));
      await LocalDb.upsertDevice(
          id: _ring, adapterId: kOura.id, remoteId: 'AA:BB', label: 'Ring');
      await LocalDb.setCursor(wearableEnabledCursor(kOura.id), '1');
      real = Map.of(kWearableSyncs);
      calls = 0;
      ringSync = () async => true;
      kWearableSyncs.updateAll((id, _) => () async {
            if (id != kOura.id) return false;
            calls++;
            return ringSync();
          });
      WearableAutoSync.resetForTest();
    });

    tearDown(() async {
      kWearableSyncs.addAll(real);
      ResetGate.resetForTest();
      await LocalDb.close();
    });

    Future<int?> done() => LocalDb.getCursorInt(wearableSyncedCursor(kOura.id));

    test('syncs, remembers it, and is not due again', () async {
      expect(await WearableAutoSync.run('t'), isTrue);
      expect(await done(), isNotNull);
      WearableAutoSync.resetForTest(); // a new process
      expect(await WearableAutoSync.run('t'), isFalse);
      expect(calls, 1);
    });

    test('a sync that did not complete is not remembered as one', () async {
      ringSync = () async => false;
      expect(await WearableAutoSync.run('t'), isFalse);
      expect(await done(), isNull);
      WearableAutoSync.resetForTest();
      ringSync = () async => true;
      expect(await WearableAutoSync.run('t'), isTrue);
    });

    test('a sync that throws is contained', () async {
      ringSync = () async => throw StateError('radio');
      expect(await WearableAutoSync.run('t'), isFalse);
      expect(await done(), isNull);
    });

    test('a manual sync counts', () async {
      await syncPairedSensors();
      expect(calls, 1);
      expect(await WearableAutoSync.run('t'), isFalse);
      expect(calls, 1);
    });

    test('a second trigger joins the running sync', () async {
      final gate = Completer<bool>();
      ringSync = () => gate.future;
      final a = WearableAutoSync.run('a'), b = WearableAutoSync.run('b');
      gate.complete(true);
      expect(await Future.wait([a, b]), [true, true]);
      expect(calls, 1);
    });

    test('a band owns the schedule when one is paired', () async {
      SharedPreferences.setMockInitialValues({'paired_remote_id': 'CC:DD'});
      expect(await WearableAutoSync.run('t'), isFalse);
      expect(calls, 0);
    });

    test('a ring that is switched off is left alone', () async {
      await LocalDb.setCursor(wearableEnabledCursor(kOura.id), '0');
      expect(await WearableAutoSync.run('t'), isFalse);
      expect(calls, 0);
    });

    group('the hourly wake', () {
      const ch = MethodChannel('openstrap/wearable_sync');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      late List<String> native;
      var waiting = true;

      setUp(() {
        HeadlessSyncGate.resetForTest();
        native = [];
        waiting = true;
        messenger.setMockMethodCallHandler(ch, (call) async {
          native.add(call.method);
          return call.method == 'takeWake' ? waiting : null;
        });
      });
      tearDown(() => messenger.setMockMethodCallHandler(ch, null));

      test('syncs, then releases the worker', () async {
        final gate = Completer<bool>();
        ringSync = () => gate.future;
        final wake = WearableWake.onWake();
        await pumpEventQueue();
        expect(native, ['takeWake'], reason: 'released before the sync ended');
        gate.complete(true);
        await wake;
        expect(calls, 1);
        expect(native, ['takeWake', 'wakeDone']);
      });

      test('does nothing without a waiting wake', () async {
        waiting = false;
        await WearableWake.onWake();
        expect(calls, 0);
        expect(native, ['takeWake']);
      });

      test('releases the worker when another sync holds the gate', () async {
        final other = Completer<void>();
        final held = HeadlessSyncGate.tryRun('other', () => other.future);
        await WearableWake.onWake();
        expect(calls, 0);
        expect(native, ['takeWake', 'wakeDone']);
        other.complete();
        await held;
      });

      test('releases the worker when the sync fails', () async {
        ringSync = () async => throw StateError('radio');
        await WearableWake.onWake();
        expect(native, ['takeWake', 'wakeDone']);
      });
    });

    test('nothing starts, and nothing is remembered, across a reset',
        () async {
      ResetGate.enter();
      expect(await WearableAutoSync.run('t'), isFalse);
      expect(calls, 0);
      ResetGate.leave();
      ringSync = () async {
        ResetGate.enter();
        ResetGate.leave();
        return true;
      };
      await WearableAutoSync.run('t');
      expect(calls, 1);
      expect(await done(), isNull);
    });
  });
}
