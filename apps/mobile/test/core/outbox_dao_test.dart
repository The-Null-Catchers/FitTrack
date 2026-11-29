import 'dart:io';

import 'package:fittrack/core/database/app_database.dart';
import 'package:fittrack/core/database/cache_dao.dart';
import 'package:fittrack/core/database/outbox_dao.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// These run against a real in-memory SQLite database, so the offline queue is
/// exercised the same way it behaves on a device.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase database;
  late OutboxDao outbox;
  late CacheDao cache;

  setUp(() async {
    database = await AppDatabase.open(path: inMemoryDatabasePath);
    outbox = OutboxDao(database);
    cache = CacheDao(database);
  });

  tearDown(() async => database.close());

  group('outbox', () {
    test('queues an operation and reports it as pending', () async {
      await outbox.enqueue(
        clientUuid: 'weight-1',
        entity: 'body_weight',
        payload: <String, dynamic>{'weight_kg': 82.4},
      );

      expect(await outbox.pendingCount(), 1);
      final List<OutboxEntry> pending = await outbox.pending();
      expect(pending.single.entity, 'body_weight');
      expect(pending.single.payload['weight_kg'], 82.4);
    });

    test('reusing a client ID preserves the original queued payload', () async {
      await outbox.enqueue(
        clientUuid: 'weight-1',
        entity: 'body_weight',
        payload: <String, dynamic>{'weight_kg': 82.4},
      );
      await expectLater(
        outbox.enqueue(
          clientUuid: 'weight-1',
          entity: 'body_weight',
          payload: <String, dynamic>{'weight_kg': 81.9},
        ),
        throwsStateError,
      );

      expect(await outbox.pendingCount(), 1);
      expect((await outbox.pending()).single.payload['weight_kg'], 82.4);
    });

    test('preserves the order changes were made in', () async {
      for (int index = 0; index < 3; index++) {
        await outbox.enqueue(
          clientUuid: 'op-$index',
          entity: 'water_log',
          payload: <String, dynamic>{'amount_ml': 250},
        );
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }

      final List<OutboxEntry> pending = await outbox.pending();
      expect(
        pending.map((OutboxEntry entry) => entry.clientUuid).toList(),
        <String>['op-0', 'op-1', 'op-2'],
      );
    });

    test('a synced operation leaves the queue', () async {
      await outbox.enqueue(
        clientUuid: 'meal-1',
        entity: 'meal',
        payload: <String, dynamic>{},
      );
      await outbox.markSynced('meal-1');

      expect(await outbox.pendingCount(), 0);
    });

    test('acknowledging one operation keeps the other offline edits pending',
        () async {
      await outbox.enqueue(
        clientUuid: 'workout-1',
        entity: 'workout_session',
        payload: <String, dynamic>{'sets': 1},
      );
      await outbox.enqueue(
        clientUuid: 'workout-2',
        entity: 'workout_session',
        payload: <String, dynamic>{'sets': 2},
      );

      await outbox.markSynced('workout-1');

      expect(await outbox.pendingCount(), 1);
      final List<OutboxEntry> pending = await outbox.pending();
      expect(pending.single.clientUuid, 'workout-2');
      expect(pending.single.payload['sets'], 2);
    });

    test('stays pending while retries remain, then parks as failed', () async {
      await outbox.enqueue(
        clientUuid: 'meal-1',
        entity: 'meal',
        payload: <String, dynamic>{},
      );

      for (int attempt = 1; attempt < OutboxDao.maxAttempts; attempt++) {
        await outbox.markFailed('meal-1', 'boom');
        expect(await outbox.pendingCount(), 1, reason: 'attempt $attempt');
      }

      await outbox.markFailed('meal-1', 'boom');
      expect(await outbox.pendingCount(), 0);
      expect(await outbox.failedCount(), 1);
    });

    test('a manual retry puts parked work back in the queue', () async {
      await outbox.enqueue(
        clientUuid: 'meal-1',
        entity: 'meal',
        payload: <String, dynamic>{},
      );
      for (int attempt = 0; attempt <= OutboxDao.maxAttempts; attempt++) {
        await outbox.markFailed('meal-1', 'boom');
      }
      expect(await outbox.failedCount(), 1);

      await outbox.retryFailed();
      expect(await outbox.pendingCount(), 1);
      expect(await outbox.failedCount(), 0);
    });

    test('serialises to the shape the sync endpoint expects', () async {
      await outbox.enqueue(
        clientUuid: 'weight-1',
        entity: 'body_weight',
        payload: <String, dynamic>{'weight_kg': 82.4},
      );

      final Map<String, dynamic> operation =
          (await outbox.pending()).single.toSyncOperation();
      expect(operation['client_uuid'], 'weight-1');
      expect(operation['entity'], 'body_weight');
      expect(operation['operation'], 'create');
      expect(operation['payload'], <String, dynamic>{'weight_kg': 82.4});
      expect(operation['client_updated_at'], isA<String>());
    });
  });

  test('later batches drain while malformed acknowledgments retain their rows',
      () async {
    for (int index = 0; index < 126; index++) {
      await outbox.enqueue(
        clientUuid: 'water-$index',
        entity: 'water_log',
        payload: <String, dynamic>{'amount_ml': 250},
      );
    }
    final List<OutboxEntry> first = await outbox.pending(limit: 50);
    Map<String, dynamic> applied(OutboxEntry entry) => <String, dynamic>{
          'client_uuid': entry.clientUuid,
          'entity': entry.entity,
          'status': 'applied',
        };
    final List<OutboxEntry> acknowledged = await outbox.applyResults(
      first,
      <Object>[
        applied(first[0]),
        applied(first[0]),
        applied(first[1])..['entity'] = 'meal',
        applied(first[2])..['status'] = 'conflict',
        for (final OutboxEntry entry in first.skip(3)) applied(entry),
      ],
    );
    expect(acknowledged.length, 47);
    expect(await outbox.failedCount(), 1);
    final List<OutboxEntry> second =
        await outbox.pending(limit: 50, afterId: first.last.id);
    expect(second.length, 50);
    await outbox.applyResults(second, second.map(applied).toList());
    final List<OutboxEntry> last =
        await outbox.pending(limit: 50, afterId: second.last.id);
    expect(last.length, 26);
    await outbox.applyResults(last, last.map(applied).toList());
    expect(await outbox.pendingCount(), 2);
    await outbox.retryFailed();
    expect(await outbox.pendingCount(), 3);
    expect(await outbox.failedCount(), 0);
  });

  test('SQLite version 1 keeps queued entries with the known account',
      () async {
    final Directory directory =
        await Directory.systemTemp.createTemp('fittrack_schema_v1');
    addTearDown(() => directory.delete(recursive: true));
    final String path = '${directory.path}/fittrack.db';
    final Database old = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (Database db, int _) async {
          await db.execute(
            'CREATE TABLE outbox (id INTEGER PRIMARY KEY AUTOINCREMENT, '
            'client_uuid TEXT UNIQUE, entity TEXT, operation TEXT, payload TEXT, '
            'created_at TEXT, attempts INTEGER, last_error TEXT, status TEXT)',
          );
          await db.execute(
              'CREATE INDEX idx_outbox_status ON outbox (status, created_at)');
          await db.execute(
              'CREATE TABLE cache (key TEXT PRIMARY KEY, payload TEXT, updated_at TEXT)');
          await db.execute(
              'CREATE TABLE active_session (id INTEGER PRIMARY KEY, client_uuid TEXT, payload TEXT, updated_at TEXT)');
        },
      ),
    );
    await old.insert('outbox', <String, Object?>{
      'client_uuid': 'legacy-queued-workout',
      'entity': 'workout_session',
      'operation': 'create',
      'payload': '{"total_sets":2}',
      'created_at': '2026-01-01T00:00:00Z',
      'attempts': 0,
      'status': 'pending',
    });
    await old.close();

    final AppDatabase upgraded = await AppDatabase.open(path: path);
    addTearDown(upgraded.close);
    await upgraded.claimLegacyData('first-account');
    await upgraded.claimLegacyData('second-account');
    final OutboxEntry migrated =
        (await OutboxDao(upgraded, owner: 'first-account').pending()).single;
    expect(migrated.payload['total_sets'], 2);
    expect(
        await OutboxDao(upgraded, owner: 'second-account').pendingCount(), 0);
  });

  group('cache', () {
    test('round-trips a document', () async {
      await cache.write(CacheDao.dashboardKey, <String, dynamic>{'streak': 5});

      final CachedDocument? cached = await cache.read(CacheDao.dashboardKey);
      expect(cached, isNotNull);
      expect(cached!.asMap['streak'], 5);
    });

    test('overwrites rather than appending', () async {
      await cache.write(CacheDao.dashboardKey, <String, dynamic>{'streak': 5});
      await cache.write(CacheDao.dashboardKey, <String, dynamic>{'streak': 6});

      expect((await cache.read(CacheDao.dashboardKey))!.asMap['streak'], 6);
    });

    test('returns null for a key that was never written', () async {
      expect(await cache.read('nothing-here'), isNull);
    });

    test('deletes a whole prefix', () async {
      await cache.write(CacheDao.exerciseSearchKey('chest'), <dynamic>[]);
      await cache.write(CacheDao.exerciseSearchKey('back'), <dynamic>[]);
      await cache.write(CacheDao.dashboardKey, <String, dynamic>{});

      await cache.deletePrefix('exercises.');

      expect(await cache.read(CacheDao.exerciseSearchKey('chest')), isNull);
      expect(await cache.read(CacheDao.dashboardKey), isNotNull);
    });
  });

  group('account deletion', () {
    test('clears every local table', () async {
      await outbox.enqueue(
        clientUuid: 'op-1',
        entity: 'meal',
        payload: <String, dynamic>{},
      );
      await cache.write(CacheDao.dashboardKey, <String, dynamic>{});

      await database.clear();

      expect(await outbox.pendingCount(), 0);
      expect(await cache.read(CacheDao.dashboardKey), isNull);
    });
  });
}
