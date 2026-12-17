import 'dart:async';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// The on-device SQLite database.
///
/// Three tables carry the whole offline story:
///
/// * `outbox` — mutations made while offline, replayed to `/sync/push` in
///   order. Each row carries the `client_uuid` the server treats as an
///   idempotency key, so a retried batch can never double-write.
/// * `cache` — JSON documents (exercise library, programs, dashboard) keyed by
///   a stable string, so every screen has something to render without a
///   network round trip.
/// * `active_session` — the in-progress workout, written on every set so
///   closing the app mid-workout loses nothing.
///
/// sqflite is used directly rather than through Drift or Isar: the schema is
/// small and stable, and keeping it codegen-free means the build has no
/// generation step that can drift out of sync with the source.
class AppDatabase {
  AppDatabase._(this._db);

  final Database _db;

  Database get raw => _db;

  static const String outboxTable = 'outbox';
  static const String cacheTable = 'cache';
  static const String activeSessionTable = 'active_session';
  static const int _version = 2;
  static const String legacyOwner = 'legacy';

  static Future<AppDatabase> open({String? path}) async {
    final String databasePath =
        path ?? p.join(await getDatabasesPath(), 'fittrack.db');

    final Database db = await openDatabase(
      databasePath,
      version: _version,
      onConfigure: (Database db) async {
        await db.execute('PRAGMA foreign_keys = ON');
      },
      onCreate: _createSchema,
      onUpgrade: _upgradeSchema,
    );
    return AppDatabase._(db);
  }

  static Future<void> _createSchema(Database db, int version) async {
    await db.execute('CREATE TABLE local_metadata (key TEXT PRIMARY KEY)');

    await db.execute('''
      CREATE TABLE $outboxTable (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        owner TEXT NOT NULL,
        client_uuid TEXT NOT NULL,
        entity TEXT NOT NULL,
        operation TEXT NOT NULL DEFAULT 'create',
        payload TEXT NOT NULL,
        created_at TEXT NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        status TEXT NOT NULL DEFAULT 'pending',
        UNIQUE (owner, client_uuid)
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_outbox_status ON $outboxTable (owner, status, id)',
    );

    await db.execute('''
      CREATE TABLE $cacheTable (
        owner TEXT NOT NULL,
        key TEXT NOT NULL,
        payload TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (owner, key)
      )
    ''');

    await db.execute('''
      CREATE TABLE $activeSessionTable (
        owner TEXT PRIMARY KEY,
        client_uuid TEXT NOT NULL,
        payload TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
  }

  static Future<void> _upgradeSchema(Database db, int from, int to) async {
    if (from < 2) {
      await db.execute('DROP INDEX idx_outbox_status');
      for (final String table in _accountTables) {
        await db.execute('ALTER TABLE $table RENAME TO ${table}_v1');
      }
      await _createSchema(db, to);
      await db.execute(
        'INSERT INTO $outboxTable (id, owner, client_uuid, entity, operation, '
        'payload, created_at, attempts, last_error, status) '
        'SELECT id, ?, client_uuid, entity, operation, payload, created_at, '
        'attempts, last_error, status FROM ${outboxTable}_v1',
        <Object?>[legacyOwner],
      );
      await db.execute(
        'INSERT INTO $cacheTable (owner, key, payload, updated_at) '
        'SELECT ?, key, payload, updated_at FROM ${cacheTable}_v1',
        <Object?>[legacyOwner],
      );
      await db.execute(
        'INSERT INTO $activeSessionTable (owner, client_uuid, payload, updated_at) '
        'SELECT ?, client_uuid, payload, updated_at FROM ${activeSessionTable}_v1',
        <Object?>[legacyOwner],
      );
      for (final String table in _accountTables) {
        await db.execute('DROP TABLE ${table}_v1');
      }
    }
  }

  static const List<String> _accountTables = <String>[
    outboxTable,
    cacheTable,
    activeSessionTable,
  ];

  Future<void> close() => _db.close();

  /// Only a session already stored when the app starts can claim v1 data.
  Future<void> claimLegacyData(String? owner) async {
    await _db.transaction((Transaction txn) async {
      final List<Map<String, Object?>> claimed = await txn.query(
        'local_metadata',
        where: 'key = ?',
        whereArgs: <Object?>['legacy_claimed'],
      );
      if (claimed.isNotEmpty) return;
      await txn
          .insert('local_metadata', <String, Object?>{'key': 'legacy_claimed'});
      if (owner == null) return;
      for (final String table in _accountTables) {
        await txn.update(
          table,
          <String, Object?>{'owner': owner},
          where: 'owner = ?',
          whereArgs: <Object?>[legacyOwner],
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
    });
  }

  /// Remove the local data of an explicitly deleted account.
  Future<void> clear({String owner = legacyOwner}) async {
    await _db.transaction((Transaction txn) async {
      for (final String table in _accountTables) {
        await txn
            .delete(table, where: 'owner = ?', whereArgs: <Object?>[owner]);
      }
    });
  }
}
