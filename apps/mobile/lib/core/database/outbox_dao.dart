import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'app_database.dart';

/// One queued offline mutation.
class OutboxEntry {
  const OutboxEntry({
    required this.id,
    required this.clientUuid,
    required this.entity,
    required this.operation,
    required this.payload,
    required this.createdAt,
    this.attempts = 0,
    this.lastError,
    this.status = 'pending',
  });

  final int id;
  final String clientUuid;
  final String entity;
  final String operation;
  final Map<String, dynamic> payload;
  final DateTime createdAt;
  final int attempts;
  final String? lastError;
  final String status;

  factory OutboxEntry.fromRow(Map<String, Object?> row) => OutboxEntry(
        id: row['id']! as int,
        clientUuid: row['client_uuid']! as String,
        entity: row['entity']! as String,
        operation: row['operation']! as String,
        payload: Map<String, dynamic>.from(
          json.decode(row['payload']! as String) as Map<dynamic, dynamic>,
        ),
        createdAt: DateTime.parse(row['created_at']! as String),
        attempts: (row['attempts'] as int?) ?? 0,
        lastError: row['last_error'] as String?,
        status: (row['status'] as String?) ?? 'pending',
      );

  /// The shape `/api/v1/sync/push` expects.
  Map<String, dynamic> toSyncOperation() => <String, dynamic>{
        'client_uuid': clientUuid,
        'entity': entity,
        'operation': operation,
        'client_updated_at': createdAt.toUtc().toIso8601String(),
        'payload': payload,
      };
}

/// Reads and writes for the offline outbox.
class OutboxDao {
  const OutboxDao(this._database, {this.owner = AppDatabase.legacyOwner});

  final AppDatabase _database;
  final String owner;

  /// Park repeatedly rejected entries for manual retry.
  static const int maxAttempts = 5;

  Database get _db => _database.raw;

  Future<void> enqueue({
    required String clientUuid,
    required String entity,
    required Map<String, dynamic> payload,
    String operation = 'create',
  }) =>
      _db.transaction((Transaction txn) => _enqueue(
            txn,
            clientUuid,
            entity,
            operation,
            payload,
          ));

  Future<void> _enqueue(
    Transaction txn,
    String clientUuid,
    String entity,
    String operation,
    Map<String, dynamic> payload,
  ) async {
    final String encoded = json.encode(payload);
    final List<Map<String, Object?>> rows = await txn.query(
      AppDatabase.outboxTable,
      where: 'owner = ? AND client_uuid = ?',
      whereArgs: <Object?>[owner, clientUuid],
    );
    if (rows.isNotEmpty) {
      final Map<String, Object?> existing = rows.single;
      if (existing['entity'] != entity ||
          existing['operation'] != operation ||
          existing['payload'] != encoded) {
        throw StateError(
            'The operation ID already belongs to a queued change.');
      }
      return;
    }
    await txn.insert(AppDatabase.outboxTable, <String, Object?>{
      'owner': owner,
      'client_uuid': clientUuid,
      'entity': entity,
      'operation': operation,
      'payload': encoded,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'status': 'pending',
    });
  }

  /// Move the active draft into the outbox in a single durable write.
  Future<void> enqueueFinishedWorkout(
    String clientUuid,
    Map<String, dynamic> payload,
  ) =>
      _db.transaction((Transaction txn) async {
        await _enqueue(txn, clientUuid, 'workout_session', 'create', payload);
        final int removed = await txn.delete(
          AppDatabase.activeSessionTable,
          where: 'owner = ? AND client_uuid = ?',
          whereArgs: <Object?>[owner, clientUuid],
        );
        if (removed != 1) throw StateError('The active workout has changed.');
      });

  Future<List<OutboxEntry>> pending({int limit = 100, int afterId = 0}) async {
    final List<Map<String, Object?>> rows = await _db.query(
      AppDatabase.outboxTable,
      where: 'owner = ? AND status = ? AND id > ?',
      whereArgs: <Object?>[owner, 'pending', afterId],
      orderBy: 'id ASC',
      limit: limit,
    );
    return rows.map(OutboxEntry.fromRow).toList();
  }

  Future<int> _count(String status) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS count FROM ${AppDatabase.outboxTable} '
      'WHERE owner = ? AND status = ?',
      <Object?>[owner, status],
    );
    return (rows.single['count'] as int?) ?? 0;
  }

  Future<int> pendingCount() => _count('pending');
  Future<int> failedCount() => _count('failed');

  Future<void> markSynced(String clientUuid) async {
    await _db.delete(
      AppDatabase.outboxTable,
      where: 'owner = ? AND client_uuid = ?',
      whereArgs: <Object?>[owner, clientUuid],
    );
  }

  Future<void> markFailed(String clientUuid, String error) =>
      _db.transaction((Transaction txn) async {
        final List<Map<String, Object?>> rows = await txn.query(
          AppDatabase.outboxTable,
          where: 'owner = ? AND client_uuid = ?',
          whereArgs: <Object?>[owner, clientUuid],
        );
        if (rows.isNotEmpty) {
          await _recordFailure(txn, OutboxEntry.fromRow(rows.single), error);
        }
      });

  Future<void> _recordFailure(
    Transaction txn,
    OutboxEntry entry,
    String error, {
    bool conflict = false,
  }) async {
    final int attempts = entry.attempts + 1;
    await txn.update(
      AppDatabase.outboxTable,
      <String, Object?>{
        'attempts': attempts,
        'last_error': error,
        'status': conflict || attempts >= maxAttempts ? 'failed' : 'pending',
      },
      where: 'owner = ? AND id = ?',
      whereArgs: <Object?>[owner, entry.id],
    );
  }

  /// Apply only unambiguous results for this request, in one SQLite transaction.
  Future<List<OutboxEntry>> applyResults(
    List<OutboxEntry> sent,
    Object? results,
  ) async {
    final Map<String, Map<dynamic, dynamic>> byId =
        <String, Map<dynamic, dynamic>>{};
    final Set<String> repeated = <String>{};
    if (results is List<dynamic>) {
      for (final dynamic result in results) {
        if (result is! Map<dynamic, dynamic>) continue;
        final Object? clientUuid = result['client_uuid'];
        if (clientUuid is! String) continue;
        if (byId.containsKey(clientUuid)) repeated.add(clientUuid);
        byId[clientUuid] = result;
      }
    }

    return _db.transaction((Transaction txn) async {
      final List<OutboxEntry> acknowledged = <OutboxEntry>[];
      for (final OutboxEntry entry in sent) {
        final Map<dynamic, dynamic>? result = byId[entry.clientUuid];
        if (result == null ||
            result['entity'] != entry.entity ||
            repeated.contains(entry.clientUuid)) {
          continue;
        }
        final Object? status = result['status'];
        if (status == 'applied' || status == 'duplicate') {
          final int removed = await txn.delete(
            AppDatabase.outboxTable,
            where: 'owner = ? AND id = ?',
            whereArgs: <Object?>[owner, entry.id],
          );
          if (removed == 1) acknowledged.add(entry);
        } else if (status == 'failed' || status == 'conflict') {
          await _recordFailure(
            txn,
            entry,
            '${result['message'] ?? 'Sync failed'}',
            conflict: status == 'conflict',
          );
        }
      }
      return acknowledged;
    });
  }

  Future<void> retryFailed() async {
    await _db.update(
      AppDatabase.outboxTable,
      <String, Object?>{'status': 'pending', 'attempts': 0, 'last_error': null},
      where: 'owner = ? AND status = ?',
      whereArgs: <Object?>[owner, 'failed'],
    );
  }

  Future<List<OutboxEntry>> all() async {
    final List<Map<String, Object?>> rows = await _db.query(
      AppDatabase.outboxTable,
      where: 'owner = ?',
      whereArgs: <Object?>[owner],
      orderBy: 'id ASC',
    );
    return rows.map(OutboxEntry.fromRow).toList();
  }
}
