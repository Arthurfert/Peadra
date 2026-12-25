import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sqlite_crdt/sqlite_crdt.dart';
import 'package:uuid/uuid.dart';

import '../models/account.dart';
import '../models/description.dart';
import '../models/goal.dart';
import '../models/tag.dart';
import '../models/transaction.dart';
import '../models/recurring_transaction.dart';
import '../models/stock_line.dart';

import '../utils/constants.dart';
import '../../sync/storage/crdt_database_service.dart' show syncTables;
import '../services/currency_service.dart';
import '../services/auth_service.dart';
import '../services/encryption_service.dart';
import '../services/recurring_service.dart';
import '../i18n/translator.dart';

class DatabaseManager {
  static SqliteCrdt? _database;
  String? _dbPath;
  String? _userId;
  final Map<String, String?> _settingCache = {};
  final Map<String, String?> _appSettingCache = {};
  final Map<String, String> _descriptionCache = {};
  final Map<String, double?> _exchangeRateCache = {};
  // ciphertext -> plaintext amount. Ciphertext never maps to two plaintexts, so
  // this is safe across reads and key changes; cleared only when the user
  // changes to avoid retaining another account's data.
  final Map<String, Decimal> _amountCache = {};
  final Map<String, String?> _accountCurrencyCache = {};
  SecretKey? _encryptionKey;
  final Uuid _uuid = const Uuid();

  // Notifies UI that a changeset received from a paired device has been applied
  // to the local database, so mounted views can reload freshly synced data.
  final StreamController<void> _remoteDataController =
      StreamController<void>.broadcast();

  DatabaseManager._();
  static final DatabaseManager instance = DatabaseManager._();

  String? get userId => _userId;
  bool get isEncrypted => _encryptionKey != null;
  String? get dbPath => _dbPath;

  /// Fires after a remote changeset (from a sync) is applied locally.
  Stream<void> get onRemoteDataApplied => _remoteDataController.stream;

  /// Notifies listeners that remote data just landed (called by the sync layer).
  void notifyRemoteDataApplied() {
    _remoteDataController.add(null);
  }

  /// The CRDT-backed database. Every write is timestamped with an HLC so that
  /// changesets can later be exchanged between devices.
  Future<SqliteCrdt> get database async {
    _database ??= await _openDatabase();
    return _database!;
  }

  // ==================== ENCRYPTION ====================

  SecretKey? get encryptionKey => _encryptionKey;

  Future<void> setEncryptionKey(SecretKey key) async {
    _encryptionKey = key;
  }

  void clearEncryptionKey() {
    _encryptionKey = null;
    _amountCache.clear();
  }

  Future<String?> _encrypt(String? plaintext) async {
    if (plaintext == null || plaintext.isEmpty || _encryptionKey == null) {
      return plaintext;
    }
    // Never fall back to plaintext: a transient failure must abort the write,
    // not silently store unencrypted data in an encrypted database.
    return await EncryptionService.encrypt(plaintext, _encryptionKey!);
  }

  Future<String?> _decrypt(String? ciphertext) async {
    if (ciphertext == null || ciphertext.isEmpty || _encryptionKey == null) {
      return ciphertext;
    }
    try {
      return await EncryptionService.decrypt(ciphertext, _encryptionKey!);
    } catch (_) {
      return ciphertext;
    }
  }

  Future<String?> _decryptValue(dynamic value) async {
    if (value == null) return null;
    if (value is num) return value.toString();
    return _decrypt(value.toString());
  }

  Future<Decimal> _decryptAmount(dynamic encrypted) async {
    if (encrypted == null) return Decimal.zero;
    if (encrypted is Decimal) return encrypted;
    if (encrypted is num) return Decimal.parse(encrypted.toString());
    final s = encrypted.toString();
    if (s.isEmpty || _encryptionKey == null) {
      return Decimal.tryParse(s) ?? Decimal.zero;
    }
    final cached = _amountCache[s];
    if (cached != null) return cached;
    try {
      final decrypted = await _decrypt(s);
      final amount = Decimal.tryParse(decrypted ?? '') ?? Decimal.zero;
      _amountCache[s] = amount;
      return amount;
    } catch (_) {
      return Decimal.tryParse(s) ?? Decimal.zero;
    }
  }

  String _newId() => _uuid.v4();

  // ==================== DATABASE OPEN / MIGRATION ====================

  @visibleForTesting
  Future<void> migrateDatabaseForTest(String path) => _migrateToV7(path);

  @visibleForTesting
  Future<void> upgradeForTest(
    CrdtTableExecutor db,
    int oldVersion,
    int newVersion,
  ) =>
      _onUpgrade(db, oldVersion, newVersion);

  /// Binds an in-memory production-schema CRDT for isolated tests, re-pointing
  /// the singleton's [database] so `migrateEncryptionKey` etc. can be driven.
  @visibleForTesting
  Future<SqliteCrdt> openInMemoryForTest({String? userId}) async {
    final crdt = await SqliteCrdt.openInMemory(
      singleInstance: false,
      version: dbVersion,
      onCreate: _onCreate,
    );
    _database = crdt;
    if (userId != null) _userId = userId;
    return crdt;
  }

  Future<SqliteCrdt> _openDatabase() async {
    final path = await _resolveDbPath();
    _dbPath = path;

    final file = File(path);
    if (file.existsSync() && await _needsMigration(path)) {
      await _migrateToV7(path);
    }

    final crdt = await SqliteCrdt.open(
      path,
      version: dbVersion,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
    return crdt;
  }

  Future<String> _resolveDbPath() async {
    if (Platform.isAndroid || Platform.isIOS) {
      final dir = await getApplicationDocumentsDirectory();
      return join(dir.path, dbName);
    }
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.current.path;
    final oldDir = Directory(join(home, '.Peadra'));
    final peadraDir = Directory(join(home, '.peadra'));
    if (oldDir.existsSync() && !peadraDir.existsSync()) {
      await oldDir.rename(peadraDir.path);
    }
    if (!peadraDir.existsSync()) {
      await peadraDir.create(recursive: true);
    }
    return join(peadraDir.path, dbName);
  }

  Future<bool> _needsMigration(String path) async {
    try {
      final db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      final version = await db.getVersion();
      await db.close();
      return version < 7;
    } catch (_) {
      return false;
    }
  }

  /// One-time migration from the pre-CRDT schema (v1-v6) to v7.
  /// The old file is left untouched until the new database is fully built, then
  /// swapped in place.
  Future<void> _migrateToV7(String path) async {
    final srcPath = '$path.migrate_src';
    final tmpPath = '$path.migrate_tmp';

    await File(path).copy(srcPath);
    final tmpFile = File(tmpPath);
    if (tmpFile.existsSync()) await tmpFile.delete();

    try {
      final crdt = await SqliteCrdt.open(
        tmpPath,
        version: dbVersion,
        onCreate: _onCreate,
      );
      try {
        await _copyLegacyData(srcPath, crdt);
      } finally {
        await crdt.close();
      }

      final oldFile = File(path);
      if (oldFile.existsSync()) await oldFile.delete();
      await File(tmpPath).rename(path);
    } finally {
      final src = File(srcPath);
      if (src.existsSync()) await src.delete();
    }
  }

  Future<void> _copyLegacyData(String srcPath, SqliteCrdt crdt) async {
    final src = await databaseFactoryFfi.openDatabase(
      srcPath,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    try {
      final tables = (await src.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
      )).map((r) => r['name'] as String).toSet();

      // users: old int id -> new uuid
      final userMap = <int, String>{};
      if (tables.contains('users')) {
        final rows = await src.query('users', orderBy: 'id');
        for (final r in rows) {
          final newId = _newId();
          userMap[r['id'] as int] = newId;
          await crdt.execute(
            'INSERT INTO users (id, username, password_hash, created_at) '
            'VALUES (?1, ?2, ?3, ?4)',
            [
              newId,
              r['username'] as String,
              r['password_hash'] as String,
              r['created_at'] as String?,
            ],
          );
        }
      }

      String? uid(dynamic oldId) => userMap[oldId];

      // Each table is remapped to fresh UUIDs, so foreign keys must be
      // translated through the owning table's map (not the user map).
      final accountMap = <int, String>{};
      if (tables.contains('accounts')) {
        final rows = await src.query('accounts', orderBy: 'id');
        for (final r in rows) {
          final newUserId = uid(r['user_id']);
          if (newUserId == null) continue;
          final newId = _newId();
          accountMap[r['id'] as int] = newId;
          await crdt.execute(
            'INSERT INTO accounts (id, user_id, name, type, color, currency, starting_amount, created_at) '
            'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)',
            [
              newId,
              newUserId,
              r['name'],
              r['type'],
              r['color'],
              r['currency'],
              r['starting_amount'],
              r['created_at'],
            ],
          );
        }
      }

      final descriptionMap = <int, String>{};
      if (tables.contains('descriptions')) {
        final rows = await src.query('descriptions', orderBy: 'id');
        for (final r in rows) {
          final newUserId = uid(r['user_id']);
          if (newUserId == null) continue;
          final newId = _newId();
          descriptionMap[r['id'] as int] = newId;
          await crdt.execute(
            'INSERT INTO descriptions (id, user_id, name, created_at) '
            'VALUES (?1, ?2, ?3, ?4)',
            [newId, newUserId, r['name'], r['created_at']],
          );
        }
      }

      final tagMap = <int, String>{};
      if (tables.contains('tags')) {
        final rows = await src.query('tags', orderBy: 'id');
        for (final r in rows) {
          final newUserId = uid(r['user_id']);
          if (newUserId == null) continue;
          final newId = _newId();
          tagMap[r['id'] as int] = newId;
          await crdt.execute(
            'INSERT INTO tags (id, user_id, name, color, created_at) '
            'VALUES (?1, ?2, ?3, ?4, ?5)',
            [newId, newUserId, r['name'], r['color'], r['created_at']],
          );
        }
      }

      final recurringMap = <int, String>{};
      if (tables.contains('recurring_transactions')) {
        final rows = await src.query('recurring_transactions', orderBy: 'id');
        for (final r in rows) {
          final newUserId = uid(r['user_id']);
          if (newUserId == null) continue;
          final newId = _newId();
          recurringMap[r['id'] as int] = newId;
          await crdt.execute(
            'INSERT INTO recurring_transactions (id, user_id, account_id, description_id, tag_id, amount, transaction_type, currency, notes, frequency, interval, day_of_week, day_of_month, start_date, end_date, next_due_date, active, created_at, updated_at) '
            'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19)',
            [
              newId,
              newUserId,
              r['account_id'] != null ? accountMap[r['account_id']] : null,
              r['description_id'] != null ? descriptionMap[r['description_id']] : null,
              r['tag_id'] != null ? tagMap[r['tag_id']] : null,
              r['amount'],
              r['transaction_type'],
              r['currency'],
              r['notes'],
              r['frequency'],
              r['interval'],
              r['day_of_week'],
              r['day_of_month'],
              r['start_date'],
              r['end_date'],
              r['next_due_date'],
              r['active'],
              r['created_at'],
              r['updated_at'],
            ],
          );
        }
      }

      if (tables.contains('transactions')) {
        final rows = await src.query('transactions', orderBy: 'id');
        for (final r in rows) {
          final newUserId = uid(r['user_id']);
          if (newUserId == null) continue;
          await crdt.execute(
            'INSERT INTO transactions (id, user_id, account_id, description_id, tag_id, date, amount, transaction_type, currency, notes, recurring_id, created_at, updated_at) '
            'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)',
            [
              _newId(),
              newUserId,
              r['account_id'] != null ? accountMap[r['account_id']] : null,
              r['description_id'] != null ? descriptionMap[r['description_id']] : null,
              r['tag_id'] != null ? tagMap[r['tag_id']] : null,
              r['date'],
              r['amount'],
              r['transaction_type'],
              r['currency'],
              r['notes'],
              r['recurring_id'] != null ? recurringMap[r['recurring_id']] : null,
              r['created_at'],
              r['updated_at'],
            ],
          );
        }
      }

      if (tables.contains('recurring_exceptions')) {
        final rows = await src.query('recurring_exceptions', orderBy: 'id');
        for (final r in rows) {
          final newRecurringId = recurringMap[r['recurring_id']];
          if (newRecurringId == null) continue;
          await crdt.execute(
            'INSERT INTO recurring_exceptions (id, recurring_id, date, created_at) '
            'VALUES (?1, ?2, ?3, ?4)',
            [_newId(), newRecurringId, r['date'], r['created_at']],
          );
        }
      }

      if (tables.contains('imported_files')) {
        final rows = await src.query('imported_files', orderBy: 'id');
        for (final r in rows) {
          final newUserId = uid(r['user_id']);
          if (newUserId == null) continue;
          await crdt.execute(
            'INSERT INTO imported_files (id, user_id, file_hash, filename, imported_at) '
            'VALUES (?1, ?2, ?3, ?4, ?5)',
            [_newId(), newUserId, r['file_hash'], r['filename'], r['imported_at']],
          );
        }
      }

      if (tables.contains('settings')) {
        final rows = await src.query('settings', orderBy: 'id');
        for (final r in rows) {
          // Pre-v7 stored app-global settings (e.g. last_username) under
          // user_id 0; keep them as global settings in v7. Rows belonging to
          // users that did not migrate are dropped.
          final oldUserId = r['user_id'] as int?;
          final newUserId =
              (oldUserId == null || oldUserId == globalSettingsUserId)
                  ? globalSettingsUserId
                  : uid(oldUserId);
          if (newUserId == null) continue;
          await crdt.execute(
            'INSERT INTO settings (user_id, "key", value) VALUES (?1, ?2, ?3)',
            [newUserId, r['key'], r['value']],
          );
        }
      }

      if (tables.contains('encryption_meta')) {
        final rows = await src.query('encryption_meta');
        for (final r in rows) {
          await crdt.execute(
            'INSERT INTO encryption_meta ("key", value) VALUES (?1, ?2)',
            [r['key'], r['value']],
          );
        }
      }

      if (tables.contains('exchange_rates')) {
        final rows = await src.query('exchange_rates');
        for (final r in rows) {
          await crdt.execute(
            'INSERT INTO exchange_rates (from_currency, to_currency, rate, updated_at) '
            'VALUES (?1, ?2, ?3, ?4)',
            [r['from_currency'], r['to_currency'], r['rate'], r['updated_at']],
          );
        }
      }
    } finally {
      await src.close();
    }
  }

  Future<void> _onCreate(CrdtTableExecutor db, int version) async {
    await db.execute('''
      CREATE TABLE users (
        id TEXT PRIMARY KEY,
        username TEXT NOT NULL UNIQUE,
        password_hash TEXT NOT NULL,
        password_salt TEXT,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
      )
    ''');

    await db.execute('''
      CREATE TABLE accounts (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        name TEXT NOT NULL,
        type TEXT NOT NULL DEFAULT 'savings' CHECK(type IN ('checking', 'savings', 'stock')),
        color TEXT DEFAULT '#1976D2',
        currency TEXT DEFAULT 'EUR',
        starting_amount REAL DEFAULT 0,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        deleted_at DATE,
        is_default INTEGER NOT NULL DEFAULT 0,
        UNIQUE(user_id, name),
        FOREIGN KEY (user_id) REFERENCES users(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE descriptions (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        name TEXT NOT NULL,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        UNIQUE(user_id, name),
        FOREIGN KEY (user_id) REFERENCES users(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE transactions (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        account_id TEXT,
        description_id TEXT,
        tag_id TEXT,
        date DATE NOT NULL,
        amount REAL NOT NULL,
        transaction_type TEXT NOT NULL CHECK(transaction_type IN ('income', 'expense', 'transfer')),
        currency TEXT DEFAULT 'EUR',
        notes TEXT,
        recurring_id TEXT,
        pinned INTEGER NOT NULL DEFAULT 0,
        is_hidden INTEGER NOT NULL DEFAULT 0,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (user_id) REFERENCES users(id),
        FOREIGN KEY (account_id) REFERENCES accounts(id),
        FOREIGN KEY (description_id) REFERENCES descriptions(id),
        FOREIGN KEY (tag_id) REFERENCES tags(id),
        FOREIGN KEY (recurring_id) REFERENCES recurring_transactions(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE exchange_rates (
        from_currency TEXT NOT NULL,
        to_currency TEXT NOT NULL,
        rate REAL NOT NULL,
        updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (from_currency, to_currency)
      )
    ''');

    await db.execute('''
      CREATE TABLE imported_files (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        file_hash TEXT NOT NULL,
        filename TEXT,
        imported_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        UNIQUE(user_id, file_hash),
        FOREIGN KEY (user_id) REFERENCES users(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE settings (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id TEXT NOT NULL,
        "key" TEXT NOT NULL,
        value TEXT,
        UNIQUE(user_id, "key"),
        FOREIGN KEY (user_id) REFERENCES users(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE encryption_meta (
        "key" TEXT PRIMARY KEY,
        value TEXT
      )
    ''');

    await db.execute('''
      CREATE TABLE tags (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        name TEXT NOT NULL,
        color TEXT DEFAULT '#1976D2',
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        UNIQUE(user_id, name),
        FOREIGN KEY (user_id) REFERENCES users(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE recurring_transactions (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        account_id TEXT,
        dest_account_id TEXT,
        description_id TEXT,
        tag_id TEXT,
        amount REAL NOT NULL,
        transaction_type TEXT NOT NULL CHECK(transaction_type IN ('income', 'expense', 'transfer')),
        currency TEXT DEFAULT 'EUR',
        notes TEXT,
        frequency TEXT NOT NULL CHECK(frequency IN ('daily', 'weekly', 'monthly', 'yearly')),
        interval INTEGER DEFAULT 1,
        day_of_week INTEGER,
        day_of_month INTEGER,
        start_date DATE NOT NULL,
        end_date DATE,
        next_due_date DATE NOT NULL,
        active INTEGER DEFAULT 1,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (user_id) REFERENCES users(id),
        FOREIGN KEY (account_id) REFERENCES accounts(id),
        FOREIGN KEY (dest_account_id) REFERENCES accounts(id),
        FOREIGN KEY (description_id) REFERENCES descriptions(id),
        FOREIGN KEY (tag_id) REFERENCES tags(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE recurring_exceptions (
        id TEXT PRIMARY KEY,
        recurring_id TEXT NOT NULL,
        date DATE NOT NULL,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        UNIQUE(recurring_id, date),
        FOREIGN KEY (recurring_id) REFERENCES recurring_transactions(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE goals (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        kind TEXT NOT NULL DEFAULT 'total_assets' CHECK(kind IN ('total_assets', 'account', 'tag', 'sub_account')),
        name TEXT,
        account_id TEXT,
        tag_id TEXT,
        transaction_type TEXT NOT NULL DEFAULT '',
        target_amount REAL NOT NULL DEFAULT 0,
        saved_amount REAL NOT NULL DEFAULT 0,
        currency TEXT DEFAULT 'EUR',
        period TEXT NOT NULL DEFAULT 'monthly' CHECK(period IN ('monthly', 'custom')),
        deadline DATE,
        start_date DATE,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (user_id) REFERENCES users(id),
        FOREIGN KEY (account_id) REFERENCES accounts(id),
        FOREIGN KEY (tag_id) REFERENCES tags(id)
      )
    ''');

    await _createStockTables(db);

    await _createIndexes(db);
  }

  /// Stock tables are created before [DatabaseManager._onUpgrade]'s older
  /// `_createIndexes` calls, because [syncTables] already lists them.
  Future<void> _createStockTables(CrdtTableExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS stock_lines (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        account_id TEXT NOT NULL,
        ticker TEXT NOT NULL,
        name TEXT NOT NULL,
        quantity INTEGER NOT NULL DEFAULT 0,
        buy_price REAL NOT NULL DEFAULT 0,
        currency TEXT DEFAULT 'USD',
        bought_at DATE NOT NULL,
        buy_cost REAL NOT NULL DEFAULT 0,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (user_id) REFERENCES users(id),
        FOREIGN KEY (account_id) REFERENCES accounts(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS stock_sales (
        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        account_id TEXT NOT NULL,
        line_id TEXT NOT NULL,
        date DATE NOT NULL,
        quantity INTEGER NOT NULL DEFAULT 0,
        sell_price REAL NOT NULL DEFAULT 0,
        proceeds REAL NOT NULL DEFAULT 0,
        realized_gain REAL NOT NULL DEFAULT 0,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (user_id) REFERENCES users(id),
        FOREIGN KEY (account_id) REFERENCES accounts(id),
        FOREIGN KEY (line_id) REFERENCES stock_lines(id)
      )
    ''');

    // Legacy manual cash rows. New deposits/withdrawals are standard
    // transfers, but old rows still count in the cash ledger.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS stock_cash_flows (        id TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        account_id TEXT NOT NULL,
        date DATE NOT NULL,
        amount REAL NOT NULL DEFAULT 0,
        note TEXT,
        created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
        FOREIGN KEY (user_id) REFERENCES users(id),
        FOREIGN KEY (account_id) REFERENCES accounts(id)
      )
    ''');

    // Public market data cached for offline display; never synced.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS stock_quotes (
        ticker TEXT PRIMARY KEY,
        name TEXT,
        currency TEXT DEFAULT 'USD',
        price REAL NOT NULL DEFAULT 0,
        history TEXT,
        updated_at TIMESTAMP
      )
    ''');
  }

  Future<void> _onUpgrade(CrdtTableExecutor db, int oldVersion, int newVersion) async {
    if (oldVersion < 13) {
      await _createStockTables(db);
    }
    // v7 -> v8: budget goals.
    if (oldVersion < 8) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS goals (
          id TEXT PRIMARY KEY,
          user_id TEXT NOT NULL,
          kind TEXT NOT NULL DEFAULT 'total_assets' CHECK(kind IN ('total_assets', 'account', 'tag')),
          account_id TEXT,
          tag_id TEXT,
          transaction_type TEXT NOT NULL DEFAULT '',
          target_amount REAL NOT NULL DEFAULT 0,
          currency TEXT DEFAULT 'EUR',
          period TEXT NOT NULL DEFAULT 'monthly' CHECK(period IN ('monthly', 'custom')),
          deadline DATE,
          start_date DATE,
          created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
          FOREIGN KEY (user_id) REFERENCES users(id),
          FOREIGN KEY (account_id) REFERENCES accounts(id),
          FOREIGN KEY (tag_id) REFERENCES tags(id)
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_goals_user ON goals(user_id)',
      );
    }
    // v8 -> v9: indexes for recurring/goal/account lookups.
    // _createIndexes is idempotent (IF NOT EXISTS), so re-running it
    // backfills the new indexes on existing databases.
    if (oldVersion < 9) {
      await _createIndexes(db);
    }
    // v9 -> v10: pinned flag on transactions. Not a schema rebuild: the
    // added column keeps every existing row (is_deleted etc.) and CRDT
    // metadata intact, and syncs as a normal column change.
    if (oldVersion < 10) {
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0',
      );
    }
    // v10 -> v11: deletion date on accounts. Lets totals exclude a deleted
    // account's starting amount from the deletion date onward while keeping
    // historical statistics intact. Backfills existing tombstones with the
    // date their row was last written (best known deletion time).
    if (oldVersion < 11) {
      await db.execute(
        'ALTER TABLE accounts ADD COLUMN deleted_at DATE',
      );
      await db.execute(
        "UPDATE accounts SET deleted_at = substr(modified, 1, 10) "
        "WHERE is_deleted = 1 AND deleted_at IS NULL",
      );
    }
    // v11 -> v12: per-user password salt + sync watermark indexes.
    // Existing users keep `password_salt = NULL` and are upgraded lazily on
    // their next successful login (legacy SHA-256 hash still accepted).
    if (oldVersion < 12) {
      await db.execute('ALTER TABLE users ADD COLUMN password_salt TEXT');
      await _createIndexes(db);
    }
    // v12 -> v13: Stock Market account type and holdings. Widening the
    // accounts.type CHECK requires a table rebuild; CRDT metadata and
    // tombstones are copied explicitly so sync stays intact.
    if (oldVersion < 13) {
      await db.execute('''
        CREATE TABLE accounts_v13 (
          id TEXT PRIMARY KEY,
          user_id TEXT NOT NULL,
          name TEXT NOT NULL,
          type TEXT NOT NULL DEFAULT 'savings' CHECK(type IN ('checking', 'savings', 'stock')),
          color TEXT DEFAULT '#1976D2',
          currency TEXT DEFAULT 'EUR',
          starting_amount REAL DEFAULT 0,
          created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
          deleted_at DATE,
          UNIQUE(user_id, name),
          FOREIGN KEY (user_id) REFERENCES users(id)
        )
      ''');
      await db.execute(
        'INSERT INTO accounts_v13 (id, user_id, name, type, color, currency, '
        'starting_amount, created_at, deleted_at, is_deleted, hlc, node_id, modified) '
        'SELECT id, user_id, name, type, color, currency, starting_amount, '
        'created_at, deleted_at, is_deleted, hlc, node_id, modified FROM accounts',
      );
      await db.execute('DROP TABLE accounts');
      await db.execute('ALTER TABLE accounts_v13 RENAME TO accounts');
      await _createIndexes(db);
    }
    // v13 -> v14: hidden flag for stock realized gains/losses. They count in
    // dashboard income/expense but stay out of the standard transaction list.
    if (oldVersion < 14) {
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN is_hidden INTEGER NOT NULL DEFAULT 0',
      );
    }
    // v14 -> v15: default account used to preselect the account in the new
    // transaction modal.
    if (oldVersion < 15) {
      await db.execute(
        'ALTER TABLE accounts ADD COLUMN is_default INTEGER NOT NULL DEFAULT 0',
      );
    }
    // v15 -> v16: sub-account goals. The kind CHECK has to be widened, which
    // SQLite only allows through a table rebuild; CRDT metadata and
    // tombstones are copied explicitly so sync stays intact.
    if (oldVersion < 16) {
      await db.execute('''
        CREATE TABLE goals_v16 (
          id TEXT PRIMARY KEY,
          user_id TEXT NOT NULL,
          kind TEXT NOT NULL DEFAULT 'total_assets' CHECK(kind IN ('total_assets', 'account', 'tag', 'sub_account')),
          name TEXT,
          account_id TEXT,
          tag_id TEXT,
          transaction_type TEXT NOT NULL DEFAULT '',
          target_amount REAL NOT NULL DEFAULT 0,
          saved_amount REAL NOT NULL DEFAULT 0,
          currency TEXT DEFAULT 'EUR',
          period TEXT NOT NULL DEFAULT 'monthly' CHECK(period IN ('monthly', 'custom')),
          deadline DATE,
          start_date DATE,
          created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
          FOREIGN KEY (user_id) REFERENCES users(id),
          FOREIGN KEY (account_id) REFERENCES accounts(id),
          FOREIGN KEY (tag_id) REFERENCES tags(id)
        )
      ''');
      await db.execute(
        'INSERT INTO goals_v16 (id, user_id, kind, name, account_id, tag_id, '
        'transaction_type, target_amount, saved_amount, currency, period, '
        'deadline, start_date, created_at, is_deleted, hlc, node_id, modified) '
        'SELECT id, user_id, kind, NULL, account_id, tag_id, '
        'transaction_type, target_amount, 0, currency, period, '
        'deadline, start_date, created_at, is_deleted, hlc, node_id, modified '
        'FROM goals',
      );
      await db.execute('DROP TABLE goals');
      await db.execute('ALTER TABLE goals_v16 RENAME TO goals');
      await _createIndexes(db);
    }
    // v16 -> v17: recurring transfers. A template now references both accounts
    // and may carry the `transfer` type. Widening the CHECK requires a table
    // rebuild; CRDT metadata and tombstones are copied explicitly.
    if (oldVersion < 17) {
      await db.execute('''
        CREATE TABLE recurring_transactions_v17 (
          id TEXT PRIMARY KEY,
          user_id TEXT NOT NULL,
          account_id TEXT,
          dest_account_id TEXT,
          description_id TEXT,
          tag_id TEXT,
          amount REAL NOT NULL,
          transaction_type TEXT NOT NULL CHECK(transaction_type IN ('income', 'expense', 'transfer')),
          currency TEXT DEFAULT 'EUR',
          notes TEXT,
          frequency TEXT NOT NULL CHECK(frequency IN ('daily', 'weekly', 'monthly', 'yearly')),
          interval INTEGER DEFAULT 1,
          day_of_week INTEGER,
          day_of_month INTEGER,
          start_date DATE NOT NULL,
          end_date DATE,
          next_due_date DATE NOT NULL,
          active INTEGER DEFAULT 1,
          created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
          updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
          FOREIGN KEY (user_id) REFERENCES users(id),
          FOREIGN KEY (account_id) REFERENCES accounts(id),
          FOREIGN KEY (dest_account_id) REFERENCES accounts(id),
          FOREIGN KEY (description_id) REFERENCES descriptions(id),
          FOREIGN KEY (tag_id) REFERENCES tags(id)
        )
      ''');
      await db.execute(
        'INSERT INTO recurring_transactions_v17 (id, user_id, account_id, '
        'description_id, tag_id, amount, transaction_type, currency, notes, '
        'frequency, interval, day_of_week, day_of_month, start_date, end_date, '
        'next_due_date, active, created_at, updated_at, is_deleted, hlc, '
        'node_id, modified) '
        'SELECT id, user_id, account_id, description_id, tag_id, amount, '
        'transaction_type, currency, notes, frequency, interval, day_of_week, '
        'day_of_month, start_date, end_date, next_due_date, active, created_at, '
        'updated_at, is_deleted, hlc, node_id, modified '
        'FROM recurring_transactions',
      );
      await db.execute('DROP TABLE recurring_transactions');
      await db.execute(
        'ALTER TABLE recurring_transactions_v17 RENAME TO recurring_transactions',
      );
      await _createIndexes(db);
    }
    // v17 -> v18: stock sale realized gain/loss rows get the `Stock sale` tag
    // so they group under that slice in tag-mode dashboard pies. Older rows
    // had no tag and showed as untagged.
    if (oldVersion < 18) {
      final meta = await db.query(
        'SELECT node_id, modified FROM transactions '
        'WHERE modified IS NOT NULL ORDER BY modified DESC LIMIT 1',
      );
      final nodeId = meta.isNotEmpty
          ? (meta.first['node_id'] as String? ?? _newId())
          : _newId();
      Hlc clock;
      try {
        clock = meta.isNotEmpty && meta.first['modified'] is String
            ? Hlc.parse(meta.first['modified'] as String)
            : Hlc.zero(nodeId);
      } catch (_) {
        clock = Hlc.zero(nodeId);
      }
      // The upgrade executor writes raw SQL, so the CRDT columns that the
      // normal path adds automatically must be supplied here.
      String nextHlc() {
        try {
          clock = clock.increment();
        } catch (_) {
          clock = Hlc.now(clock.nodeId);
        }
        return clock.toString();
      }

      final userRows = await db.query(
        'SELECT DISTINCT user_id FROM transactions WHERE is_hidden = 1 '
        'AND is_deleted = 0 AND tag_id IS NULL',
      );
      for (final row in userRows) {
        final userId = row['user_id'] as String?;
        if (userId == null) continue;
        final existing = await db.query(
          'SELECT id FROM tags WHERE user_id = ? AND lower(name) = ? LIMIT 1',
          [userId, 'stock sale'],
        );
        String tagId;
        if (existing.isNotEmpty) {
          tagId = existing.first['id'] as String;
          final hlc = nextHlc();
          await db.execute(
            'UPDATE tags SET is_deleted = 0, hlc = ?, node_id = ?, '
            'modified = ? WHERE id = ? AND user_id = ?',
            [hlc, clock.nodeId, hlc, tagId, userId],
          );
        } else {
          tagId = 'stock_sale_tag_$userId';
          final occupied = await db.query(
            'SELECT id FROM tags WHERE id = ? LIMIT 1',
            [tagId],
          );
          if (occupied.isNotEmpty) tagId = _newId();
          final hlc = nextHlc();
          await db.execute(
            'INSERT INTO tags (id, user_id, name, color, hlc, node_id, modified) '
            'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)',
            [tagId, userId, 'Stock sale', '#1976D2', hlc, clock.nodeId, hlc],
          );
        }
        final hlc = nextHlc();
        await db.execute(
          'UPDATE transactions SET tag_id = ?, hlc = ?, node_id = ?, '
          'modified = ? WHERE user_id = ? AND is_hidden = 1 '
          'AND is_deleted = 0 AND tag_id IS NULL',
          [tagId, hlc, clock.nodeId, hlc, userId],
        );
      }
    }
  }

  Future<void> _createIndexes(CrdtTableExecutor db) async {
    for (final table in syncTables) {
      // The sync layer filters on `modified`, so without this index every
      // delta change is a full table scan.
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_${table}_modified '
        'ON $table(modified)',
      );
    }
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_transactions_user_date ON transactions(user_id, date)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_transactions_account ON transactions(account_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_transactions_description ON transactions(description_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_transactions_tag ON transactions(tag_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_recurring_user ON recurring_transactions(user_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_recurring_exception ON recurring_exceptions(recurring_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_goals_user ON goals(user_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_transactions_recurring ON transactions(recurring_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_recurring_account ON recurring_transactions(account_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_goals_account ON goals(account_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_goals_tag ON goals(tag_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_accounts_type_user ON accounts(type, user_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_stock_lines_account ON stock_lines(account_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_stock_sales_line ON stock_sales(line_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_stock_cash_flows_account ON stock_cash_flows(account_id)',
    );
  }

  /// Encrypt all existing unencrypted data. Called after login when encryption is first enabled.
  Future<void> migrateToEncryption() async {
    if (_encryptionKey == null) return;
    final db = await database;

    final meta = await db.query(
      'SELECT value FROM encryption_meta WHERE "key" = ?',
      ['version'],
    );
    if (meta.isNotEmpty && meta.first['value'] == '1') return;

    await _encryptAccounts(db);
    await _encryptDescriptions(db);
    await _encryptTransactions(db);
    await _encryptRecurring(db);
    await _encryptGoals(db);
    await _encryptStockLines(db);
    await _encryptStockCashFlows(db);

    await db.execute(
      'INSERT OR REPLACE INTO encryption_meta ("key", value) VALUES (?, ?)',
      ['version', '1'],
    );
  }

  Future<void> reEncryptData(SecretKey newKey) async {
    if (_encryptionKey == null) return;
    await migrateEncryptionKey(_encryptionKey!, newKey);
  }

  /// Re-encrypts the current user's encrypted fields from [oldKey] to [newKey].
  ///
  /// Fields that cannot be decrypted with [oldKey] — plaintext or rows synced
  /// from another device under a different key — are left untouched, so this is
  /// safe on devices holding mixed-key data.
  Future<void> migrateEncryptionKey(SecretKey oldKey, SecretKey newKey) async {
    final db = await database;
    final previousKey = _encryptionKey;
    _encryptionKey = newKey;

    Future<String?> reencrypt(dynamic value) async {
      if (value == null || value.toString().isEmpty) return null;
      try {
        final decrypted =
            await EncryptionService.decrypt(value.toString(), oldKey);
        return await _encrypt(decrypted);
      } catch (_) {
        return null;
      }
    }

    // One transaction: a crash mid-way must not leave some rows under the old
    // key and some under the new one.
    try {
      await db.transaction((txn) async {
        Future<void> updateRow(
          String table,
          Object? id,
          Map<String, String> fields,
        ) async {
          final sets = fields.keys.map((k) => '$k = ?').join(', ');
          await txn.execute(
            'UPDATE $table SET $sets WHERE id = ? AND user_id = ?',
            [...fields.values, id, _userId],
          );
        }

        final acctRows = await txn.query(
          'SELECT id, name, starting_amount FROM accounts WHERE user_id = ? AND is_deleted = 0',
          [_userId],
        );
        for (final row in acctRows) {
          final fields = <String, String>{};
          final name = await reencrypt(row['name']);
          final amount = await reencrypt(row['starting_amount']);
          if (name != null) fields['name'] = name;
          if (amount != null) fields['starting_amount'] = amount;
          if (fields.isNotEmpty) {
            await updateRow('accounts', row['id'], fields);
          }
        }

        final descRows = await txn.query(
          'SELECT id, name FROM descriptions WHERE user_id = ? AND is_deleted = 0',
          [_userId],
        );
        for (final row in descRows) {
          final name = await reencrypt(row['name']);
          if (name != null) {
            await updateRow('descriptions', row['id'], {'name': name});
          }
        }

        // NOTE: this query must select id (used by updateRow) and notes, and
        // must cover all dates — including future pre-generated occurrences.
        final txnRows = await txn.query(
          'SELECT id, amount, notes FROM transactions WHERE user_id = ? AND is_deleted = 0',
          [_userId],
        );
        for (final row in txnRows) {
          final fields = <String, String>{};
          final amount = await reencrypt(row['amount']);
          final notes = await reencrypt(row['notes']);
          if (amount != null) fields['amount'] = amount;
          if (notes != null) fields['notes'] = notes;
          if (fields.isNotEmpty) {
            await updateRow('transactions', row['id'], fields);
          }
        }

        final recRows = await txn.query(
          'SELECT id, amount, notes FROM recurring_transactions WHERE user_id = ? AND is_deleted = 0',
          [_userId],
        );
        for (final row in recRows) {
          final fields = <String, String>{};
          final amount = await reencrypt(row['amount']);
          final notes = await reencrypt(row['notes']);
          if (amount != null) fields['amount'] = amount;
          if (notes != null) fields['notes'] = notes;
          if (fields.isNotEmpty) {
            await updateRow('recurring_transactions', row['id'], fields);
          }
        }

        final goalRows = await txn.query(
          'SELECT id, name, target_amount, saved_amount FROM goals WHERE user_id = ? AND is_deleted = 0',
          [_userId],
        );
        for (final row in goalRows) {
          final fields = <String, String>{};
          final name = await reencrypt(row['name']);
          final amount = await reencrypt(row['target_amount']);
          final saved = await reencrypt(row['saved_amount']);
          if (name != null) fields['name'] = name;
          if (amount != null) fields['target_amount'] = amount;
          if (saved != null) fields['saved_amount'] = saved;
          if (fields.isNotEmpty) {
            await updateRow('goals', row['id'], fields);
          }
        }

        final lineRows = await txn.query(
          'SELECT id, name, buy_price, buy_cost FROM stock_lines '
          'WHERE user_id = ? AND is_deleted = 0',
          [_userId],
        );
        for (final row in lineRows) {
          final fields = <String, String>{};
          final name = await reencrypt(row['name']);
          final buyPrice = await reencrypt(row['buy_price']);
          final buyCost = await reencrypt(row['buy_cost']);
          if (name != null) fields['name'] = name;
          if (buyPrice != null) fields['buy_price'] = buyPrice;
          if (buyCost != null) fields['buy_cost'] = buyCost;
          if (fields.isNotEmpty) {
            await updateRow('stock_lines', row['id'], fields);
          }
        }

        final saleRows = await txn.query(
          'SELECT id, sell_price, proceeds, realized_gain FROM stock_sales '
          'WHERE user_id = ? AND is_deleted = 0',
          [_userId],
        );
        for (final row in saleRows) {
          final fields = <String, String>{};
          final sellPrice = await reencrypt(row['sell_price']);
          final proceeds = await reencrypt(row['proceeds']);
          final gain = await reencrypt(row['realized_gain']);
          if (sellPrice != null) fields['sell_price'] = sellPrice;
          if (proceeds != null) fields['proceeds'] = proceeds;
          if (gain != null) fields['realized_gain'] = gain;
          if (fields.isNotEmpty) {
            await updateRow('stock_sales', row['id'], fields);
          }
        }

        final cashRows = await txn.query(
          'SELECT id, amount, note FROM stock_cash_flows '
          'WHERE user_id = ? AND is_deleted = 0',
          [_userId],
        );
        for (final row in cashRows) {
          final fields = <String, String>{};
          final amount = await reencrypt(row['amount']);
          final note = await reencrypt(row['note']);
          if (amount != null) fields['amount'] = amount;
          if (note != null) fields['note'] = note;
          if (fields.isNotEmpty) {
            await updateRow('stock_cash_flows', row['id'], fields);
          }
        }
      });
    } catch (_) {
      _encryptionKey = previousKey;
      rethrow;
    }
  }

  Future<void> _encryptAccounts(SqliteCrdt db) async {
    final rows = await db.query(
      'SELECT id, name, starting_amount FROM accounts WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in rows) {
      final name = row['name'] as String?;
      final amount = row['starting_amount'] as dynamic;
      final encryptedName = await _encrypt(name);
      final encryptedAmount = amount != null ? await _encrypt(amount.toString()) : null;
      await db.execute(
        'UPDATE accounts SET name = ?, starting_amount = ? WHERE id = ? AND user_id = ?',
        [encryptedName, encryptedAmount, row['id'], _userId],
      );
    }
  }

  Future<void> _encryptDescriptions(SqliteCrdt db) async {
    final rows = await db.query(
      'SELECT id, name FROM descriptions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in rows) {
      final name = row['name'] as String?;
      final encryptedName = await _encrypt(name);
      await db.execute(
        'UPDATE descriptions SET name = ? WHERE id = ? AND user_id = ?',
        [encryptedName, row['id'], _userId],
      );
    }
  }

  Future<void> _encryptTransactions(SqliteCrdt db) async {
    final rows = await db.query(
      'SELECT id, amount, notes FROM transactions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in rows) {
      final amount = row['amount'] as dynamic;
      final notes = row['notes'] as String?;
      final encryptedAmount = amount != null ? await _encrypt(amount.toString()) : null;
      final encryptedNotes = await _encrypt(notes);
      await db.execute(
        'UPDATE transactions SET amount = ?, notes = ? WHERE id = ? AND user_id = ?',
        [encryptedAmount, encryptedNotes, row['id'], _userId],
      );
    }
  }

  Future<void> _encryptRecurring(SqliteCrdt db) async {
    final rows = await db.query(
      'SELECT id, amount, notes FROM recurring_transactions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in rows) {
      final amount = row['amount'] as dynamic;
      final notes = row['notes'] as String?;
      final encryptedAmount = amount != null ? await _encrypt(amount.toString()) : null;
      final encryptedNotes = await _encrypt(notes);
      await db.execute(
        'UPDATE recurring_transactions SET amount = ?, notes = ? WHERE id = ? AND user_id = ?',
        [encryptedAmount, encryptedNotes, row['id'], _userId],
      );
    }
  }

  Future<void> _encryptGoals(SqliteCrdt db) async {
    final rows = await db.query(
      'SELECT id, name, target_amount, saved_amount FROM goals WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in rows) {
      await db.execute(
        'UPDATE goals SET name = ?, target_amount = ?, saved_amount = ? '
        'WHERE id = ? AND user_id = ?',
        [
          await _encrypt(row['name'] as String?),
          await _encrypt(row['target_amount']?.toString()),
          await _encrypt(row['saved_amount']?.toString()),
          row['id'],
          _userId,
        ],
      );
    }
  }

  Future<void> _encryptStockLines(SqliteCrdt db) async {
    final rows = await db.query(
      'SELECT id, name, buy_price, buy_cost FROM stock_lines '
      'WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in rows) {
      await db.execute(
        'UPDATE stock_lines SET name = ?, buy_price = ?, buy_cost = ? '
        'WHERE id = ? AND user_id = ?',
        [
          await _encrypt(row['name'] as String?),
          await _encrypt(row['buy_price']?.toString()),
          await _encrypt(row['buy_cost']?.toString()),
          row['id'],
          _userId,
        ],
      );
    }
    final sales = await db.query(
      'SELECT id, sell_price, proceeds, realized_gain FROM stock_sales '
      'WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in sales) {
      await db.execute(
        'UPDATE stock_sales SET sell_price = ?, proceeds = ?, realized_gain = ? '
        'WHERE id = ? AND user_id = ?',
        [
          await _encrypt(row['sell_price']?.toString()),
          await _encrypt(row['proceeds']?.toString()),
          await _encrypt(row['realized_gain']?.toString()),
          row['id'],
          _userId,
        ],
      );
    }
  }

  Future<void> _encryptStockCashFlows(SqliteCrdt db) async {
    final rows = await db.query(
      'SELECT id, amount, note FROM stock_cash_flows '
      'WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in rows) {
      await db.execute(
        'UPDATE stock_cash_flows SET amount = ?, note = ? '
        'WHERE id = ? AND user_id = ?',
        [
          await _encrypt(row['amount']?.toString()),
          await _encrypt(row['note'] as String?),
          row['id'],
          _userId,
        ],
      );
    }
  }

  // ==================== USER ====================

void setUserId(String userId) {
    _userId = userId;
    _descriptionCache.clear();
    _exchangeRateCache.clear();
    _amountCache.clear();
    _accountCurrencyCache.clear();
    _invalidateTagColorsCache();
    cleanupUnusedDescriptions();
  }

  /// Updates the session user id without seeding defaults or generating
  /// recurring transactions. Used after sync user reconciliation may have
  /// rewritten this user's id to the peer's canonical id, so queries continue
  /// filtering against the id that now owns the data.
  void setSessionUserId(String? userId) {
    if (userId == _userId) return;
    _userId = userId;
    _descriptionCache.clear();
    _exchangeRateCache.clear();
    _amountCache.clear();
    _accountCurrencyCache.clear();
    _invalidateTagColorsCache();
  }

  /// Seeds the three default accounts for the current user when they have none.
  ///
  /// Called after login once the user's language is settled, so the names are
  /// created in the selected language (and encrypted if the DB is encrypted).
  Future<void> ensureDefaultAccounts() async {
    if (_userId == null) return;
    final db = await database;
    final countRows = await db.query(
      'SELECT COUNT(*) as count FROM accounts WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    if (countRows.isNotEmpty && (countRows.first['count'] as num? ?? 0) > 0) {
      return;
    }

    final currency =
        await getSetting('currency', defaultValue: defaultCurrency) ?? defaultCurrency;
    final defaults = [
      (name: Translator.t('acc_checking'), color: '#4CAF50', type: 'checking'),
      (name: Translator.t('acc_savings_a'), color: '#2196F3', type: 'savings'),
      (name: Translator.t('acc_savings_b'), color: '#009688', type: 'savings'),
    ];

    for (final acct in defaults) {
      final encryptedName = await _encrypt(acct.name);
      final encryptedAmount = await _encrypt(Decimal.zero.toString());
      await db.execute(
        'INSERT INTO accounts (id, user_id, name, color, type, currency, starting_amount) '
        'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)',
        [
          _newId(),
          _userId,
          encryptedName,
          acct.color,
          acct.type,
          currency,
          encryptedAmount,
        ],
      );
    }
  }

  // ==================== ACCOUNTS ====================

  static int _compareAccountNames(Account a, Account b) =>
      a.name.toLowerCase().compareTo(b.name.toLowerCase());

  Future<List<Account>> getAllAccounts({bool includeStock = false}) async {
    final db = await database;
    final rows = await db.query(
      'SELECT * FROM accounts WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    final accounts = <Account>[];
    for (final r in rows) {
      final type = r['type'] as String? ?? 'savings';
      if (!includeStock && type == 'stock') continue;
      accounts.add(Account(
        id: r['id'] as String?,
        userId: r['user_id'] as String,
        name: await _decryptValue(r['name']) ?? '',
        type: type,
        color: r['color'] as String? ?? '#1976D2',
        currency: r['currency'] as String? ?? 'EUR',
        startingAmount: await _decryptAmount(r['starting_amount']),
        createdAt: r['created_at'] as String?,
        isDefault: (r['is_default'] as int? ?? 0) == 1,
      ));
    }
    accounts.sort(_compareAccountNames);
    return accounts;
  }

  /// Every Stock Market account, ordered by name (used for the stock view
  /// tabs, the dashboard split and the transfer target list).
  Future<List<Account>> getStockAccounts() async {
    final db = await database;
    final rows = await db.query(
      "SELECT * FROM accounts WHERE user_id = ? AND type = 'stock' AND is_deleted = 0 ORDER BY name",
      [_userId],
    );
    final accounts = <Account>[];
    for (final r in rows) {
      accounts.add(Account(
        id: r['id'] as String?,
        userId: r['user_id'] as String,
        name: await _decryptValue(r['name']) ?? '',
        type: 'stock',
        color: r['color'] as String? ?? '#1976D2',
        currency: r['currency'] as String? ?? 'EUR',
        startingAmount: await _decryptAmount(r['starting_amount']),
        createdAt: r['created_at'] as String?,
        isDefault: (r['is_default'] as int? ?? 0) == 1,
      ));
    }
    accounts.sort(_compareAccountNames);
    return accounts;
  }

  Future<List<AccountWithBalance>> getAccountsWithBalances() async {
    final db = await database;
    final acctRows = await db.query(
      'SELECT * FROM accounts WHERE user_id = ? AND is_deleted = 0 ORDER BY name',
      [_userId],
    );

    final today = DateTime.now().toIso8601String().substring(0, 10);
    final txnRows = await db.query(
      'SELECT transaction_type, amount, account_id FROM transactions WHERE user_id = ? AND is_deleted = 0 AND date <= ?',
      [_userId, today],
    );
    final txnByAccount = <String, List<Map<String, Object?>>>{};
    for (final t in txnRows) {
      final acctId = t['account_id'] as String?;
      if (acctId == null) continue;
      (txnByAccount[acctId] ??= []).add(t);
    }

    final results = <AccountWithBalance>[];
    for (final acctRow in acctRows) {
      final startingAmount = await _decryptAmount(acctRow['starting_amount']);

      Decimal balance = startingAmount;
      for (final txn in txnByAccount[acctRow['id']] ?? const <Map<String, Object?>>[]) {
        final amount = await _decryptAmount(txn['amount']);
        final type = txn['transaction_type'] as String;
        if (type == 'income') {
          balance += amount;
        } else if (type == 'expense') {
          balance -= amount;
        }
      }

      results.add(AccountWithBalance(
        id: acctRow['id'] as String?,
        userId: acctRow['user_id'] as String,
        name: await _decryptValue(acctRow['name']) ?? '',
        type: acctRow['type'] as String? ?? 'savings',
        color: acctRow['color'] as String? ?? '#1976D2',
        currency: acctRow['currency'] as String? ?? 'EUR',
        startingAmount: startingAmount,
        createdAt: acctRow['created_at'] as String?,
        isDefault: (acctRow['is_default'] as int? ?? 0) == 1,
        balance: balance,
      ));
    }
    results.sort(_compareAccountNames);
    return results;
  }

  Future<String?> addAccount(String name, String color, String type, String currency, {Decimal? startingAmount}) async {
    final db = await database;
    try {
      final encryptedName = await _encrypt(name);
      final encryptedAmount = await _encrypt((startingAmount ?? Decimal.zero).toString());
      final id = _newId();
      await db.execute(
        'INSERT INTO accounts (id, user_id, name, color, type, currency, starting_amount) '
        'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)',
        [id, _userId, encryptedName, color, type, currency, encryptedAmount],
      );
      return id;
    } catch (_) {
      return null;
    }
  }

  /// Marks [accountId] as the default account for new transactions, clearing
  /// the flag from every other account. Pass null to clear all.
  Future<void> setDefaultAccount(String? accountId) async {
    final db = await database;
    await db.execute(
      'UPDATE accounts SET is_default = 0 WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    if (accountId != null) {
      await db.execute(
        'UPDATE accounts SET is_default = 1 WHERE id = ? AND user_id = ? AND is_deleted = 0',
        [accountId, _userId],
      );
    }
  }

  Future<bool> updateAccount(String accountId, String name, String color,
      {String? type, String? currency, Decimal? startingAmount, bool updateNameInTransactions = false}) async {
    final db = await database;
    final existing = await db.query(
      'SELECT * FROM accounts WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [accountId, _userId],
    );
    if (existing.isEmpty) return false;
    // A Stock Market account can become a cash account once every holding is
    // sold: only its free cash carries over and the stock history is dropped.
    final oldType = existing.first['type'] as String?;
    final convertingFromStock =
        oldType == 'stock' && type != null && type != 'stock';
    if (convertingFromStock && (await getStockLines(accountId)).isNotEmpty) {
      return false;
    }

    final oldNameEncrypted = existing.first['name'] as String;
    final oldName = await _decrypt(oldNameEncrypted) ?? '';
    final oldCurrency = (existing.first['currency'] as String?) ?? defaultCurrency;
    final effectiveCurrency = currency ?? oldCurrency;

    // Transfers stay linked to the account and keep counting in its balance,
    // so the new starting amount is the cash they do not already cover.
    var effectiveStartingAmount = startingAmount;
    if (convertingFromStock) {
      var carried = await _decryptAmount(existing.first['starting_amount']);
      final flowRows = await db.query(
        'SELECT amount FROM stock_cash_flows WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      for (final row in flowRows) {
        carried += await _decryptAmount(row['amount']);
      }
      final saleRows = await db.query(
        'SELECT proceeds FROM stock_sales WHERE account_id = ? AND user_id = ? '
        'AND is_deleted = 0',
        [accountId, _userId],
      );
      for (final row in saleRows) {
        carried += await _decryptAmount(row['proceeds']);
      }
      final lineRows = await db.query(
        'SELECT buy_cost FROM stock_lines WHERE account_id = ? AND user_id = ? '
        'AND is_deleted = 0',
        [accountId, _userId],
      );
      for (final row in lineRows) {
        carried -= await _decryptAmount(row['buy_cost']);
      }
      effectiveStartingAmount = carried;
    }

    final encryptedName = await _encrypt(name);
    var sql = 'UPDATE accounts SET name = ?, color = ?, currency = ?';
    final args = <Object?>[encryptedName, color, effectiveCurrency];
    if (type != null) {
      sql += ', type = ?';
      args.add(type);
    }
    if (effectiveStartingAmount != null) {
      sql += ', starting_amount = ?';
      args.add(await _encrypt(effectiveStartingAmount.toString()));
    }
    sql += ' WHERE id = ? AND user_id = ?';
    args.add(accountId);
    args.add(_userId);
    await db.execute(sql, args);
    _accountCurrencyCache.remove('${_userId}_$accountId');

    if (convertingFromStock) {
      // Stock rows and the hidden realized gain/loss rows describe the stock
      // tracker; keeping them would double count the carried cash.
      await db.execute(
        'DELETE FROM stock_sales WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      await db.execute(
        'DELETE FROM stock_lines WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      await db.execute(
        'DELETE FROM stock_cash_flows WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      await db.execute(
        'DELETE FROM transactions WHERE account_id = ? AND user_id = ? '
        'AND is_hidden = 1',
        [accountId, _userId],
      );
    }

    if (updateNameInTransactions && oldName != name) {
      await _updateTransferNames(db, oldName, name);
    }

    return true;
  }

  Future<void> _updateTransferNames(SqliteCrdt db, String oldName, String newName) async {
    final txnRows = await db.query(
      'SELECT id, notes FROM transactions WHERE user_id = ? AND is_deleted = 0 AND notes IS NOT NULL',
      [_userId],
    );
    for (final row in txnRows) {
      final notes = row['notes'] as String?;
      if (notes == null || notes.isEmpty) continue;
      final decrypted = await _decrypt(notes);
      if (decrypted == null) continue;
      final oldTransferTo = 'Transfer to $oldName';
      final newTransferTo = 'Transfer to $newName';
      final oldTransferFrom = 'Transfer from $oldName';
      final newTransferFrom = 'Transfer from $newName';
      String updated = decrypted;
      if (updated.contains(oldTransferTo)) {
        updated = updated.replaceAll(oldTransferTo, newTransferTo);
      }
      if (updated.contains(oldTransferFrom)) {
        updated = updated.replaceAll(oldTransferFrom, newTransferFrom);
      }
      if (updated != decrypted) {
        final reEncrypted = await _encrypt(updated);
        await db.execute(
          'UPDATE transactions SET notes = ? WHERE id = ? AND user_id = ?',
          [reEncrypted, row['id'], _userId],
        );
      }
    }

    final descRows = await db.query(
      'SELECT id, name FROM descriptions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in descRows) {
      final name = row['name'] as String?;
      if (name == null || name.isEmpty) continue;
      final decrypted = await _decrypt(name);
      if (decrypted == null) continue;
      final oldTransferTo = 'Transfer to $oldName';
      final newTransferTo = 'Transfer to $newName';
      final oldTransferFrom = 'Transfer from $oldName';
      final newTransferFrom = 'Transfer from $newName';
      String updated = decrypted;
      if (updated.contains(oldTransferTo)) {
        updated = updated.replaceAll(oldTransferTo, newTransferTo);
      }
      if (updated.contains(oldTransferFrom)) {
        updated = updated.replaceAll(oldTransferFrom, newTransferFrom);
      }
      if (updated != decrypted) {
        final reEncrypted = await _encrypt(updated);
        await db.execute(
          'UPDATE descriptions SET name = ? WHERE id = ? AND user_id = ?',
          [reEncrypted, row['id'], _userId],
        );
      }
    }
  }

  Future<bool> deleteAccount(
    String accountId, {
    bool deleteTransactions = false,
    bool deleteStartingAmount = false,
  }) async {
    final db = await database;
    final existing = await db.query(
      'SELECT * FROM accounts WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [accountId, _userId],
    );
    if (existing.isEmpty) return false;

    if ((existing.first['type'] as String?) == 'stock') {
      // Sold-line realized gain/loss rows belong to the account; leaving them
      // orphaned would make them count in the checking totals.
      await db.execute(
        'DELETE FROM stock_sales WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      await db.execute(
        'DELETE FROM stock_lines WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      await db.execute(
        'DELETE FROM stock_cash_flows WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      await db.execute(
        'DELETE FROM transactions WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
    }

    if (deleteTransactions) {
      final recIds = await db.query(
        'SELECT id FROM recurring_transactions WHERE user_id = ? AND is_deleted = 0 '
        'AND (account_id = ? OR dest_account_id = ?)',
        [_userId, accountId, accountId],
      );
      await db.execute(
        'DELETE FROM transactions WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      for (final rec in recIds) {
        await _deleteRecurringWithChildren(db, rec['id'] as String);
      }
    } else {
      await db.execute(
        'UPDATE transactions SET account_id = NULL WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      await db.execute(
        'UPDATE recurring_transactions SET account_id = NULL WHERE account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
      await db.execute(
        'UPDATE recurring_transactions SET dest_account_id = NULL WHERE dest_account_id = ? AND user_id = ?',
        [accountId, _userId],
      );
    }

    final deletedAt = DateTime.now().toIso8601String().substring(0, 10);
    if (deleteStartingAmount) {
      // sql_crdt rewrites DELETE to a soft-delete, so removing the starting
      // amount means zeroing it; totals then no longer include it.
      await db.execute(
        'UPDATE accounts SET is_deleted = 1, starting_amount = 0, deleted_at = ? WHERE id = ? AND user_id = ?',
        [deletedAt, accountId, _userId],
      );
    } else {
      await db.execute(
        'UPDATE accounts SET is_deleted = 1, deleted_at = ? WHERE id = ? AND user_id = ?',
        [deletedAt, accountId, _userId],
      );
    }
    await db.execute(
      'DELETE FROM goals WHERE account_id = ? AND user_id = ?',
      [accountId, _userId],
    );
    _accountCurrencyCache.remove('${_userId}_$accountId');
    return true;
  }

  // ==================== STOCK MARKET ====================

  Future<List<StockLine>> getStockLines(
    String accountId, {
    bool includeSold = false,
  }) async {
    final db = await database;
    final rows = await db.query(
      'SELECT * FROM stock_lines WHERE account_id = ? AND user_id = ? '
      'AND is_deleted = 0 ORDER BY bought_at ASC, created_at ASC',
      [accountId, _userId],
    );
    final saleRows = await db.query(
      'SELECT line_id, quantity FROM stock_sales WHERE account_id = ? '
      'AND user_id = ? AND is_deleted = 0',
      [accountId, _userId],
    );
    final soldByLine = <String, int>{};
    for (final s in saleRows) {
      final lineId = s['line_id'] as String?;
      if (lineId == null) continue;
      soldByLine[lineId] =
          (soldByLine[lineId] ?? 0) + (s['quantity'] as int? ?? 0);
    }

    final lines = <StockLine>[];
    for (final r in rows) {
      final sold = soldByLine[r['id']] ?? 0;
      if (!includeSold && sold >= (r['quantity'] as int? ?? 0)) continue;
      lines.add(StockLine(
        id: r['id'] as String?,
        userId: r['user_id'] as String,
        accountId: r['account_id'] as String,
        ticker: r['ticker'] as String,
        name: await _decryptValue(r['name']) ?? (r['ticker'] as String),
        quantity: r['quantity'] as int? ?? 0,
        buyPrice: await _decryptAmount(r['buy_price']),
        currency: r['currency'] as String? ?? 'USD',
        boughtAt: r['bought_at'] as String,
        buyCost: await _decryptAmount(r['buy_cost']),
        soldQuantity: sold,
        createdAt: r['created_at'] as String?,
      ));
    }
    return lines;
  }

  Future<String?> addStockLine({
    required String accountId,
    required String ticker,
    required String name,
    required int quantity,
    required Decimal buyPrice,
    required String currency,
    required String boughtAt,
    required Decimal buyCost,
  }) async {
    if (_userId == null || quantity <= 0) return null;
    final db = await database;
    final id = _newId();
    await db.execute(
      'INSERT INTO stock_lines (id, user_id, account_id, ticker, name, quantity, '
      'buy_price, currency, bought_at, buy_cost) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)',
      [
        id,
        _userId,
        accountId,
        ticker.trim().toUpperCase(),
        await _encrypt(name.trim()),
        quantity,
        await _encrypt(buyPrice.toString()),
        currency,
        boughtAt,
        await _encrypt(buyCost.toString()),
      ],
    );
    return id;
  }

  Future<bool> deleteStockLine(String lineId) async {
    final db = await database;
    final rows = await db.query(
      'SELECT id FROM stock_lines WHERE id = ? AND user_id = ? '
      'AND is_deleted = 0',
      [lineId, _userId],
    );
    if (rows.isEmpty) return false;
    final sold = await db.query(
      'SELECT id FROM stock_sales WHERE line_id = ? AND user_id = ? '
      'AND is_deleted = 0 LIMIT 1',
      [lineId, _userId],
    );
    // A partially/fully sold line is history: deleting it would erase the
    // realized gain and cash movements.
    if (sold.isNotEmpty) return false;
    await db.execute(
      'DELETE FROM stock_lines WHERE id = ? AND user_id = ?',
      [lineId, _userId],
    );
    return true;
  }

  Future<List<StockSale>> getStockSales(String accountId) async {
    final db = await database;
    final rows = await db.query(
      'SELECT * FROM stock_sales WHERE account_id = ? AND user_id = ? '
      'AND is_deleted = 0 ORDER BY date ASC, created_at ASC',
      [accountId, _userId],
    );
    final sales = <StockSale>[];
    for (final r in rows) {
      sales.add(StockSale(
        id: r['id'] as String?,
        userId: r['user_id'] as String,
        accountId: r['account_id'] as String,
        lineId: r['line_id'] as String,
        date: r['date'] as String,
        quantity: r['quantity'] as int? ?? 0,
        sellPrice: await _decryptAmount(r['sell_price']),
        proceeds: await _decryptAmount(r['proceeds']),
        realizedGain: await _decryptAmount(r['realized_gain']),
        createdAt: r['created_at'] as String?,
      ));
    }
    return sales;
  }

  /// Sells [quantity] shares of [lineId]. Proceeds are credited to the
  /// account cash ledger via the sale row; the realized gain/loss is booked as
  /// an income/expense transaction on the stock account, which the standard
  /// transaction list and patrimony queries exclude.
  Future<StockSale?> sellStockLine({
    required String lineId,
    required int quantity,
    required Decimal sellPrice,
    required String date,
    required String accountCurrency,
  }) async {
    if (_userId == null || quantity <= 0) return null;
    final db = await database;
    final rows = await db.query(
      'SELECT * FROM stock_lines WHERE id = ? AND user_id = ? '
      'AND is_deleted = 0',
      [lineId, _userId],
    );
    if (rows.isEmpty) return null;
    final line = rows.first;
    final totalQuantity = line['quantity'] as int? ?? 0;
    final soldRows = await db.query(
      'SELECT COALESCE(SUM(quantity), 0) AS sold FROM stock_sales '
      'WHERE line_id = ? AND user_id = ? AND is_deleted = 0',
      [lineId, _userId],
    );
    final sold = (soldRows.first['sold'] as num?)?.toInt() ?? 0;
    if (quantity > totalQuantity - sold) return null;

    final buyPrice = await _decryptAmount(line['buy_price']);
    final lineCurrency = line['currency'] as String? ?? 'USD';
    final rate = lineCurrency == accountCurrency
        ? 1.0
        : (await getExchangeRate(lineCurrency, accountCurrency)) ?? 1.0;
    final rateDecimal = Decimal.parse(rate.toString());

    final proceeds = Decimal.fromInt(quantity) * sellPrice * rateDecimal;
    final realized =
        (Decimal.fromInt(quantity) * (sellPrice - buyPrice)) * rateDecimal;

    final id = _newId();
    await db.execute(
      'INSERT INTO stock_sales (id, user_id, account_id, line_id, date, '
      'quantity, sell_price, proceeds, realized_gain) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)',
      [
        id,
        _userId,
        line['account_id'] as String,
        lineId,
        date,
        quantity,
        await _encrypt(sellPrice.toString()),
        await _encrypt(proceeds.toString()),
        await _encrypt(realized.toString()),
      ],
    );

    if (realized != Decimal.zero) {
      final ticker = line['ticker'] as String? ?? '';
      await addTransaction(
        date: date,
        description: 'Stock sale: $ticker',
        amount: realized.abs(),
        transactionType: realized > Decimal.zero ? 'income' : 'expense',
        accountId: line['account_id'] as String,
        tagId: await _stockSaleTagId(),
        currency: accountCurrency,
        isHidden: true,
      );
    }

    return StockSale(
      id: id,
      userId: _userId!,
      accountId: line['account_id'] as String,
      lineId: lineId,
      date: date,
      quantity: quantity,
      sellPrice: sellPrice,
      proceeds: proceeds,
      realizedGain: realized,
    );
  }

  Future<List<StockCashFlow>> getStockCashFlows(String accountId) async {
    final db = await database;
    final rows = await db.query(
      'SELECT * FROM stock_cash_flows WHERE account_id = ? AND user_id = ? '
      'AND is_deleted = 0 ORDER BY date ASC, created_at ASC',
      [accountId, _userId],
    );
    final flows = <StockCashFlow>[];
    for (final r in rows) {
      flows.add(StockCashFlow(
        id: r['id'] as String?,
        userId: r['user_id'] as String,
        accountId: r['account_id'] as String,
        date: r['date'] as String,
        amount: await _decryptAmount(r['amount']),
        note: await _decryptValue(r['note']),
        createdAt: r['created_at'] as String?,
      ));
    }
    return flows;
  }

  /// Signed standard-transfer amounts on [accountId] (in the account's
  /// currency): money in minus money out. Stock cash uses these so deposits
  /// and withdrawals always exist as normal transfer transactions.
  Future<List<(String, Decimal)>> getStockTransfers(String accountId) async {
    final db = await database;
    final rows = await db.query(
      'SELECT t.amount, t.transaction_type, t.date, d.name as description_name '
      'FROM transactions t '
      'LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0 '
      'WHERE t.account_id = ? AND t.user_id = ? AND t.is_deleted = 0 '
      'AND t.is_hidden = 0 ORDER BY t.date ASC',
      [accountId, _userId],
    );
    final transfers = <(String, Decimal)>[];
    for (final r in rows) {
      final description = await _decryptValue(r['description_name']);
      if (!_isTransferDescription(description)) continue;
      final amount = await _decryptAmount(r['amount']);
      final signed = r['transaction_type'] == 'income' ? amount : -amount;
      transfers.add((r['date'] as String, signed));
    }
    return transfers;
  }

  Future<void> addStockCashFlow({
    required String accountId,
    required String date,
    required Decimal amount,
    String? note,
  }) async {
    if (_userId == null) return;
    final db = await database;
    await db.execute(
      'INSERT INTO stock_cash_flows (id, user_id, account_id, date, amount, note) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6)',
      [
        _newId(),
        _userId,
        accountId,
        date,
        await _encrypt(amount.toString()),
        await _encrypt(note),
      ],
    );
  }

  Future<Map<String, StockQuote>> getStockQuotes() async {
    final db = await database;
    final rows = await db.query('SELECT * FROM stock_quotes');
    final quotes = <String, StockQuote>{};
    for (final r in rows) {
      final ticker = r['ticker'] as String;
      List<StockPricePoint> history = const [];
      final rawHistory = r['history'] as String?;
      if (rawHistory != null && rawHistory.isNotEmpty) {
        try {
          final decoded = jsonDecode(rawHistory) as List<dynamic>;
          history = decoded
              .whereType<List<dynamic>>()
              .map((e) => StockPricePoint(
                    e[0] as String,
                    (e[1] as num).toDouble(),
                  ))
              .toList();
        } catch (_) {
          history = const [];
        }
      }
      quotes[ticker] = StockQuote(
        ticker: ticker,
        name: r['name'] as String? ?? ticker,
        currency: r['currency'] as String? ?? 'USD',
        price: Decimal.parse(((r['price'] as num?) ?? 0).toString()),
        history: history,
        updatedAt: r['updated_at'] as String?,
      );
    }
    return quotes;
  }

  Future<void> upsertStockQuote(StockQuote quote) async {
    final db = await database;
    final history = jsonEncode([
      for (final point in quote.history) [point.date, point.close],
    ]);
    await db.execute(
      'INSERT OR REPLACE INTO stock_quotes '
      '(ticker, name, currency, price, history, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [
        quote.ticker,
        quote.name,
        quote.currency,
        quote.price.toDouble(),
        history,
        quote.updatedAt ?? DateTime.now().toIso8601String(),
      ],
    );
  }

  // ==================== DESCRIPTIONS ====================

  Future<List<Description>> getAllDescriptions() async {
    final db = await database;
    final rows = await db.query(
      'SELECT * FROM descriptions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    final descriptions = <Description>[];
    for (final r in rows) {
      descriptions.add(Description(
        id: r['id'] as String?,
        userId: r['user_id'] as String,
        name: await _decryptValue(r['name']) ?? '',
        createdAt: r['created_at'] as String?,
      ));
    }
    descriptions.sort((a, b) => a.name.compareTo(b.name));
    return descriptions;
  }

  /// Searches all of the user's descriptions by name (descriptions table
  /// only — tags are never involved). Matches [query] case-insensitively,
  /// excludes transfer descriptions, and ranks prefix matches first, then by
  /// most-recent use, then alphabetically.
  Future<List<String>> searchDescriptions(String query,
      {int limit = 20}) async {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return [];
    final db = await database;

    final lastUsedRows = await db.query(
      'SELECT description_id, MAX(date) as last_used FROM transactions '
      'WHERE user_id = ? AND is_deleted = 0 AND description_id IS NOT NULL '
      'GROUP BY description_id',
      [_userId],
    );
    final lastUsed = <String, String>{
      for (final r in lastUsedRows)
        (r['description_id'] as String): (r['last_used'] as String? ?? ''),
    };

    final rows = await db.query(
      'SELECT id, name FROM descriptions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    // Deduplicate case-insensitively: several rows can decrypt to the same
    // name (e.g. "Coffee" vs "coffee"). Keep one entry per description, with
    // the most-recent use across its duplicate rows.
    final byName = <String, ({String name, String lastUsed})>{};
    for (final row in rows) {
      final name = await _decryptValue(row['name']);
      if (name == null || name.trim().isEmpty) continue;
      if (_isTransferDescription(name)) continue;
      if (!name.toLowerCase().contains(q)) continue;
      final key = name.trim().toLowerCase();
      final rowLastUsed = lastUsed[row['id'] as String] ?? '';
      final existing = byName[key];
      if (existing == null || rowLastUsed.compareTo(existing.lastUsed) > 0) {
        byName[key] = (name: name.trim(), lastUsed: rowLastUsed);
      }
    }
    final matches = byName.values.toList();

    matches.sort((a, b) {
      final aPrefix = a.name.toLowerCase().startsWith(q) ? 0 : 1;
      final bPrefix = b.name.toLowerCase().startsWith(q) ? 0 : 1;
      if (aPrefix != bPrefix) return aPrefix - bPrefix;
      final recency = b.lastUsed.compareTo(a.lastUsed);
      if (recency != 0) return recency;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

    return matches.take(limit).map((m) => m.name).toList();
  }

  Future<String> getOrCreateDescription(String name) async {
    final normalized = name.trim();
    final cacheKey = normalized.toLowerCase();
    final cached = _descriptionCache[cacheKey];
    if (cached != null) {
      // The cached row may have been deleted or merged away since (possibly
      // via a synced tombstone, or by a test swapping the database). Never
      // hand out a dead id — the new transaction would reference a row that
      // no longer exists.
      final db = await database;
      final live = await db.query(
        'SELECT id FROM descriptions WHERE id = ? AND user_id = ? AND is_deleted = 0',
        [cached, _userId],
      );
      if (live.isNotEmpty) return cached;
      _descriptionCache.remove(cacheKey);
    }

    final db = await database;
    final allDescs = await db.query(
      'SELECT id, name FROM descriptions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in allDescs) {
      final decrypted = await _decryptValue(row['name']);
      if (decrypted != null && decrypted.toLowerCase() == cacheKey) {
        final id = row['id'] as String;
        _descriptionCache[cacheKey] = id;
        return id;
      }
    }

    final id = _newId();
    final encryptedName = await _encrypt(normalized);
    await db.execute(
      'INSERT INTO descriptions (id, user_id, name) VALUES (?1, ?2, ?3)',
      [id, _userId, encryptedName],
    );
    _descriptionCache[cacheKey] = id;
    return id;
  }

  /// Repairs description references that can no longer be resolved.
  ///
  /// - Transactions (and recurring templates) whose `description_id` points
  ///   at a missing or soft-deleted row are repointed to a live row with the
  ///   same name (case-insensitive) when the dead row's name is still
  ///   readable and such a live row exists.
  /// - Otherwise the dead row is resurrected (`is_deleted = 0`). A dead row
  ///   that still has live references was deleted erroneously: cleanup only
  ///   deletes unreferenced rows and merge repoints first — so restoring it
  ///   recovers the description with zero data loss.
  /// - Live rows whose name fails to decrypt with the current key cannot be
  ///   recovered automatically (the plaintext is unknowable); they are only
  ///   counted so the caller can surface them for manual fixing.
  /// Returns (repaired transaction/template count, undecryptable live rows).
  Future<({int repointed, int undecryptable})>
      repairDanglingDescriptionRefs() async {
    if (_userId == null || _encryptionKey == null) {
      return (repointed: 0, undecryptable: 0);
    }
    final db = await database;

    final liveRows = await db.query(
      'SELECT id, name FROM descriptions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    final liveByName = <String, String>{};
    var undecryptable = 0;
    for (final r in liveRows) {
      final name = await _decryptValue(r['name']);
      if (name == null || name.trim().isEmpty) {
        continue;
      }
      if (await _isUndecryptableCiphertext(r['name'])) {
        // Looks like ciphertext but does not decrypt with the current key
        // (stale key / foreign row): the UI can only show gibberish for it.
        undecryptable++;
        continue;
      }
      liveByName.putIfAbsent(
          name.trim().toLowerCase(), () => r['id'] as String);
    }

    var repointed = 0;
    Future<void> repoint(String table) async {
      final dangling = await db.query(
        'SELECT t.id, t.description_id FROM $table t '
        'LEFT JOIN descriptions d ON d.id = t.description_id AND d.is_deleted = 0 '
        'WHERE t.user_id = ? AND t.is_deleted = 0 '
        'AND t.description_id IS NOT NULL AND d.id IS NULL',
        [_userId],
      );
      for (final row in dangling) {
        final deadRows = await db.query(
          'SELECT name FROM descriptions WHERE id = ? AND user_id = ?',
          [row['description_id'], _userId],
        );
        if (deadRows.isEmpty) continue;
        final deadName = await _decryptValue(deadRows.first['name']);
        if (deadName == null || deadName.trim().isEmpty) continue;
        final targetId = liveByName[deadName.trim().toLowerCase()];
        if (targetId != null &&
            targetId != (row['description_id'] as String)) {
          await db.execute(
            'UPDATE $table SET description_id = ? WHERE id = ? AND user_id = ?',
            [targetId, row['id'], _userId],
          );
          repointed++;
        } else if (targetId == null) {
          // No live row carries this name: resurrect the dead row so the
          // reference resolves again instead of rendering '-' / gibberish.
          await db.execute(
            'UPDATE descriptions SET is_deleted = 0 WHERE id = ? AND user_id = ?',
            [row['description_id'], _userId],
          );
          liveByName[deadName.trim().toLowerCase()] =
              row['description_id'] as String;
          repointed++;
        }
      }
    }

    await repoint('transactions');
    await repoint('recurring_transactions');
    if (repointed > 0) _descriptionCache.clear();
    return (repointed: repointed, undecryptable: undecryptable);
  }

  /// True when [raw] looks like an encrypted payload (base64 with room for
  /// a 12-byte nonce and 16-byte MAC) but fails to decrypt with the current
  /// key. Plaintext (legacy unencrypted) values return false — they still
  /// display correctly via the decrypt fallback.
  Future<bool> _isUndecryptableCiphertext(dynamic raw) async {
    if (_encryptionKey == null || raw == null) return false;
    final s = raw.toString();
    if (s.isEmpty) return false;
    try {
      await EncryptionService.decrypt(s, _encryptionKey!);
      return false;
    } catch (_) {
      // Not decryptable: only counts when it plausibly IS ciphertext.
      try {
        return base64Decode(s).length >= 28;
      } catch (_) {
        return false;
      }
    }
  }

  Future<bool> mergeDescriptions(String sourceName, String targetName) async {
    if (sourceName == targetName) return false;
    final db = await database;
    final sourceId = await getOrCreateDescription(sourceName);
    final targetId = await getOrCreateDescription(targetName);
    // Same row (e.g. case-only difference like "Coffee" vs "coffee"):
    // there is nothing to merge, and deleting would orphan every
    // transaction pointing at it.
    if (sourceId == targetId) return false;
    await db.execute(
      'UPDATE transactions SET description_id = ? WHERE description_id = ? AND user_id = ?',
      [targetId, sourceId, _userId],
    );
    await db.execute(
      'UPDATE recurring_transactions SET description_id = ? WHERE description_id = ? AND user_id = ?',
      [targetId, sourceId, _userId],
    );
    await db.execute(
      'DELETE FROM descriptions WHERE id = ? AND user_id = ?',
      [sourceId, _userId],
    );
    _descriptionCache.clear();
    return true;
  }

  Future<bool> renameDescription(String descriptionId, String newName) async {
    if (newName.trim().isEmpty) return false;
    final db = await database;
    final encryptedName = await _encrypt(newName.trim());
    final existing = await db.query(
      'SELECT id FROM descriptions WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [descriptionId, _userId],
    );
    if (existing.isEmpty) return false;
    await db.execute(
      'UPDATE descriptions SET name = ? WHERE id = ? AND user_id = ?',
      [encryptedName, descriptionId, _userId],
    );
    _descriptionCache.clear();
    return true;
  }

  Future<void> cleanupUnusedDescriptions() async {
    if (_userId == null) return;
    final db = await database;
    await db.execute('''
      DELETE FROM descriptions
      WHERE user_id = ?
        AND is_deleted = 0
        AND id NOT IN (SELECT DISTINCT description_id FROM transactions WHERE user_id = ? AND is_deleted = 0)
        AND id NOT IN (SELECT DISTINCT description_id FROM recurring_transactions WHERE user_id = ? AND is_deleted = 0)
    ''', [_userId, _userId, _userId]);
    _descriptionCache.clear();
  }

  // ==================== TAGS ====================

  Future<String?> createTag({required String name, String color = '#1976D2'}) async {
    if (_userId == null) return null;
    final db = await database;
    final id = _newId();
    await db.execute(
      'INSERT INTO tags (id, user_id, name, color) VALUES (?1, ?2, ?3, ?4)',
      [id, _userId, name, color],
    );
    _invalidateTagColorsCache();
    return id;
  }

  Future<List<Tag>> getAllTags() async {
    if (_userId == null) return [];
    final db = await database;
    final rows = await db.query(
      'SELECT * FROM tags WHERE user_id = ? AND is_deleted = 0 ORDER BY name ASC',
      [_userId],
    );
    return rows.map((r) => Tag.fromMap(r)).toList();
  }

  /// Returns the id of the tag with [name] (case-insensitive), creating it
  /// with the default color when it does not exist yet. Returns null when
  /// there is no active user or the name is blank.
  Future<String?> getOrCreateTag(String name) async {
    if (_userId == null) return null;
    final normalized = name.trim();
    if (normalized.isEmpty) return null;
    final db = await database;
    final rows = await db.query(
      'SELECT id, name FROM tags WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    for (final row in rows) {
      final existing = row['name'] as String?;
      if (existing != null &&
          existing.toLowerCase() == normalized.toLowerCase()) {
        return row['id'] as String;
      }
    }
    return createTag(name: normalized);
  }

  /// The `Stock sale` tag carried by realized gain/loss rows. Reuses a tag
  /// with that name (reviving a deleted one) and falls back to a stable id so
  /// two devices upgrading cannot create duplicate tags.
  Future<String?> _stockSaleTagId() async {
    if (_userId == null) return null;
    final db = await database;
    final existing = await db.query(
      'SELECT id FROM tags WHERE user_id = ? AND lower(name) = ? LIMIT 1',
      [_userId, 'stock sale'],
    );
    if (existing.isNotEmpty) {
      final id = existing.first['id'] as String;
      await db.execute(
        'UPDATE tags SET is_deleted = 0 WHERE id = ? AND user_id = ?',
        [id, _userId],
      );
      _invalidateTagColorsCache();
      return id;
    }
    var id = 'stock_sale_tag_$_userId';
    final occupied = await db.query(
      'SELECT id FROM tags WHERE id = ? LIMIT 1',
      [id],
    );
    if (occupied.isNotEmpty) id = _newId();
    await db.execute(
      'INSERT INTO tags (id, user_id, name, color) VALUES (?1, ?2, ?3, ?4)',
      [id, _userId, 'Stock sale', '#1976D2'],
    );
    _invalidateTagColorsCache();
    return id;
  }

  /// Returns the tag most frequently attached to past transactions whose
  /// description matches [name] (case-insensitive), or null when there is no
  /// such history.
  ///
  /// Ties are broken by the longest-used tag (earliest transaction date),
  /// then by tag id, so a given description always resolves to the same tag.
  /// Tombstoned tags are ignored.
  Future<Tag?> getTagForDescription(String name) async {
    if (_userId == null) return null;
    final normalized = name.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    final db = await database;

    // Several description rows can decrypt to the same name, so collect them
    // all and group the tag usage across every one of them.
    final descRows = await db.query(
      'SELECT id, name FROM descriptions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    final descIds = <String>[];
    for (final row in descRows) {
      final decrypted = await _decryptValue(row['name']);
      if (decrypted != null && decrypted.trim().toLowerCase() == normalized) {
        descIds.add(row['id'] as String);
      }
    }
    if (descIds.isEmpty) return null;

    final placeholders = List.filled(descIds.length, '?').join(', ');
    final rows = await db.query(
      'SELECT t.tag_id, COUNT(*) AS uses, MIN(t.date) AS first_used '
      'FROM transactions t '
      'JOIN tags tg ON tg.id = t.tag_id AND tg.is_deleted = 0 '
      'WHERE t.user_id = ? AND t.is_deleted = 0 '
      'AND t.description_id IN ($placeholders) '
      'GROUP BY t.tag_id '
      'ORDER BY uses DESC, first_used ASC, t.tag_id ASC '
      'LIMIT 1',
      [_userId, ...descIds],
    );
    if (rows.isEmpty) return null;

    final tagRows = await db.query(
      'SELECT * FROM tags WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [rows.first['tag_id'] as String, _userId],
    );
    if (tagRows.isEmpty) return null;
    return Tag.fromMap(tagRows.first);
  }

  /// Deletes the tag when no (non-deleted) transaction or recurring
  /// transaction references it anymore. Used to roll back tags created by
  /// an import that was aborted part-way. Returns true when deleted.
  Future<bool> deleteTagIfUnused(String tagId) async {
    if (_userId == null) return false;
    final db = await database;
    final usedInTxns = await db.query(
      'SELECT id FROM transactions WHERE tag_id = ? AND user_id = ? AND is_deleted = 0 LIMIT 1',
      [tagId, _userId],
    );
    if (usedInTxns.isNotEmpty) return false;
    final usedInRecurring = await db.query(
      'SELECT id FROM recurring_transactions WHERE tag_id = ? AND user_id = ? AND is_deleted = 0 LIMIT 1',
      [tagId, _userId],
    );
    if (usedInRecurring.isNotEmpty) return false;
    await db.execute(
      'DELETE FROM tags WHERE id = ? AND user_id = ?',
      [tagId, _userId],
    );
    _invalidateTagColorsCache();
    return true;
  }

  Future<bool> updateTag(String tagId, {String? name, String? color}) async {
    if (_userId == null) return false;
    final db = await database;
    final existing = await db.query(
      'SELECT id FROM tags WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [tagId, _userId],
    );
    if (existing.isEmpty) return false;
    var sql = 'UPDATE tags SET';
    final args = <Object?>[];
    if (name != null) {
      sql += ' name = ?';
      args.add(name);
    }
    if (color != null) {
      if (args.isNotEmpty) sql += ',';
      sql += ' color = ?';
      args.add(color);
    }
    if (args.isEmpty) return false;
    sql += ' WHERE id = ? AND user_id = ?';
    args.add(tagId);
    args.add(_userId);
    await db.execute(sql, args);
    _invalidateTagColorsCache();
    return true;
  }

  Future<bool> deleteTag(String tagId) async {
    if (_userId == null) return false;
    final db = await database;
    final existing = await db.query(
      'SELECT id FROM tags WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [tagId, _userId],
    );
    if (existing.isEmpty) return false;
    await db.execute(
      'UPDATE transactions SET tag_id = NULL WHERE tag_id = ? AND user_id = ?',
      [tagId, _userId],
    );
    await db.execute(
      'UPDATE recurring_transactions SET tag_id = NULL WHERE tag_id = ? AND user_id = ?',
      [tagId, _userId],
    );
    await db.execute('DELETE FROM tags WHERE id = ? AND user_id = ?', [tagId, _userId]);
    await db.execute('DELETE FROM goals WHERE tag_id = ? AND user_id = ?', [tagId, _userId]);
    _invalidateTagColorsCache();
    return true;
  }

  // ==================== TRANSACTIONS ====================

  /// Pins (or unpins) a transaction so its row stands out in the list.
  ///
  /// updated_at is deliberately NOT bumped: the day-grouped, last-edited
  /// sort would otherwise pull the transaction to the top of its day, and
  /// pinning must not change a row's position.
  Future<void> setTransactionPinned(String id, bool pinned) async {
    if (_userId == null) return;
    final db = await database;
    await db.execute(
      'UPDATE transactions SET pinned = ? WHERE id = ? AND user_id = ?',
      [pinned ? 1 : 0, id, _userId],
    );
  }

  Future<String?> getAccountCurrency(String accountId) async {
    final cacheKey = '${_userId}_$accountId';
    if (_accountCurrencyCache.containsKey(cacheKey)) {
      return _accountCurrencyCache[cacheKey];
    }
    final db = await database;
    final result = await db.query(
      'SELECT currency FROM accounts WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [accountId, _userId],
    );
    if (result.isEmpty) return null;
    final curr = result.first['currency'] as String?;
    final valid =
        curr != null && CurrencyService.isValid(curr) ? curr : null;
    _accountCurrencyCache[cacheKey] = valid;
    return valid;
  }

  Future<String?> addTransaction({
    required String date,
    required String description,
    required Decimal amount,
    required String transactionType,
    String? accountId,
    String? tagId,
    String? notes,
    String? currency,
    bool isHidden = false,
  }) async {
    final db = await database;
    // Never create a junk empty-string description row (e.g. from imports
    // with no description column); description_id is nullable.
    final descId = description.trim().isEmpty
        ? null
        : await getOrCreateDescription(description);

    String effectiveCurrency = currency ?? defaultCurrency;
    if (accountId != null) {
      final acctCurrency = await getAccountCurrency(accountId);
      if (acctCurrency != null) effectiveCurrency = acctCurrency;
    }

    final id = _newId();
    final encryptedAmount = await _encrypt(amount.toString());
    final encryptedNotes = await _encrypt(notes);
    // Explicit ISO timestamps so lexical SQL ordering matches chronological
    // order (SQLite CURRENT_TIMESTAMP uses a space separator, while updates
    // use ISO with 'T' — mixing both breaks string comparison).
    final nowIso = DateTime.now().toIso8601String();

    await db.execute(
      'INSERT INTO transactions (id, user_id, account_id, description_id, tag_id, date, amount, transaction_type, currency, notes, is_hidden, created_at, updated_at) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)',
      [id, _userId, accountId, descId, tagId, date, encryptedAmount, transactionType, effectiveCurrency, encryptedNotes, isHidden ? 1 : 0, nowIso, nowIso],
    );
    return id;
  }

  /// Creates the standard two-leg transfer used by the Transactions view.
  /// The stock cash line uses this so money never appears from nowhere.
  Future<bool> addTransfer({
    required String sourceId,
    required String destId,
    required Decimal amount,
    required String date,
  }) async {
    if (_userId == null || amount <= Decimal.zero) return false;
    final srcCurrency = await getAccountCurrency(sourceId) ?? defaultCurrency;
    final destCurrency = await getAccountCurrency(destId) ?? defaultCurrency;
    final srcName = await _getAccountName(sourceId) ?? '';
    final destName = await _getAccountName(destId) ?? '';

    Decimal destAmount = amount;
    if (srcCurrency != destCurrency) {
      final rate = await getExchangeRate(srcCurrency, destCurrency);
      if (rate != null) {
        destAmount = amount * Decimal.parse(rate.toString());
      }
    }

    final srcId = await addTransaction(
      accountId: sourceId,
      date: date,
      amount: amount,
      description: 'Transfer to $destName',
      transactionType: 'expense',
      currency: srcCurrency,
      notes: 'Transfer to $destName',
    );
    final destResult = await addTransaction(
      accountId: destId,
      date: date,
      amount: destAmount,
      description: 'Transfer from $srcName',
      transactionType: 'income',
      currency: destCurrency,
      notes: 'Transfer from $srcName',
    );
    return srcId != null && destResult != null;
  }

  Future<String?> _getAccountName(String accountId) async {
    final db = await database;
    final rows = await db.query(
      'SELECT name FROM accounts WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [accountId, _userId],
    );
    if (rows.isEmpty) return null;
    return _decryptValue(rows.first['name']);
  }

  Future<bool> updateTransaction(String transactionId, {
    String? date,
    String? description,
    Decimal? amount,
    String? transactionType,
    String? accountId,
    String? tagId,
    bool clearTag = false,
    String? notes,
    String? currency,
  }) async {
    final db = await database;
    final existing = await db.query(
      'SELECT id FROM transactions WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [transactionId, _userId],
    );
    if (existing.isEmpty) return false;

    final updates = <String, dynamic>{};
    if (date != null) updates['date'] = date;
    if (amount != null) updates['amount'] = await _encrypt(amount.toString());
    if (transactionType != null) updates['transaction_type'] = transactionType;
    if (accountId != null) updates['account_id'] = accountId;
    if (tagId != null) updates['tag_id'] = tagId;
    if (clearTag) updates['tag_id'] = null;
    if (notes != null) updates['notes'] = await _encrypt(notes);
    if (currency != null) updates['currency'] = currency;
    if (description != null) {
      updates['description_id'] = await getOrCreateDescription(description);
    }
    if (updates.isEmpty) return false;

    updates['updated_at'] = DateTime.now().toIso8601String();

    var sql = 'UPDATE transactions SET';
    final args = <Object?>[];
    var first = true;
    for (final entry in updates.entries) {
      if (!first) sql += ',';
      sql += ' ${entry.key} = ?';
      args.add(entry.value);
      first = false;
    }
    sql += ' WHERE id = ? AND user_id = ?';
    args.add(transactionId);
    args.add(_userId);
    await db.execute(sql, args);
    return true;
  }

  Future<bool> deleteTransaction(String transactionId) async {
    final db = await database;
    final existing = await db.query(
      'SELECT id FROM transactions WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [transactionId, _userId],
    );
    if (existing.isEmpty) return false;
    await db.execute(
      'DELETE FROM transactions WHERE id = ? AND user_id = ?',
      [transactionId, _userId],
    );
    return true;
  }

  Future<TransactionWithDetails> _transactionFromRow(
      Map<String, Object?> r) async {
    final decrypted = await Future.wait([
      _decryptAmount(r['amount']),
      _decryptValue(r['notes']),
      _decryptValue(r['account_name']),
      _decryptValue(r['description_name']),
    ]);
    return TransactionWithDetails(
      id: r['id'] as String?,
      userId: r['user_id'] as String,
      accountId: r['account_id'] as String?,
      descriptionId: r['description_id'] as String?,
      tagId: r['tag_id'] as String?,
      date: r['date'] as String,
      amount: decrypted[0] as Decimal,
      transactionType: r['transaction_type'] as String,
      currency: r['currency'] as String? ?? 'EUR',
      notes: decrypted[1] as String?,
      recurringId: r['recurring_id'] as String?,
      createdAt: r['created_at'] as String?,
      updatedAt: r['updated_at'] as String?,
      pinned: (r['pinned'] as int? ?? 0) != 0,
      isHidden: (r['is_hidden'] as int? ?? 0) != 0,
      accountName: decrypted[2] as String?,
      accountColor: r['account_color'] as String?,
      accountCurrency: r['account_currency'] as String?,
      descriptionName: decrypted[3] as String?,
      tagName: r['tag_name'] as String?,
      tagColor: r['tag_color'] as String?,
      recurringFrequency: r['recurring_frequency'] as String?,
    );
  }

  static const _txnJoin = '''
      SELECT t.*, a.name as account_name, a.color as account_color,
             a.currency as account_currency, d.name as description_name,
             tg.name as tag_name, tg.color as tag_color,
             rt.frequency as recurring_frequency
      FROM transactions t
      LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0
      LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0
      LEFT JOIN tags tg ON t.tag_id = tg.id AND tg.is_deleted = 0
      LEFT JOIN recurring_transactions rt ON t.recurring_id = rt.id AND rt.is_deleted = 0
  ''';

  Future<List<TransactionWithDetails>> getTransactions({
    int? limit,
    int offset = 0,
    String searchQuery = '',
    Set<String>? accountIds,
    Set<String>? tagIds,
    bool? pinned,
  }) async {
    final db = await database;

    final where = <String>[
      't.user_id = ? AND t.is_deleted = 0',
      't.is_hidden = 0',
    ];
    final args = <Object?>[_userId];

    if (accountIds != null && accountIds.isNotEmpty) {
      final placeholders = accountIds.map((_) => '?').join(', ');
      where.add('t.account_id IN ($placeholders)');
      args.addAll(accountIds);
    }

    if (pinned != null) {
      where.add('t.pinned = ?');
      args.add(pinned ? 1 : 0);
    }

    if (tagIds != null && tagIds.isNotEmpty) {
      final placeholders = tagIds.map((_) => '?').join(', ');
      where.add('t.tag_id IN ($placeholders)');
      args.addAll(tagIds);
    }

    // Without a search filter the ordering is fully determined by SQL, so
    // paginate there instead of decrypting the whole history in Dart.
    // Encrypted fields can't be filtered in SQL, so the search path still
    // scans (with an early break once the page is filled).
    final paginated = searchQuery.isEmpty && limit != null;
    // When there is no search filter, let SQL skip the offset even without a
    // page limit, so "load more" never decrypts the rows before it.
    final applyOffsetInSql = offset > 0 && searchQuery.isEmpty;
    final query = '''
      $_txnJoin
      WHERE ${where.join(' AND ')}
      ORDER BY t.date DESC, COALESCE(t.updated_at, t.created_at) DESC, t.id DESC
      ${paginated ? 'LIMIT ? OFFSET ?' : (applyOffsetInSql ? 'LIMIT -1 OFFSET ?' : '')}
    ''';
    if (paginated) {
      args.addAll([limit, offset]);
    } else if (applyOffsetInSql) {
      args.add(offset);
    }

    final rows = await db.query(query, args);

    if (paginated) {
      return Future.wait(rows.map(_transactionFromRow));
    }

    final results = <TransactionWithDetails>[];
    final sq = searchQuery.toLowerCase();
    for (final r in rows) {
      final txn = await _transactionFromRow(r);

      if (searchQuery.isNotEmpty) {
        final descMatch = txn.descriptionName?.toLowerCase().contains(sq) ?? false;
        final acctMatch = txn.accountName?.toLowerCase().contains(sq) ?? false;
        final tagMatch = txn.tagName?.toLowerCase().contains(sq) ?? false;
        if (!descMatch && !acctMatch && !tagMatch) continue;
      }

      results.add(txn);

      if (limit != null && results.length >= limit + offset) break;
    }

    return (applyOffsetInSql ? results : results.skip(offset))
        .take(limit ?? results.length)
        .toList();
  }

  Future<List<TransactionWithDetails>> getTransactionsByKeys(
      Iterable<({String accountId, String date, String type})> keys) async {
    final keyList = keys.toList();
    if (keyList.isEmpty) return const [];
    final db = await database;

    final placeholders = keyList.map((_) => '(?, ?, ?)').join(', ');
    final args = <Object?>[_userId];
    for (final k in keyList) {
      args.addAll([k.accountId, k.date, k.type]);
    }

    final rows = await db.query(
      '''
      $_txnJoin
      WHERE t.user_id = ? AND t.is_deleted = 0 AND t.is_hidden = 0
        AND (t.account_id, t.date, t.transaction_type) IN ($placeholders)
      ''',
      args,
    );
    return Future.wait(rows.map(_transactionFromRow));
  }

  Future<List<TransactionWithDetails>> getTransactionsByPeriod(
    String startDate,
    String endDate, {
    Set<String>? accountIds,
  }) async {
    final db = await database;
    final where = <String>[
      't.date BETWEEN ? AND ?',
      't.user_id = ?',
      't.is_deleted = 0',
      't.is_hidden = 0',
    ];
    final args = <Object?>[startDate, endDate, _userId];
    if (accountIds != null && accountIds.isNotEmpty) {
      final placeholders = accountIds.map((_) => '?').join(', ');
      where.add('t.account_id IN ($placeholders)');
      args.addAll(accountIds);
    }
    final rows = await db.query('''
      $_txnJoin
      WHERE ${where.join(' AND ')}
      ORDER BY t.date DESC
    ''', args);

    final results = <TransactionWithDetails>[];
    for (final r in rows) {
      results.add(await _transactionFromRow(r));
    }
    return results;
  }

  // ==================== RECURRING TRANSACTIONS ====================

  Future<String?> addRecurringTransaction({
    required String description,
    required Decimal amount,
    required String transactionType,
    required String frequency,
    required String startDate,
    String? accountId,
    String? destAccountId,
    String? tagId,
    String? notes,
    String? currency,
    int interval = 1,
    int? dayOfWeek,
    int? dayOfMonth,
    String? endDate,
  }) async {
    final db = await database;
    final descId = await getOrCreateDescription(description);

    String effectiveCurrency = currency ?? defaultCurrency;
    if (accountId != null) {
      final acctCurrency = await getAccountCurrency(accountId);
      if (acctCurrency != null) effectiveCurrency = acctCurrency;
    }

    final start = DateTime.parse(startDate);
    final anchorDay = start.day;
    final computedDow = dayOfWeek ?? start.weekday;
    final computedDom = dayOfMonth ?? anchorDay;

    final id = _newId();
    await db.execute(
      'INSERT INTO recurring_transactions (id, user_id, account_id, dest_account_id, description_id, tag_id, amount, transaction_type, currency, notes, frequency, interval, day_of_week, day_of_month, start_date, end_date, next_due_date, active) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)',
      [
        id,
        _userId,
        accountId,
        destAccountId,
        descId,
        tagId,
        await _encrypt(amount.toString()),
        transactionType,
        effectiveCurrency,
        await _encrypt(notes),
        frequency,
        interval,
        frequency == 'weekly' ? computedDow : dayOfWeek,
        (frequency == 'monthly' || frequency == 'yearly') ? computedDom : dayOfMonth,
        startDate,
        endDate,
        startDate,
        1,
      ],
    );
    return id;
  }

  Future<bool> updateRecurringTransaction(String recurringId, {
    String? description,
    Decimal? amount,
    String? transactionType,
    String? frequency,
    String? startDate,
    String? endDate,
    bool clearEndDate = false,
    String? accountId,
    String? destAccountId,
    String? tagId,
    bool clearTag = false,
    String? notes,
    String? currency,
    int? interval,
    int? dayOfWeek,
    int? dayOfMonth,
    bool? active,
  }) async {
    final db = await database;
    final existing = await db.query(
      'SELECT * FROM recurring_transactions WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [recurringId, _userId],
    );
    if (existing.isEmpty) return false;
    final row = existing.first;

    final updates = <String, dynamic>{};
    if (amount != null) updates['amount'] = await _encrypt(amount.toString());
    if (transactionType != null) updates['transaction_type'] = transactionType;
    if (notes != null) updates['notes'] = await _encrypt(notes);
    if (currency != null) updates['currency'] = currency;
    if (accountId != null) updates['account_id'] = accountId;
    if (destAccountId != null) updates['dest_account_id'] = destAccountId;
    // Leaving transfer mode must not keep a stale destination account.
    if (transactionType != null && transactionType != 'transfer') {
      updates['dest_account_id'] = null;
    }
    if (tagId != null) updates['tag_id'] = tagId;
    if (clearTag) updates['tag_id'] = null;
    if (endDate != null) updates['end_date'] = endDate;
    if (clearEndDate) updates['end_date'] = null;
    if (active != null) updates['active'] = active ? 1 : 0;
    if (description != null) {
      updates['description_id'] = await getOrCreateDescription(description);
    }

    final scheduleChanged = frequency != null ||
        interval != null ||
        dayOfWeek != null ||
        dayOfMonth != null ||
        startDate != null;

    if (frequency != null) updates['frequency'] = frequency;
    if (interval != null) updates['interval'] = interval;
    if (dayOfWeek != null) updates['day_of_week'] = dayOfWeek;
    if (dayOfMonth != null) updates['day_of_month'] = dayOfMonth;
    if (startDate != null) updates['start_date'] = startDate;

    if (scheduleChanged) {
      final rec = _recurringFromRow(row);
      final effective = RecurringTransaction(
        userId: rec.userId,
        accountId: rec.accountId,
        destAccountId: rec.destAccountId,
        descriptionId: rec.descriptionId,
        tagId: rec.tagId,
        amount: rec.amount,
        transactionType: transactionType ?? rec.transactionType,
        currency: rec.currency,
        notes: rec.notes,
        frequency: frequency ?? rec.frequency,
        interval: interval ?? rec.interval,
        dayOfWeek: dayOfWeek ?? rec.dayOfWeek,
        dayOfMonth: dayOfMonth ?? rec.dayOfMonth,
        startDate: startDate ?? rec.startDate,
        endDate: clearEndDate ? null : (endDate ?? rec.endDate),
        nextDueDate: rec.nextDueDate,
        active: rec.active,
      );
      final nextDue = RecurringService.firstOccurrenceOnOrAfter(
          effective, DateTime.now());
      if (nextDue != null) {
        updates['next_due_date'] = RecurringService.dateOnly(nextDue);
        updates['active'] = 1;
      }
    }

    if (updates.isEmpty) return false;
    updates['updated_at'] = DateTime.now().toIso8601String();

    var sql = 'UPDATE recurring_transactions SET';
    final args = <Object?>[];
    var first = true;
    for (final entry in updates.entries) {
      if (!first) sql += ',';
      sql += ' ${entry.key} = ?';
      args.add(entry.value);
      first = false;
    }
    sql += ' WHERE id = ? AND user_id = ?';
    args.add(recurringId);
    args.add(_userId);
    await db.execute(sql, args);
    if (scheduleChanged) {
      // Stale pre-generated future occurrences; regenerate on next load.
      await _deletePreGeneratedFuture(db, recurringId, DateTime.now());
    }
    return true;
  }

  Future<bool> toggleRecurringActive(String recurringId, bool active) async {
    final db = await database;
    final existing = await db.query(
      'SELECT id FROM recurring_transactions WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [recurringId, _userId],
    );
    if (existing.isEmpty) return false;
    await db.execute(
      'UPDATE recurring_transactions SET active = ?, updated_at = ? WHERE id = ? AND user_id = ?',
      [active ? 1 : 0, DateTime.now().toIso8601String(), recurringId, _userId],
    );
    if (!active) {
      // Deactivating: remove pre-generated future transactions.
      await _deletePreGeneratedFuture(db, recurringId, DateTime.now());
    }
    return true;
  }

  Future<bool> deleteRecurringTransaction(String recurringId,
      {bool deleteOccurrences = true}) async {
    final db = await database;
    final existing = await db.query(
      'SELECT id FROM recurring_transactions WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [recurringId, _userId],
    );
    if (existing.isEmpty) return false;
    if (deleteOccurrences) {
      await db.execute(
        'DELETE FROM transactions WHERE recurring_id = ? AND user_id = ?',
        [recurringId, _userId],
      );
    } else {
      // Keep past occurrences as one-offs, but remove pre-generated future ones.
      await _deletePreGeneratedFuture(db, recurringId, DateTime.now());
    }
    await db.execute('DELETE FROM recurring_exceptions WHERE recurring_id = ?', [recurringId]);
    await db.execute(
      'DELETE FROM recurring_transactions WHERE id = ? AND user_id = ?',
      [recurringId, _userId],
    );
    return true;
  }

  Future<void> _deleteRecurringWithChildren(SqliteCrdt db, String recurringId) async {
    await db.execute(
      'DELETE FROM transactions WHERE recurring_id = ? AND user_id = ?',
      [recurringId, _userId],
    );
    await db.execute('DELETE FROM recurring_exceptions WHERE recurring_id = ?', [recurringId]);
    await db.execute(
      'DELETE FROM recurring_transactions WHERE id = ? AND user_id = ?',
      [recurringId, _userId],
    );
  }

  Future<void> markRecurringOccurrenceDeleted(String recurringId, String date) async {
    final db = await database;
    await db.execute(
      'INSERT OR REPLACE INTO recurring_exceptions (id, recurring_id, date) VALUES (?1, ?2, ?3)',
      [_newId(), recurringId, date],
    );
  }

  /// Deletes every leg of a recurring occurrence (a transfer is two rows).
  /// Call together with [markRecurringOccurrenceDeleted] to stop regeneration.
  Future<void> deleteRecurringOccurrence(
      String recurringId, String date) async {
    final db = await database;
    await db.execute(
      'DELETE FROM transactions WHERE recurring_id = ? AND date = ? AND user_id = ?',
      [recurringId, date, _userId],
    );
  }

  /// Re-links a recreated transaction to its recurring template (editing one
  /// occurrence of a transfer deletes and rebuilds both legs).
  Future<void> setTransactionRecurringId(
      String transactionId, String recurringId) async {
    final db = await database;
    await db.execute(
      'UPDATE transactions SET recurring_id = ? WHERE id = ? AND user_id = ?',
      [recurringId, transactionId, _userId],
    );
  }

  /// Deletes pre-generated future transactions for [recurringId] that fall
  /// beyond [today] (i.e. occurrences generated by the look-ahead window that
  /// are no longer valid after a template is deleted, deactivated or rescheduled).
  Future<void> _deletePreGeneratedFuture(
      SqliteCrdt db, String recurringId, DateTime today) async {
    final todayStr = RecurringService.dateOnly(today);
    await db.execute(
      'DELETE FROM transactions WHERE recurring_id = ? AND user_id = ? AND date > ?',
      [recurringId, _userId, todayStr],
    );
  }

  RecurringTransaction _recurringFromRow(Map<String, Object?> row) {
    return RecurringTransaction(
      id: row['id'] as String?,
      userId: row['user_id'] as String,
      accountId: row['account_id'] as String?,
      destAccountId: row['dest_account_id'] as String?,
      descriptionId: row['description_id'] as String?,
      tagId: row['tag_id'] as String?,
      amount: Account.parseDecimal(row['amount']),
      transactionType: row['transaction_type'] as String,
      currency: row['currency'] as String? ?? 'EUR',
      notes: row['notes'] is String ? (row['notes'] as String) : null,
      frequency: row['frequency'] as String,
      interval: row['interval'] as int? ?? 1,
      dayOfWeek: row['day_of_week'] as int?,
      dayOfMonth: row['day_of_month'] as int?,
      startDate: row['start_date'] as String,
      endDate: row['end_date'] as String?,
      nextDueDate: row['next_due_date'] as String,
      active: (row['active'] as int? ?? 1) == 1,
      createdAt: row['created_at'] as String?,
      updatedAt: row['updated_at'] as String?,
    );
  }

  Future<RecurringTransactionWithDetails?> getRecurringTransaction(
      String recurringId) async {
    final db = await database;
    final rows = await db.query('''
      SELECT r.*, a.name as account_name, a.color as account_color,
             a.currency as account_currency,
             da.name as dest_account_name, da.color as dest_account_color,
             da.currency as dest_account_currency,
             d.name as description_name,
             tg.name as tag_name, tg.color as tag_color,
             (SELECT COUNT(DISTINCT t.date) FROM transactions t WHERE t.recurring_id = r.id AND t.is_deleted = 0) as generated_count
      FROM recurring_transactions r
      LEFT JOIN accounts a ON r.account_id = a.id AND a.is_deleted = 0
      LEFT JOIN accounts da ON r.dest_account_id = da.id AND da.is_deleted = 0
      LEFT JOIN descriptions d ON r.description_id = d.id AND d.is_deleted = 0
      LEFT JOIN tags tg ON r.tag_id = tg.id AND tg.is_deleted = 0
      WHERE r.id = ? AND r.user_id = ? AND r.is_deleted = 0
    ''', [recurringId, _userId]);
    if (rows.isEmpty) return null;
    final r = rows.first;
    return RecurringTransactionWithDetails(
      id: r['id'] as String?,
      userId: r['user_id'] as String,
      accountId: r['account_id'] as String?,
      destAccountId: r['dest_account_id'] as String?,
      descriptionId: r['description_id'] as String?,
      tagId: r['tag_id'] as String?,
      amount: await _decryptAmount(r['amount']),
      transactionType: r['transaction_type'] as String,
      currency: r['currency'] as String? ?? 'EUR',
      notes: await _decryptValue(r['notes']),
      frequency: r['frequency'] as String,
      interval: r['interval'] as int? ?? 1,
      dayOfWeek: r['day_of_week'] as int?,
      dayOfMonth: r['day_of_month'] as int?,
      startDate: r['start_date'] as String,
      endDate: r['end_date'] as String?,
      nextDueDate: r['next_due_date'] as String,
      active: (r['active'] as int? ?? 1) == 1,
      createdAt: r['created_at'] as String?,
      updatedAt: r['updated_at'] as String?,
      accountName: await _decryptValue(r['account_name']),
      accountColor: r['account_color'] as String?,
      accountCurrency: r['account_currency'] as String?,
      destAccountName: await _decryptValue(r['dest_account_name']),
      destAccountColor: r['dest_account_color'] as String?,
      destAccountCurrency: r['dest_account_currency'] as String?,
      descriptionName: await _decryptValue(r['description_name']),
      tagName: r['tag_name'] as String?,
      tagColor: r['tag_color'] as String?,
      generatedCount: r['generated_count'] as int? ?? 0,
    );
  }

  Future<List<RecurringTransactionWithDetails>> getRecurringTransactions() async {
    final db = await database;
    final rows = await db.query('''
      SELECT r.*, a.name as account_name, a.color as account_color,
             a.currency as account_currency,
             da.name as dest_account_name, da.color as dest_account_color,
             da.currency as dest_account_currency,
             d.name as description_name,
             tg.name as tag_name, tg.color as tag_color,
             (SELECT COUNT(DISTINCT t.date) FROM transactions t WHERE t.recurring_id = r.id AND t.is_deleted = 0) as generated_count
      FROM recurring_transactions r
      LEFT JOIN accounts a ON r.account_id = a.id AND a.is_deleted = 0
      LEFT JOIN accounts da ON r.dest_account_id = da.id AND da.is_deleted = 0
      LEFT JOIN descriptions d ON r.description_id = d.id AND d.is_deleted = 0
      LEFT JOIN tags tg ON r.tag_id = tg.id AND tg.is_deleted = 0
      WHERE r.user_id = ? AND r.is_deleted = 0
      ORDER BY r.next_due_date ASC, r.id DESC
    ''', [_userId]);

    final results = <RecurringTransactionWithDetails>[];
    for (final r in rows) {
      results.add(RecurringTransactionWithDetails(
        id: r['id'] as String?,
        userId: r['user_id'] as String,
        accountId: r['account_id'] as String?,
        destAccountId: r['dest_account_id'] as String?,
        descriptionId: r['description_id'] as String?,
        tagId: r['tag_id'] as String?,
        amount: await _decryptAmount(r['amount']),
        transactionType: r['transaction_type'] as String,
        currency: r['currency'] as String? ?? 'EUR',
        notes: await _decryptValue(r['notes']),
        frequency: r['frequency'] as String,
        interval: r['interval'] as int? ?? 1,
        dayOfWeek: r['day_of_week'] as int?,
        dayOfMonth: r['day_of_month'] as int?,
        startDate: r['start_date'] as String,
        endDate: r['end_date'] as String?,
        nextDueDate: r['next_due_date'] as String,
        active: (r['active'] as int? ?? 1) == 1,
        createdAt: r['created_at'] as String?,
        updatedAt: r['updated_at'] as String?,
        accountName: await _decryptValue(r['account_name']),
        accountColor: r['account_color'] as String?,
        accountCurrency: r['account_currency'] as String?,
        destAccountName: await _decryptValue(r['dest_account_name']),
        destAccountColor: r['dest_account_color'] as String?,
        destAccountCurrency: r['dest_account_currency'] as String?,
        descriptionName: await _decryptValue(r['description_name']),
        tagName: r['tag_name'] as String?,
        tagColor: r['tag_color'] as String?,
        generatedCount: r['generated_count'] as int? ?? 0,
      ));
    }
    return results;
  }

  /// Generates due occurrences for all active recurring templates of the
  /// current user. Idempotent: occurrences that already exist (or were
  /// explicitly deleted) are never recreated.
  Future<void> generateDueRecurring() async {
    if (_userId == null) return;
    if (_encryptionKey == null) return;
    final db = await database;

    // Deduplicate any previously duplicated recurring occurrences.
    // Keeps the row with the smallest id for each
    // (recurring_id, date, transaction_type) group so a transfer's two legs
    // (expense + income) both survive.
    await db.execute('''
      DELETE FROM transactions WHERE id NOT IN (
        SELECT MIN(id) FROM transactions
        WHERE recurring_id IS NOT NULL AND user_id = ? AND is_deleted = 0
        GROUP BY recurring_id, date, transaction_type
      ) AND recurring_id IS NOT NULL AND user_id = ? AND is_deleted = 0
    ''', [_userId, _userId]);

    final rows = await db.query(
      'SELECT * FROM recurring_transactions WHERE user_id = ? AND active = 1 AND is_deleted = 0',
      [_userId],
    );
    for (final row in rows) {
      final base = _recurringFromRow(row);
      final rec = RecurringTransaction(
        id: base.id,
        userId: base.userId,
        accountId: base.accountId,
        destAccountId: base.destAccountId,
        descriptionId: base.descriptionId,
        tagId: base.tagId,
        amount: await _decryptAmount(row['amount']),
        transactionType: base.transactionType,
        currency: base.currency,
        notes: await _decryptValue(row['notes']),
        frequency: base.frequency,
        interval: base.interval,
        dayOfWeek: base.dayOfWeek,
        dayOfMonth: base.dayOfMonth,
        startDate: base.startDate,
        endDate: base.endDate,
        nextDueDate: base.nextDueDate,
        active: base.active,
      );
      await _generateForTemplate(db, rec);
    }
  }

  /// Dates whose transfer pair is complete, i.e. both an expense source leg
  /// and an income destination leg exist. A half-deleted pair must be
  /// regenerated rather than treated as done.
  static Set<String> _completeTransferDates(
    List<Map<String, Object?>> rows,
  ) {
    final typesByDate = <String, Set<String>>{};
    for (final r in rows) {
      (typesByDate[r['date'] as String] ??= <String>{}).add(
        r['transaction_type'] as String,
      );
    }
    return {
      for (final entry in typesByDate.entries)
        if (entry.value.contains('expense') && entry.value.contains('income'))
          entry.key,
    };
  }

  Future<void> _generateForTemplate(
      SqliteCrdt db, RecurringTransaction rec) async {
    final id = rec.id;
    if (id == null) return;
    final isTransfer = rec.transactionType == 'transfer';

    final existingRows = await db.query(
      'SELECT id, date, amount, transaction_type FROM transactions WHERE recurring_id = ? AND user_id = ? AND is_deleted = 0',
      [id, _userId],
    );
    final existingDates = isTransfer
        ? _completeTransferDates(existingRows)
        : existingRows.map((r) => r['date'] as String).toSet();

    final exceptionRows = await db.query(
      'SELECT date FROM recurring_exceptions WHERE recurring_id = ? AND is_deleted = 0',
      [id],
    );
    final exceptionDates = exceptionRows.map((r) => r['date'] as String).toSet();

    final plan = RecurringService.planGeneration(
      rec,
      existingDates: existingDates,
      exceptionDates: exceptionDates,
      today: DateTime.now(),
      lookAheadDays: 5,
    );

    // Re-query existing dates right before inserting to close the race window
    // caused by concurrent calls to generateDueRecurring().
    final freshRows = await db.query(
      'SELECT date, transaction_type FROM transactions WHERE recurring_id = ? AND user_id = ? AND is_deleted = 0',
      [id, _userId],
    );
    final freshDates = isTransfer
        ? _completeTransferDates(freshRows)
        : freshRows.map((r) => r['date'] as String).toSet();
    final freshTypesByDate = <String, Set<String>>{};
    if (isTransfer) {
      for (final r in freshRows) {
        (freshTypesByDate[r['date'] as String] ??= <String>{}).add(
          r['transaction_type'] as String,
        );
      }
    }

    // A transfer leg is described by its counterpart's live account name, so
    // both accounts must still exist. A deleted account leaves the template
    // dormant instead of generating an unmergeable orphan leg.
    String? srcDescId;
    String? destDescId;
    String? srcName;
    String? destName;
    String srcCurrency = rec.currency;
    String destCurrency = rec.currency;
    Decimal destAmount = rec.amount;
    if (isTransfer) {
      final srcId = rec.accountId;
      final destId = rec.destAccountId;
      if (srcId == null || destId == null) return;
      srcName = await _getAccountName(srcId);
      destName = await _getAccountName(destId);
      if (srcName == null || destName == null) return;
      srcCurrency = await getAccountCurrency(srcId) ?? rec.currency;
      destCurrency = await getAccountCurrency(destId) ?? rec.currency;
      if (srcCurrency != destCurrency) {
        final rate = await getExchangeRate(srcCurrency, destCurrency);
        if (rate != null) {
          destAmount = rec.amount * Decimal.parse(rate.toString());
        }
      }
      srcDescId = await getOrCreateDescription('Transfer to $destName');
      destDescId = await getOrCreateDescription('Transfer from $srcName');
    }

    // Repair occurrences whose amount was written while the encryption key was
    // unavailable (the null-key generation bug stored an unencrypted 0). Only
    // rewrite when the stored value is a plaintext zero that does not decrypt,
    // so legitimately edited occurrences are left untouched.
    final correctAmount = await _encrypt(rec.amount.toString());
    final correctDestAmount = await _encrypt(destAmount.toString());
    for (final existing in existingRows) {
      if (await _isUnencryptedZeroAmount(existing['amount'])) {
        final fixedAmount = isTransfer &&
                existing['transaction_type'] == 'income'
            ? correctDestAmount
            : correctAmount;
        await db.execute(
          'UPDATE transactions SET amount = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ? AND user_id = ?',
          [fixedAmount, existing['id'], _userId],
        );
      }
    }

    for (final dateStr in plan.dueDates) {
      if (freshDates.contains(dateStr)) continue;
      if (isTransfer) {
        final types = freshTypesByDate[dateStr] ?? const <String>{};
        if (!types.contains('expense')) {
          await _insertRecurringOccurrence(
            db,
            rec,
            dateStr,
            accountId: rec.accountId,
            descriptionId: srcDescId,
            tagId: null,
            transactionType: 'expense',
            amount: rec.amount,
            currency: srcCurrency,
            notes: 'Transfer to $destName',
          );
        }
        if (!types.contains('income')) {
          await _insertRecurringOccurrence(
            db,
            rec,
            dateStr,
            accountId: rec.destAccountId,
            descriptionId: destDescId,
            tagId: null,
            transactionType: 'income',
            amount: destAmount,
            currency: destCurrency,
            notes: 'Transfer from $srcName',
          );
        }
      } else {
        await _insertRecurringOccurrence(
          db,
          rec,
          dateStr,
          accountId: rec.accountId,
          descriptionId: rec.descriptionId,
          tagId: rec.tagId,
          transactionType: rec.transactionType,
          amount: rec.amount,
          currency: rec.currency,
          notes: rec.notes,
        );
      }
    }

    if (plan.ended) {
      await db.execute(
        'UPDATE recurring_transactions SET active = 0, next_due_date = ? WHERE id = ?',
        [plan.nextDueDate, id],
      );
    } else {
      await db.execute(
        'UPDATE recurring_transactions SET next_due_date = ? WHERE id = ?',
        [plan.nextDueDate, id],
      );
    }
  }

  Future<void> _insertRecurringOccurrence(
    SqliteCrdt db,
    RecurringTransaction rec,
    String date, {
    required String? accountId,
    required String? descriptionId,
    required String? tagId,
    required String transactionType,
    required Decimal amount,
    required String currency,
    required String? notes,
  }) async {
    final nowIso = DateTime.now().toIso8601String();
    await db.execute(
      'INSERT INTO transactions (id, user_id, account_id, description_id, tag_id, date, amount, transaction_type, currency, notes, recurring_id, created_at, updated_at) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)',
      [
        _newId(),
        rec.userId,
        accountId,
        descriptionId,
        tagId,
        date,
        await _encrypt(amount.toString()),
        transactionType,
        currency,
        await _encrypt(notes),
        rec.id,
        nowIso,
        nowIso,
      ],
    );
  }

  /// True when [raw] is the null-key generation corruption: a plaintext zero
  /// that does not decrypt under the current key.
  Future<bool> _isUnencryptedZeroAmount(dynamic raw) async {
    if (_encryptionKey == null) return false;
    if (raw is num) return raw.toDouble() == 0.0;
    final s = raw?.toString() ?? '';
    if (s.isEmpty) return false;
    final decrypted = await _decrypt(s);
    if (decrypted != null && decrypted != s) return false;
    final v = Decimal.tryParse(s);
    return v != null && v == Decimal.zero;
  }

  // ==================== STATISTICS ====================

  /// Starting amounts of all accounts, expressed relative to a window start.
  ///
  /// Returns the total of amounts active at [windowStartIso] — live accounts
  /// plus accounts whose deletion lies inside the window — and, for each
  /// in-window deletion, a negative contribution dated at the deletion date.
  /// The assets graph thus keeps history intact for buckets before the
  /// deletion and drops the starting amount ("lowers by {starting amount}")
  /// from the deletion date onward.
  Future<(Decimal, List<(String, Decimal)>)> _accountStartingParts(
    String windowStartIso,
    String targetCurrency,
  ) async {
    final db = await database;
    final acctRows = await db.query(
      "SELECT starting_amount, currency, is_deleted, deleted_at FROM accounts "
      "WHERE user_id = ? AND type != 'stock'",
      [_userId],
    );

    Decimal startingTotal = Decimal.zero;
    final deletions = <(String, Decimal)>[];
    for (final row in acctRows) {
      final amount = await _decryptAmount(row['starting_amount']);
      final acctCurrency = (row['currency'] as String?) ?? 'EUR';
      Decimal converted;
      if (acctCurrency == targetCurrency) {
        converted = amount;
      } else {
        final rate = await getExchangeRate(acctCurrency, targetCurrency);
        converted = amount * Decimal.parse((rate ?? 1.0).toString());
      }
      if (converted == Decimal.zero) continue;

      final isDeleted = ((row['is_deleted'] ?? 0) as int) == 1;
      final deletedAt = row['deleted_at'] as String?;
      final diesInWindow =
          isDeleted && deletedAt != null && deletedAt.compareTo(windowStartIso) > 0;

      if (diesInWindow) {
        // Counts in the base and drops out once its deletion date is passed.
        startingTotal += converted;
        deletions.add((deletedAt, -converted));
      } else if (!isDeleted) {
        startingTotal += converted;
      }
      // is_deleted without a usable date: treated as deleted before the
      // window, excluded everywhere.
    }
    deletions.sort((a, b) => a.$1.compareTo(b.$1));
    return (startingTotal, deletions);
  }

  Future<Decimal> getTotalPatrimony(
      {String targetCurrency = 'EUR', String? before}) async {
    final db = await database;
    final acctRows = await db.query(
      "SELECT starting_amount, currency FROM accounts WHERE user_id = ? "
      "AND type != 'stock' "
      '${before != null ? 'AND (is_deleted = 0 OR deleted_at >= ?)' : 'AND is_deleted = 0'}',
      before != null ? [_userId, before] : [_userId],
    );

    Decimal total = Decimal.zero;
    for (final row in acctRows) {
      final amount = await _decryptAmount(row['starting_amount']);
      final acctCurrency = (row['currency'] as String?) ?? 'EUR';
      if (amount == Decimal.zero) continue;
      if (acctCurrency == targetCurrency) {
        total += amount;
      } else {
        final rate = await getExchangeRate(acctCurrency, targetCurrency);
        total += amount * Decimal.parse((rate ?? 1.0).toString());
      }
    }

    final today = DateTime.now().toIso8601String().substring(0, 10);
    final txnRows = await db.query(
      'SELECT t.amount, t.transaction_type, COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency '
      'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
      'WHERE t.user_id = ? AND t.is_deleted = 0 AND t.date <= ? '
      "AND (t.account_id IS NULL OR t.account_id NOT IN "
      "(SELECT id FROM accounts WHERE type = 'stock'))"
      '${before != null ? ' AND t.date < ?' : ''}',
      before != null ? [_userId, today, before] : [_userId, today],
    );

    for (final row in txnRows) {
      final amount = await _decryptAmount(row['amount']);
      final type = row['transaction_type'] as String;
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';
      final signedAmount = type == 'income' ? amount : (type == 'expense' ? -amount : Decimal.zero);
      if (signedAmount == Decimal.zero) continue;
      if (txnCurrency == targetCurrency) {
        total += signedAmount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        total += signedAmount * Decimal.parse((rate ?? 1.0).toString());
      }
    }
    return total;
  }

  Future<Decimal> getBalance({String targetCurrency = 'EUR', String? before}) async {
    final db = await database;

    final acctRows = await db.query(
      'SELECT starting_amount, currency FROM accounts WHERE type = ? AND user_id = ? '
      '${before != null ? 'AND (is_deleted = 0 OR deleted_at >= ?)' : 'AND is_deleted = 0'}',
      before != null ? ['checking', _userId, before] : ['checking', _userId],
    );

    Decimal total = Decimal.zero;
    for (final row in acctRows) {
      final amount = await _decryptAmount(row['starting_amount']);
      final acctCurrency = (row['currency'] as String?) ?? 'EUR';
      if (amount == Decimal.zero) continue;
      if (acctCurrency == targetCurrency) {
        total += amount;
      } else {
        final rate = await getExchangeRate(acctCurrency, targetCurrency);
        total += amount * Decimal.parse((rate ?? 1.0).toString());
      }
    }

    final today = DateTime.now().toIso8601String().substring(0, 10);
    final txnRows = await db.query(
      'SELECT t.amount, t.transaction_type, t.account_id, '
      'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency, a.type as account_type '
      'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
      'WHERE t.user_id = ? AND t.is_deleted = 0 AND t.date <= ?'
      '${before != null ? ' AND t.date < ?' : ''}',
      before != null ? [_userId, today, before] : [_userId, today],
    );

    for (final row in txnRows) {
      final accountType = row['account_type'] as String?;
      if (accountType != 'checking') continue;

      final amount = await _decryptAmount(row['amount']);
      final type = row['transaction_type'] as String;
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';
      final signedAmount = type == 'income' ? amount : (type == 'expense' ? -amount : Decimal.zero);
      if (signedAmount == Decimal.zero) continue;
      if (txnCurrency == targetCurrency) {
        total += signedAmount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        total += signedAmount * Decimal.parse((rate ?? 1.0).toString());
      }
    }
    return total;
  }

  Future<Decimal> getSavingsTotal({String targetCurrency = 'EUR', String? before}) async {
    final db = await database;

    final acctRows = await db.query(
      'SELECT starting_amount, currency FROM accounts WHERE type = ? AND user_id = ? '
      '${before != null ? 'AND (is_deleted = 0 OR deleted_at >= ?)' : 'AND is_deleted = 0'}',
      before != null ? ['savings', _userId, before] : ['savings', _userId],
    );

    Decimal total = Decimal.zero;
    for (final row in acctRows) {
      final amount = await _decryptAmount(row['starting_amount']);
      final acctCurrency = (row['currency'] as String?) ?? 'EUR';
      if (amount == Decimal.zero) continue;
      if (acctCurrency == targetCurrency) {
        total += amount;
      } else {
        final rate = await getExchangeRate(acctCurrency, targetCurrency);
        total += amount * Decimal.parse((rate ?? 1.0).toString());
      }
    }

    final today = DateTime.now().toIso8601String().substring(0, 10);
    final txnRows = await db.query(
      'SELECT t.amount, t.transaction_type, '
      'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency '
      'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
      'WHERE a.type = ? AND t.user_id = ? AND t.is_deleted = 0 AND t.date <= ?'
      '${before != null ? ' AND t.date < ?' : ''}',
      before != null ? ['savings', _userId, today, before] : ['savings', _userId, today],
    );

    for (final row in txnRows) {
      final amount = await _decryptAmount(row['amount']);
      final type = row['transaction_type'] as String;
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';
      final signedAmount = type == 'income' ? amount : (type == 'expense' ? -amount : Decimal.zero);
      if (signedAmount == Decimal.zero) continue;
      if (txnCurrency == targetCurrency) {
        total += signedAmount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        total += signedAmount * Decimal.parse((rate ?? 1.0).toString());
      }
    }
    return total;
  }

  Future<Map<String, Decimal>> getMonthlySummary(
      {int? year,
      int? month,
      String targetCurrency = 'EUR',
      int? untilDay}) async {
    final now = DateTime.now();
    final y = year ?? now.year;
    final m = month ?? now.month;
    final startDate = '$y-${m.toString().padLeft(2, '0')}-01';
    final bool isCurrentMonth = y == now.year && m == now.month;
    // `untilDay` caps a past month at the day-of-month given, so a
    // month-to-date figure can be compared against the same window last
    // month instead of the whole month.
    final String endDate;
    final String op;
    if (untilDay != null && !isCurrentMonth) {
      final lastDay = DateTime(y, m + 1, 0).day;
      final day = untilDay.clamp(1, lastDay);
      endDate =
          '$y-${m.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}';
      op = '<=';
    } else if (isCurrentMonth) {
      endDate = now.toIso8601String().substring(0, 10);
      op = '<=';
    } else {
      final endMonth = m == 12 ? 1 : m + 1;
      final endYear = m == 12 ? y + 1 : y;
      endDate = '$endYear-${endMonth.toString().padLeft(2, '0')}-01';
      op = '<';
    }

    final db = await database;
    final txnRows = await db.query(
      'SELECT t.amount, t.transaction_type, t.account_id, '
      'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency, a.type as account_type, '
      'd.name as description_name '
      'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
      'LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0 '
      'WHERE t.date >= ? AND t.date $op ? AND t.user_id = ? AND t.is_deleted = 0',
      [startDate, endDate, _userId],
    );

    Decimal income = Decimal.zero;
    Decimal expenses = Decimal.zero;
    for (final row in txnRows) {
      final accountType = row['account_type'] as String?;
      final hasAccount = row['account_id'] != null;
      if (accountType != 'checking' && accountType != 'stock' && hasAccount) continue;

      final desc = await _decryptValue(row['description_name']);
      if (desc != null && _isTransferDescription(desc)) continue;

      final amount = await _decryptAmount(row['amount']);
      final type = row['transaction_type'] as String;
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';

      Decimal convertedAmount;
      if (txnCurrency == targetCurrency) {
        convertedAmount = amount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        convertedAmount = amount * Decimal.parse((rate ?? 1.0).toString());
      }

      if (type == 'income') {
        income += convertedAmount;
      } else if (type == 'expense') {
        expenses += convertedAmount;
      }
    }
    return {'income': income, 'expenses': expenses, 'balance': income - expenses};
  }

  Future<Map<String, Decimal>> getRollingSummary(
      {int days = 30, String targetCurrency = 'EUR', String? endDate}) async {
    final now = DateTime.now();
    // `endDate` shifts the window back, so the latest 30 days can be
    // compared against the 30 days before them.
    final end = endDate ?? now.toIso8601String().substring(0, 10);
    final startDate = DateTime.parse(end)
        .subtract(Duration(days: days))
        .toIso8601String()
        .substring(0, 10);

    final db = await database;
    final txnRows = await db.query(
      'SELECT t.amount, t.transaction_type, t.account_id, '
      'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency, a.type as account_type, '
      'd.name as description_name '
      'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
      'LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0 '
      'WHERE t.date >= ? AND t.date <= ? AND t.user_id = ? AND t.is_deleted = 0',
      [startDate, end, _userId],
    );

    Decimal income = Decimal.zero;
    Decimal expenses = Decimal.zero;
    for (final row in txnRows) {
      final accountType = row['account_type'] as String?;
      final hasAccount = row['account_id'] != null;
      if (accountType != 'checking' && accountType != 'stock' && hasAccount) continue;

      final desc = await _decryptValue(row['description_name']);
      if (desc != null && _isTransferDescription(desc)) continue;

      final amount = await _decryptAmount(row['amount']);
      final type = row['transaction_type'] as String;
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';

      Decimal convertedAmount;
      if (txnCurrency == targetCurrency) {
        convertedAmount = amount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        convertedAmount = amount * Decimal.parse((rate ?? 1.0).toString());
      }

      if (type == 'income') {
        income += convertedAmount;
      } else if (type == 'expense') {
        expenses += convertedAmount;
      }
    }
    return {'income': income, 'expenses': expenses, 'balance': income - expenses};
  }

  /// Lifetime totals used for the dashboard averages section.
  ///
  /// Same conventions as [getMonthlySummary]: checking accounts only
  /// (plus orphan transactions), transfers excluded, past and present
  /// transactions only. [months] counts calendar months from the first
  /// recorded transaction to today (minimum 1). [monthIncome]/[monthExpenses]
  /// are the current calendar month's totals (useful to compare the mean
  /// with and without the latest month, even in rolling mode).
  Future<Map<String, dynamic>> getLifetimeStats({String targetCurrency = 'EUR'}) async {
    final db = await database;
    final now = DateTime.now();
    final endDate = now.toIso8601String().substring(0, 10);
    final monthStart =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-01';

    final firstDate = await getFirstTransactionDate();
    int months = 1;
    if (firstDate != null) {
      final first = DateTime.parse(firstDate);
      months = (now.year - first.year) * 12 + (now.month - first.month) + 1;
      if (months < 1) months = 1;
    }

    final acctRows = await db.query(
      'SELECT starting_amount, currency FROM accounts WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    Decimal startingTotal = Decimal.zero;
    for (final row in acctRows) {
      final amount = await _decryptAmount(row['starting_amount']);
      final acctCurrency = (row['currency'] as String?) ?? 'EUR';
      if (amount == Decimal.zero) continue;
      if (acctCurrency == targetCurrency) {
        startingTotal += amount;
      } else {
        final rate = await getExchangeRate(acctCurrency, targetCurrency);
        startingTotal += amount * Decimal.parse((rate ?? 1.0).toString());
      }
    }

    final txnRows = await db.query(
      'SELECT t.amount, t.transaction_type, t.account_id, t.date, '
      'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency, a.type as account_type, '
      'd.name as description_name '
      'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
      'LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0 '
      'WHERE t.date <= ? AND t.user_id = ? AND t.is_deleted = 0',
      [endDate, _userId],
    );

    Decimal income = Decimal.zero;
    Decimal expenses = Decimal.zero;
    Decimal monthIncome = Decimal.zero;
    Decimal monthExpenses = Decimal.zero;
    for (final row in txnRows) {
      final accountType = row['account_type'] as String?;
      final hasAccount = row['account_id'] != null;
      if (accountType != 'checking' && accountType != 'stock' && hasAccount) continue;

      final desc = await _decryptValue(row['description_name']);
      if (desc != null && _isTransferDescription(desc)) continue;

      final amount = await _decryptAmount(row['amount']);
      final type = row['transaction_type'] as String;
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';

      Decimal convertedAmount;
      if (txnCurrency == targetCurrency) {
        convertedAmount = amount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        convertedAmount = amount * Decimal.parse((rate ?? 1.0).toString());
      }

      final inCurrentMonth =
          (row['date'] as String).compareTo(monthStart) >= 0;
      if (type == 'income') {
        income += convertedAmount;
        if (inCurrentMonth) monthIncome += convertedAmount;
      } else if (type == 'expense') {
        expenses += convertedAmount;
        if (inCurrentMonth) monthExpenses += convertedAmount;
      }
    }
    return {
      'income': income,
      'expenses': expenses,
      'monthIncome': monthIncome,
      'monthExpenses': monthExpenses,
      'startingTotal': startingTotal,
      'firstDate': firstDate,
      'months': months,
    };
  }

  /// Daily series for the stat-card comparison modal.
  ///
  /// [kind] is `checking` or `savings` (daily account balance, starting
  /// amounts included, every transaction counted like [getBalance]) or
  /// `income`/`expense` (daily cumulative flows, same conventions as
  /// [getMonthlySummary]: checking accounts plus orphans, transfers
  /// excluded).
  ///
  /// Returns `previous`: one cumulative value per day of last month, and
  /// `current`: one per elapsed day of this month (up to today).
  Future<Map<String, dynamic>> getStatComparisonSeries({
    required String kind,
    String targetCurrency = 'EUR',
  }) async {
    final db = await database;
    final now = DateTime.now();
    final today = now.toIso8601String().substring(0, 10);
    final thisMonth = DateTime(now.year, now.month, 1);
    final prevMonth = DateTime(now.year, now.month - 1, 1);
    final prevMonthDays = DateTime(now.year, now.month, 0).day;
    final currentDays = now.day;
    final prevStart = prevMonth.toIso8601String().substring(0, 10);

    final isBalance = kind == 'checking' || kind == 'savings';

    Future<Decimal> convert(Decimal amount, String? currency) async {
      final from = currency ?? 'EUR';
      if (from == targetCurrency) return amount;
      final rate = await getExchangeRate(from, targetCurrency);
      return amount * Decimal.parse((rate ?? 1.0).toString());
    }

    // For balances, start from the account(s) state before the previous
    // month: starting amounts plus every earlier transaction. Accounts
    // deleted inside the shown window still counted before their deletion
    // date (the starting amount is kept on the soft-deleted row), so they
    // contribute to the baseline and drop out as a daily delta on that date.
    Decimal balance = Decimal.zero;
    final deletionDeltas = <String, Decimal>{};
    if (isBalance) {
      final acctRows = await db.query(
        'SELECT starting_amount, currency, is_deleted, deleted_at FROM accounts '
        'WHERE type = ? AND user_id = ?',
        [kind, _userId],
      );
      for (final row in acctRows) {
        final isDeleted = ((row['is_deleted'] ?? 0) as int) == 1;
        final deletedAt = row['deleted_at'] as String?;
        if (isDeleted &&
            (deletedAt == null || deletedAt.compareTo(prevStart) < 0)) {
          continue;
        }
        final converted = await convert(
            await _decryptAmount(row['starting_amount']),
            row['currency'] as String?);
        balance += converted;
        if (isDeleted) {
          deletionDeltas[deletedAt!] =
              (deletionDeltas[deletedAt] ?? Decimal.zero) - converted;
        }
      }
      final beforeRows = await db.query(
        'SELECT t.amount, t.transaction_type, '
        'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency '
        'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
        'WHERE a.type = ? AND t.user_id = ? AND t.is_deleted = 0 '
        'AND t.date < ?',
        [kind, _userId, prevStart],
      );
      for (final row in beforeRows) {
        balance += await convert(
            _signedAmount(row['transaction_type'] as String,
                await _decryptAmount(row['amount'])),
            row['currency'] as String?);
      }
    }

    final rows = isBalance
        ? await db.query(
            'SELECT t.amount, t.transaction_type, t.date, '
            'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency '
            'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
            'WHERE a.type = ? AND t.user_id = ? AND t.is_deleted = 0 '
            'AND t.date >= ? AND t.date <= ?',
            [kind, _userId, prevStart, today],
          )
        : await db.query(
            'SELECT t.amount, t.transaction_type, t.date, t.account_id, '
            'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency, '
            'a.type as account_type, d.name as description_name '
            'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
            'LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0 '
            'WHERE t.user_id = ? AND t.is_deleted = 0 '
            'AND t.date >= ? AND t.date <= ?',
            [_userId, prevStart, today],
          );

    final prevDaily = List<double>.filled(prevMonthDays, 0.0);
    final currDaily = List<double>.filled(currentDays, 0.0);
    final prevKey =
        '${prevMonth.year}-${prevMonth.month.toString().padLeft(2, '0')}';
    final currKey =
        '${thisMonth.year}-${thisMonth.month.toString().padLeft(2, '0')}';

    for (final row in rows) {
      final date = row['date'] as String;
      final monthKey = date.substring(0, 7);
      final day = int.parse(date.substring(8, 10));
      final type = row['transaction_type'] as String;

      Decimal delta;
      if (isBalance) {
        delta = _signedAmount(type, await _decryptAmount(row['amount']));
      } else {
        // Same filters as getMonthlySummary: checking + orphan transactions,
        // transfers excluded.
        final accountType = row['account_type'] as String?;
        final hasAccount = row['account_id'] != null;
        if (accountType != 'checking' && accountType != 'stock' && hasAccount) continue;
        final desc = await _decryptValue(row['description_name']);
        if (desc != null && _isTransferDescription(desc)) continue;
        if (type != kind) continue;
        delta = await _decryptAmount(row['amount']);
      }
      final converted = await convert(delta, row['currency'] as String?);

      if (monthKey == prevKey && day <= prevMonthDays) {
        prevDaily[day - 1] += converted.toDouble();
      } else if (monthKey == currKey && day <= currentDays) {
        currDaily[day - 1] += converted.toDouble();
      }
    }

    for (final entry in deletionDeltas.entries) {
      final monthKey = entry.key.substring(0, 7);
      final day = int.parse(entry.key.substring(8, 10));
      if (monthKey == prevKey && day <= prevMonthDays) {
        prevDaily[day - 1] += entry.value.toDouble();
      } else if (monthKey == currKey && day <= currentDays) {
        currDaily[day - 1] += entry.value.toDouble();
      }
    }

    final previous = <double>[];
    var running = isBalance ? balance.toDouble() : 0.0;
    for (final delta in prevDaily) {
      running += delta;
      previous.add(running);
    }
    if (!isBalance) running = 0.0;
    final current = <double>[];
    for (final delta in currDaily) {
      running += delta;
      current.add(running);
    }

    return {
      'previous': previous,
      'current': current,
      'isBalance': isBalance,
    };
  }

  Decimal _signedAmount(String type, Decimal amount) => type == 'income'
      ? amount
      : (type == 'expense' ? -amount : Decimal.zero);

  Future<List<Map<String, dynamic>>> getAccountsDistribution(
      {String targetCurrency = 'EUR', String? endDate}) async {
    final db = await database;
    final acctRows = await db.query(
      "SELECT * FROM accounts WHERE user_id = ? AND is_deleted = 0 "
      "AND type != 'stock' ORDER BY name",
      [_userId],
    );

    final today = DateTime.now().toIso8601String().substring(0, 10);
    final effectiveEnd =
        (endDate != null && endDate.compareTo(today) <= 0) ? endDate : today;
    final txnRows = await db.query(
      'SELECT transaction_type, amount, account_id FROM transactions WHERE user_id = ? AND is_deleted = 0 AND date <= ?',
      [_userId, effectiveEnd],
    );
    final txnByAccount = <String, List<Map<String, Object?>>>{};
    for (final t in txnRows) {
      final acctId = t['account_id'] as String?;
      if (acctId == null) continue;
      (txnByAccount[acctId] ??= []).add(t);
    }

    final results = <Map<String, dynamic>>[];
    for (final acctRow in acctRows) {
      final startingAmount = await _decryptAmount(acctRow['starting_amount']);

      Decimal balance = startingAmount;
      for (final txn in txnByAccount[acctRow['id']] ?? const <Map<String, Object?>>[]) {
        final amount = await _decryptAmount(txn['amount']);
        final type = txn['transaction_type'] as String;
        if (type == 'income') {
          balance += amount;
        } else if (type == 'expense') {
          balance -= amount;
        }
      }

      final acctCurrency = (acctRow['currency'] as String?) ?? 'EUR';

      Decimal convertedBalance;
      if (acctCurrency == targetCurrency) {
        convertedBalance = balance;
      } else {
        final rate = await getExchangeRate(acctCurrency, targetCurrency);
        convertedBalance = balance * Decimal.parse((rate ?? 1.0).toString());
      }

      results.add({
        'name': await _decryptValue(acctRow['name']),
        'color': acctRow['color'],
        'type': acctRow['type'],
        'value': convertedBalance.toDouble(),
        'nativeValue': balance.toDouble(),
        'currency': acctCurrency,
      });
    }
    results.sort((a, b) => (a['name'] as String)
        .toLowerCase()
        .compareTo((b['name'] as String).toLowerCase()));
    return results;
  }

  Future<Map<String, Map<String, Map<String, double>>>> getDescriptionMonthlyData(
      String startDate, String endDate) async {
    final db = await database;
    final rows = await db.query('''
      SELECT t.amount, t.transaction_type, t.date,
             d.name as description_name
      FROM transactions t
      LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0
      WHERE t.date >= ? AND t.date <= ? AND t.user_id = ? AND t.is_deleted = 0
    ''', [startDate, endDate, _userId]);

    final result = <String, Map<String, Map<String, double>>>{};
    for (final row in rows) {
      final desc = await _decryptValue(row['description_name']) ?? 'uncategorized';
      final month = (row['date'] as String).substring(0, 7);
      final type = row['transaction_type'] as String;
      final total = await _decryptAmount(row['amount']);

      if (_isTransferDescription(desc)) continue;

      result.putIfAbsent(desc, () => {});
      result[desc]!.putIfAbsent(month, () => {'income': 0.0, 'expense': 0.0, 'total': 0.0});

      if (type == 'income') {
        result[desc]![month]!['income'] = result[desc]![month]!['income']! + total.toDouble();
      } else if (type == 'expense') {
        result[desc]![month]!['expense'] = result[desc]![month]!['expense']! + total.toDouble();
      }
      result[desc]![month]!['total'] = result[desc]![month]!['total']! + total.toDouble();
    }
    return result;
  }

  Future<List<Map<String, dynamic>>> getTopDescriptions({
    String transactionType = 'expense',
    int numMonths = 6,
    int limit = 5,
    int minCount = 1,
  }) async {
    final db = await database;
    final now = DateTime.now();
    final startDate = DateTime(now.year, now.month - numMonths + 1, 1).toIso8601String().substring(0, 10);
    final endDate = now.toIso8601String().substring(0, 10);

    final rows = await db.query('''
      SELECT t.amount, d.name as description_name
      FROM transactions t
      LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0
      WHERE t.transaction_type = ? AND t.date >= ? AND t.date <= ? AND t.user_id = ? AND t.is_deleted = 0
    ''', [transactionType, startDate, endDate, _userId]);

    final byDesc = <String, Map<String, dynamic>>{};
    for (final row in rows) {
      final desc = await _decryptValue(row['description_name']) ?? 'Uncategorized';
      if (_isTransferDescription(desc)) continue;
      final amount = await _decryptAmount(row['amount']);

      if (!byDesc.containsKey(desc)) {
        byDesc[desc] = {'total': Decimal.zero, 'count': 0};
      }
      byDesc[desc]!['total'] = (byDesc[desc]!['total'] as Decimal) + amount;
      byDesc[desc]!['count'] = (byDesc[desc]!['count'] as int) + 1;
    }

    final sorted = byDesc.entries.toList()
      ..sort((a, b) => (b.value['total'] as Decimal).compareTo(a.value['total'] as Decimal));

    final results = <Map<String, dynamic>>[];
    for (final entry in sorted) {
      if ((entry.value['count'] as int) >= minCount) {
        results.add({'description': entry.key, 'total': (entry.value['total'] as Decimal).toDouble(), 'count': entry.value['count']});
        if (limit > 0 && results.length >= limit) break;
      }
    }
    return results;
  }

  bool _isTransferDescription(String? description) {
    final desc = (description ?? '').trim().toLowerCase();
    const prefixes = ['transfer to ', 'transfer from '];
    return prefixes.any((p) => desc.startsWith(p));
  }

  /// Stock sale rows are stored as `Stock sale: SYMBOL`; the tag drill-down is
  /// already under the `Stock sale` tag, so only the symbol belongs there.
  static String _detailDescriptionLabel(String? description, bool isHidden) {
    if (description == null) return 'Uncategorized';
    const prefix = 'Stock sale:';
    if (isHidden && description.startsWith(prefix)) {
      final symbol = description.substring(prefix.length).trim();
      if (symbol.isNotEmpty) return symbol;
    }
    return description;
  }

  Future<List<Map<String, dynamic>>> getTopTags({
    String transactionType = 'expense',
    int numMonths = 6,
    int limit = 5,
    int minCount = 1,
  }) async {
    final db = await database;
    final now = DateTime.now();
    final startDate = DateTime(now.year, now.month - numMonths + 1, 1).toIso8601String().substring(0, 10);
    final endDate = now.toIso8601String().substring(0, 10);

    final rows = await db.query('''
      SELECT t.amount, tg.name as tag_name, d.name as description_name
      FROM transactions t
      LEFT JOIN tags tg ON t.tag_id = tg.id AND tg.is_deleted = 0
      LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0
      WHERE t.transaction_type = ? AND t.date >= ? AND t.date <= ? AND t.user_id = ?
        AND t.tag_id IS NOT NULL AND t.is_deleted = 0
    ''', [transactionType, startDate, endDate, _userId]);

    final byTag = <String, Map<String, dynamic>>{};
    for (final row in rows) {
      final desc = await _decryptValue(row['description_name']);
      if (_isTransferDescription(desc)) continue;
      final tag = row['tag_name'] as String? ?? Translator.t('tag_untagged');
      final amount = await _decryptAmount(row['amount']);

      if (!byTag.containsKey(tag)) {
        byTag[tag] = {'total': Decimal.zero, 'count': 0};
      }
      byTag[tag]!['total'] = (byTag[tag]!['total'] as Decimal) + amount;
      byTag[tag]!['count'] = (byTag[tag]!['count'] as int) + 1;
    }

    final sorted = byTag.entries.toList()
      ..sort((a, b) => (b.value['total'] as Decimal).compareTo(a.value['total'] as Decimal));

    final results = <Map<String, dynamic>>[];
    for (final entry in sorted) {
      if ((entry.value['count'] as int) >= minCount) {
        results.add({'tag': entry.key, 'total': (entry.value['total'] as Decimal).toDouble(), 'count': entry.value['count']});
        if (limit > 0 && results.length >= limit) break;
      }
    }
    return results;
  }

  Future<Map<String, Map<String, Map<String, double>>>> getTagMonthlyData(
      String startDate, String endDate) async {
    final db = await database;
    final rows = await db.query('''
      SELECT t.amount, t.transaction_type, t.date,
             tg.name as tag_name, d.name as description_name
      FROM transactions t
      LEFT JOIN tags tg ON t.tag_id = tg.id AND tg.is_deleted = 0
      LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0
      WHERE t.date >= ? AND t.date <= ? AND t.user_id = ? AND t.is_deleted = 0
        AND t.tag_id IS NOT NULL AND t.transaction_type != 'transfer'
    ''', [startDate, endDate, _userId]);

    final result = <String, Map<String, Map<String, double>>>{};
    for (final row in rows) {
      final desc = await _decryptValue(row['description_name']);
      if (_isTransferDescription(desc)) continue;
      final tag = row['tag_name'] as String? ?? Translator.t('tag_untagged');
      final month = (row['date'] as String).substring(0, 7);
      final type = row['transaction_type'] as String;
      final total = await _decryptAmount(row['amount']);

      result.putIfAbsent(tag, () => {});
      result[tag]!.putIfAbsent(month, () => {'income': 0.0, 'expense': 0.0, 'total': 0.0});

      if (type == 'income') {
        result[tag]![month]!['income'] = result[tag]![month]!['income']! + total.toDouble();
      } else if (type == 'expense') {
        result[tag]![month]!['expense'] = result[tag]![month]!['expense']! + total.toDouble();
      }
      result[tag]![month]!['total'] = result[tag]![month]!['total']! + total.toDouble();
    }
    return result;
  }

  // ==================== DASHBOARD DATA ====================

  Future<List<Map<String, dynamic>>> getCashFlowData({int months = 6, String targetCurrency = 'EUR'}) async {
    final db = await database;
    final now = DateTime.now();
    final startDate = DateTime(now.year, now.month - months + 1, 1)
        .toIso8601String()
        .substring(0, 10);
    final today = now.toIso8601String().substring(0, 10);
    // Future months extend the chart as a forecast continuation, capped at
    // 6 months beyond the current month so a far-future entry cannot stretch
    // the chart. The custom-range variant stays bounded by design.
    var endDate = today;
    final latestResult = await db.query(
      'SELECT MAX(date) as latest FROM transactions WHERE user_id = ? AND is_deleted = 0 AND date > ?',
      [_userId, today],
    );
    final latestFuture = latestResult.first['latest'] as String?;
    if (latestFuture != null) {
      final lf = DateTime.parse(latestFuture);
      var lfMonth = DateTime(lf.year, lf.month, 1);
      final maxFutureMonth = DateTime(now.year, now.month + 6, 1);
      if (lfMonth.isAfter(maxFutureMonth)) lfMonth = maxFutureMonth;
      // End on the last day of that month so same-month future
      // transactions are included too, not just future months.
      final candidate = DateTime(lfMonth.year, lfMonth.month + 1, 0)
          .toIso8601String()
          .substring(0, 10);
      if (candidate.compareTo(endDate) > 0) endDate = candidate;
    }
    return _getCashFlowData(
        startDate: startDate, endDate: endDate, targetCurrency: targetCurrency);
  }

  Future<List<Map<String, dynamic>>> getCashFlowDataForRange(
      {required String startDate,
      required String endDate,
      String targetCurrency = 'EUR'}) async {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final clampedEnd = endDate.compareTo(today) > 0 ? today : endDate;
    if (startDate.compareTo(clampedEnd) > 0) return [];
    return _getCashFlowData(
        startDate: startDate,
        endDate: clampedEnd,
        targetCurrency: targetCurrency);
  }

  Future<List<Map<String, dynamic>>> _getCashFlowData(
      {required String startDate,
      required String endDate,
      required String targetCurrency}) async {
    final db = await database;
    final now = DateTime.now();
    final currentMonthKey =
        '${now.year}-${now.month.toString().padLeft(2, '0')}';
    final todayStr = now.toIso8601String().substring(0, 10);
    final rows = await db.query(
      'SELECT t.amount, t.transaction_type, t.date, '
      'd.name as description_name, '
      'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency '
      'FROM transactions t '
      'LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
      'LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0 '
      'WHERE t.date >= ? AND t.date <= ? AND t.user_id = ? AND t.is_deleted = 0',
      [startDate, endDate, _userId],
    );

    final monthMap = <String, Map<String, Decimal>>{};
    final futureMap = <String, Map<String, Decimal>>{};
    for (final r in rows) {
      final desc = await _decryptValue(r['description_name']);
      if (desc != null && _isTransferDescription(desc)) continue;

      final dateStr = r['date'] as String;
      final monthKey = dateStr.substring(0, 7);
      final type = r['transaction_type'] as String;
      final amount = await _decryptAmount(r['amount']);
      final txnCurrency = (r['currency'] as String?) ?? 'EUR';

      Decimal convertedAmount;
      if (txnCurrency == targetCurrency) {
        convertedAmount = amount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        convertedAmount = amount * Decimal.parse((rate ?? 1.0).toString());
      }

      monthMap.putIfAbsent(monthKey, () => {});
      monthMap[monthKey]![type] = (monthMap[monthKey]![type] ?? Decimal.zero) + convertedAmount;
      if (dateStr.compareTo(todayStr) > 0) {
        futureMap.putIfAbsent(monthKey, () => {});
        futureMap[monthKey]![type] =
            (futureMap[monthKey]![type] ?? Decimal.zero) + convertedAmount;
      }
    }

    final results = <Map<String, dynamic>>[];
    for (final entry in monthMap.entries) {
      for (final typeEntry in entry.value.entries) {
        results.add({
          'month': entry.key,
          'type': typeEntry.key,
          'amount': typeEntry.value.toDouble(),
          'futureAmount':
              (futureMap[entry.key]?[typeEntry.key] ?? Decimal.zero).toDouble(),
          'isFuture': entry.key.compareTo(currentMonthKey) > 0,
        });
      }
    }
    return results;
  }

  Future<String?> getFirstTransactionDate() async {
    final db = await database;
    final result = await db.query(
      'SELECT MIN(date) as earliest FROM transactions WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    return result.first['earliest'] as String?;
  }

  Future<List<Map<String, dynamic>>> getAssetsHistory({
    int months = 6,
    String targetCurrency = 'EUR',
    String granularity = 'monthly',
  }) async {
    final db = await database;
    final now = DateTime.now();

    final earliestDate = await getFirstTransactionDate();

    int effectiveMonths = months;
    if (earliestDate != null) {
      final earliest = DateTime.parse(earliestDate);
      final earliestMonth = DateTime(earliest.year, earliest.month, 1);
      final requestedStart = DateTime(now.year, now.month - months + 1, 1);
      if (earliestMonth.isAfter(requestedStart)) {
        final diff = (now.year - earliestMonth.year) * 12 + (now.month - earliestMonth.month) + 1;
        effectiveMonths = diff.clamp(1, months);
      }
    }

    final windowStart = DateTime(now.year, now.month - effectiveMonths + 1, 1)
        .toIso8601String()
        .substring(0, 10);
    final (startingTotal, accountDeletions) =
        await _accountStartingParts(windowStart, targetCurrency);

    final today = now.toIso8601String().substring(0, 10);
    final currentMonthStart = DateTime(now.year, now.month, 1);
    // Future transactions extend the series as a forecast continuation.
    // The extension is capped at 12 months beyond the current month so a
    // far-future typo cannot stretch the chart.
    DateTime lastBucketMonth = currentMonthStart;
    String? latestFuture;
    if (granularity == 'daily') {
      final latestResult = await db.query(
        'SELECT MAX(date) as latest FROM transactions WHERE user_id = ? AND is_deleted = 0 AND date > ?',
        [_userId, today],
      );
      latestFuture = latestResult.first['latest'] as String?;
    } else {
      final firstNextMonth = DateTime(now.year, now.month + 1, 1)
          .toIso8601String()
          .substring(0, 10);
      final latestResult = await db.query(
        'SELECT MAX(date) as latest FROM transactions WHERE user_id = ? AND is_deleted = 0 AND date >= ?',
        [_userId, firstNextMonth],
      );
      latestFuture = latestResult.first['latest'] as String?;
      if (latestFuture != null) {
        final lf = DateTime.parse(latestFuture);
        var lfMonth = DateTime(lf.year, lf.month, 1);
        final maxBucketMonth = DateTime(now.year, now.month + 12, 1);
        if (lfMonth.isAfter(maxBucketMonth)) lfMonth = maxBucketMonth;
        if (lfMonth.isAfter(lastBucketMonth)) lastBucketMonth = lfMonth;
      }
    }
    final queryUpperBound = DateTime(
            lastBucketMonth.year, lastBucketMonth.month + 1, 1)
        .toIso8601String()
        .substring(0, 10);
    final txnRows = await db.query(
      'SELECT t.amount, t.transaction_type, t.date, '
      'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency '
      'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
      'WHERE t.date < ? AND t.user_id = ? AND t.is_deleted = 0 '
      "AND (t.account_id IS NULL OR t.account_id NOT IN "
      "(SELECT id FROM accounts WHERE type = 'stock'))",
      [queryUpperBound, _userId],
    );

    final contributions = <(String, Decimal)>[];
    for (final row in txnRows) {
      final amount = await _decryptAmount(row['amount']);
      final type = row['transaction_type'] as String;
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';
      final signedAmount = type == 'income' ? amount : (type == 'expense' ? -amount : Decimal.zero);
      if (signedAmount == Decimal.zero) continue;

      Decimal converted;
      if (txnCurrency == targetCurrency) {
        converted = signedAmount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        converted = signedAmount * Decimal.parse((rate ?? 1.0).toString());
      }
      contributions.add((row['date'] as String, converted));
    }
    contributions.sort((a, b) => a.$1.compareTo(b.$1));
    contributions.addAll(accountDeletions);
    contributions.sort((a, b) => a.$1.compareTo(b.$1));

    if (granularity == 'daily') {
      DateTime? extendThrough;
      if (latestFuture != null) {
        final lfDay = DateTime.parse(latestFuture);
        final capDay =
            DateTime(now.year, now.month, now.day).add(const Duration(days: 90));
        extendThrough = lfDay.isAfter(capDay) ? capDay : lfDay;
      }
      return _buildDailyAssetsHistory(
          now, effectiveMonths, startingTotal, contributions,
          extendThrough: extendThrough);
    }

    final monthStarts = <DateTime>[];
    for (int i = effectiveMonths; i >= 1; i--) {
      monthStarts.add(DateTime(now.year, now.month - i + 1, 1));
    }
    var futureMonth = DateTime(now.year, now.month + 1, 1);
    while (!futureMonth.isAfter(lastBucketMonth)) {
      monthStarts.add(futureMonth);
      futureMonth = DateTime(futureMonth.year, futureMonth.month + 1, 1);
    }

    final results = <Map<String, dynamic>>[];
    Decimal cumulative = startingTotal;
    int idx = 0;
    for (int m = 0; m < monthStarts.length; m++) {
      final month = monthStarts[m];
      final endDate = DateTime(month.year, month.month + 1, 1)
          .toIso8601String()
          .substring(0, 10);
      while (idx < contributions.length &&
          contributions[idx].$1.compareTo(endDate) < 0) {
        cumulative += contributions[idx].$2;
        idx++;
      }
      results.add({
        'month': month,
        'label': _getMonthLabel(month.month),
        'value': cumulative.toDouble(),
        'isFuture': month.isAfter(currentMonthStart),
      });
    }

    return results;
  }

  Future<List<Map<String, dynamic>>> getAssetsHistoryForRange({
    required String startDate,
    required String endDate,
    String targetCurrency = 'EUR',
    String granularity = 'monthly',
  }) async {
    final db = await database;
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final clampedEnd = endDate.compareTo(today) > 0 ? today : endDate;
    if (startDate.compareTo(clampedEnd) > 0) return [];

    final (startingTotal, accountDeletions) =
        await _accountStartingParts(startDate, targetCurrency);

    final txnRows = await db.query(
      'SELECT t.amount, t.transaction_type, t.date, '
      'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency '
      'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
      'WHERE t.date <= ? AND t.user_id = ? AND t.is_deleted = 0 '
      "AND (t.account_id IS NULL OR t.account_id NOT IN "
      "(SELECT id FROM accounts WHERE type = 'stock'))",
      [clampedEnd, _userId],
    );

    final contributions = List<(String, Decimal)>.from(accountDeletions);
    Decimal base = startingTotal;
    for (final row in txnRows) {
      final amount = await _decryptAmount(row['amount']);
      final type = row['transaction_type'] as String;
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';
      final signedAmount = type == 'income' ? amount : (type == 'expense' ? -amount : Decimal.zero);
      if (signedAmount == Decimal.zero) continue;

      Decimal converted;
      if (txnCurrency == targetCurrency) {
        converted = signedAmount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        converted = signedAmount * Decimal.parse((rate ?? 1.0).toString());
      }
      final date = row['date'] as String;
      if (date.compareTo(startDate) < 0) {
        base += converted;
      } else {
        contributions.add((date, converted));
      }
    }
    contributions.sort((a, b) => a.$1.compareTo(b.$1));

    if (granularity == 'daily') {
      return _buildRangedDailyAssetsHistory(
          startDate, clampedEnd, base, contributions);
    }
    return _buildRangedMonthlyAssetsHistory(
        startDate, clampedEnd, base, contributions);
  }

  List<Map<String, dynamic>> _buildRangedMonthlyAssetsHistory(
      String startDate, String endDate, Decimal base,
      List<(String, Decimal)> contributions) {
    final start = DateTime.parse(startDate);
    var month = DateTime(start.year, start.month, 1);
    final end = DateTime.parse(endDate);
    final lastMonth = DateTime(end.year, end.month, 1);

    final results = <Map<String, dynamic>>[];
    Decimal cumulative = base;
    int idx = 0;
    while (!month.isAfter(lastMonth)) {
      final bucketEnd = DateTime(month.year, month.month + 1, 1)
          .toIso8601String()
          .substring(0, 10);
      while (idx < contributions.length &&
          contributions[idx].$1.compareTo(bucketEnd) < 0) {
        cumulative += contributions[idx].$2;
        idx++;
      }
      results.add({
        'month': month,
        'label': _getMonthLabel(month.month),
        'value': cumulative.toDouble(),
        'isFuture': false,
      });
      month = DateTime(month.year, month.month + 1, 1);
    }
    return results;
  }

  List<Map<String, dynamic>> _buildRangedDailyAssetsHistory(
      String startDate, String endDate, Decimal base,
      List<(String, Decimal)> contributions) {
    var day = DateTime.parse(startDate);
    final lastDay = DateTime.parse(endDate);

    final results = <Map<String, dynamic>>[];
    Decimal cumulative = base;
    int idx = 0;
    while (!day.isAfter(lastDay)) {
      final nextDay = DateTime(day.year, day.month, day.day + 1);
      final nextDayIso = nextDay.toIso8601String().substring(0, 10);
      while (idx < contributions.length &&
          contributions[idx].$1.compareTo(nextDayIso) < 0) {
        cumulative += contributions[idx].$2;
        idx++;
      }
      results.add({
        'date': day.toIso8601String().substring(0, 10),
        'label': day.day == 1 ? _getMonthLabel(day.month) : '',
        'tooltipLabel': '${day.day} ${_getMonthLabel(day.month)}',
        'value': cumulative.toDouble(),
        'isFuture': false,
      });
      day = nextDay;
    }
    return results;
  }

  List<Map<String, dynamic>> _buildDailyAssetsHistory(
      DateTime now, int effectiveMonths, Decimal startingTotal,
      List<(String, Decimal)> contributions,
      {DateTime? extendThrough}) {
    final startDate = DateTime(now.year, now.month - effectiveMonths + 1, 1);
    final todayDate = DateTime(now.year, now.month, now.day);
    final lastDay = (extendThrough != null && extendThrough.isAfter(todayDate))
        ? extendThrough
        : todayDate;

    final results = <Map<String, dynamic>>[];
    Decimal cumulative = startingTotal;
    int idx = 0;
    var day = startDate;
    while (!day.isAfter(lastDay)) {
      final nextDay = DateTime(day.year, day.month, day.day + 1);
      final nextDayIso = nextDay.toIso8601String().substring(0, 10);
      while (idx < contributions.length &&
          contributions[idx].$1.compareTo(nextDayIso) < 0) {
        cumulative += contributions[idx].$2;
        idx++;
      }
      results.add({
        'date': day.toIso8601String().substring(0, 10),
        'label': day.day == 1 ? _getMonthLabel(day.month) : '',
        'tooltipLabel': '${day.day} ${_getMonthLabel(day.month)}',
        'value': cumulative.toDouble(),
        'isFuture': day.isAfter(todayDate),
      });
      day = nextDay;
    }
    return results;
  }

  String _getMonthLabel(int month) {
    const keys = ['month_jan_abbr', 'month_feb_abbr', 'month_mar_abbr', 'month_apr_abbr',
                  'month_may_abbr', 'month_jun_abbr', 'month_jul_abbr', 'month_aug_abbr',
                  'month_sep_abbr', 'month_oct_abbr', 'month_nov_abbr', 'month_dec_abbr'];
    return Translator.t(keys[(month - 1).clamp(0, 11)]);
  }

  Future<Map<String, Decimal>> getCurrentMonthDistribution({
    required String transactionType,
    String targetCurrency = 'EUR',
  }) async {
    final now = DateTime.now();
    final startDate = DateTime(now.year, now.month, 1)
        .toIso8601String()
        .substring(0, 10);
    final endDate = now.toIso8601String().substring(0, 10);
    return _getDistribution(
        transactionType: transactionType,
        startDate: startDate,
        endDate: endDate,
        targetCurrency: targetCurrency);
  }

  Future<Map<String, Decimal>> getRollingMonthDistribution({
    required String transactionType,
    int days = 30,
    String targetCurrency = 'EUR',
  }) async {
    final now = DateTime.now();
    final endDate = now.toIso8601String().substring(0, 10);
    final startDate = now.subtract(Duration(days: days)).toIso8601String().substring(0, 10);
    return _getDistribution(
        transactionType: transactionType,
        startDate: startDate,
        endDate: endDate,
        targetCurrency: targetCurrency);
  }

  Future<Map<String, Decimal>> getDistributionForRange({
    required String transactionType,
    required String startDate,
    required String endDate,
    String targetCurrency = 'EUR',
  }) async {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final clampedEnd = endDate.compareTo(today) > 0 ? today : endDate;
    if (startDate.compareTo(clampedEnd) > 0) return {};
    return _getDistribution(
        transactionType: transactionType,
        startDate: startDate,
        endDate: clampedEnd,
        targetCurrency: targetCurrency);
  }

  Future<Map<String, Decimal>> _getDistribution({
    required String transactionType,
    required String startDate,
    required String endDate,
    required String targetCurrency,
  }) async {
    final db = await database;

    final rows = await db.query(
      'SELECT t.amount, t.currency, d.name as description_name '
      'FROM transactions t LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0 '
      'WHERE t.transaction_type = ? AND t.date >= ? AND t.date <= ? AND t.user_id = ? AND t.is_deleted = 0',
      [transactionType, startDate, endDate, _userId],
    );

    final result = <String, Decimal>{};
    for (final row in rows) {
      final category = await _decryptValue(row['description_name']) ?? 'Uncategorized';
      if (_isTransferDescription(category)) continue;
      final rawAmount = await _decryptAmount(row['amount']);
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';

      Decimal convertedAmount;
      if (txnCurrency == targetCurrency) {
        convertedAmount = rawAmount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        convertedAmount = rawAmount * Decimal.parse((rate ?? 1.0).toString());
      }

      result[category] = (result[category] ?? Decimal.zero) + convertedAmount;
    }
    return result;
  }

  Future<Map<String, Decimal>> getCurrentMonthTagDistribution({
    required String transactionType,
    String targetCurrency = 'EUR',
  }) async {
    final now = DateTime.now();
    final startDate = DateTime(now.year, now.month, 1)
        .toIso8601String()
        .substring(0, 10);
    final endDate = now.toIso8601String().substring(0, 10);
    return _getTagDistribution(
        transactionType: transactionType,
        startDate: startDate,
        endDate: endDate,
        targetCurrency: targetCurrency);
  }

  Future<Map<String, Decimal>> getRollingMonthTagDistribution({
    required String transactionType,
    int days = 30,
    String targetCurrency = 'EUR',
  }) async {
    final now = DateTime.now();
    final endDate = now.toIso8601String().substring(0, 10);
    final startDate = now.subtract(Duration(days: days)).toIso8601String().substring(0, 10);
    return _getTagDistribution(
        transactionType: transactionType,
        startDate: startDate,
        endDate: endDate,
        targetCurrency: targetCurrency);
  }

  Future<Map<String, Decimal>> getTagDistributionForRange({
    required String transactionType,
    required String startDate,
    required String endDate,
    String targetCurrency = 'EUR',
  }) async {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final clampedEnd = endDate.compareTo(today) > 0 ? today : endDate;
    if (startDate.compareTo(clampedEnd) > 0) return {};
    return _getTagDistribution(
        transactionType: transactionType,
        startDate: startDate,
        endDate: clampedEnd,
        targetCurrency: targetCurrency);
  }

  Future<Map<String, Decimal>> _getTagDistribution({
    required String transactionType,
    required String startDate,
    required String endDate,
    required String targetCurrency,
  }) async {
    final db = await database;

    final rows = await db.query(
      'SELECT t.amount, t.currency, tg.name as tag_name, d.name as description_name '
      'FROM transactions t LEFT JOIN tags tg ON t.tag_id = tg.id AND tg.is_deleted = 0 '
      'LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0 '
      'WHERE t.transaction_type = ? AND t.date >= ? AND t.date <= ? AND t.user_id = ? AND t.is_deleted = 0',
      [transactionType, startDate, endDate, _userId],
    );

    final result = <String, Decimal>{};
    for (final row in rows) {
      final desc = await _decryptValue(row['description_name']);
      if (_isTransferDescription(desc)) continue;
      final tag = row['tag_name'] as String? ?? Translator.t('tag_untagged');
      final rawAmount = await _decryptAmount(row['amount']);
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';

      Decimal convertedAmount;
      if (txnCurrency == targetCurrency) {
        convertedAmount = rawAmount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        convertedAmount = rawAmount * Decimal.parse((rate ?? 1.0).toString());
      }

      result[tag] = (result[tag] ?? Decimal.zero) + convertedAmount;
    }
    return result;
  }

  Future<Map<String, Decimal>> getTagDescriptionBreakdown({
    required String transactionType,
    required String tag,
    required String startDate,
    required String endDate,
    String targetCurrency = 'EUR',
  }) async {
    final db = await database;
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final clampedEnd = endDate.compareTo(today) > 0 ? today : endDate;
    if (startDate.compareTo(clampedEnd) > 0) return {};

    final rows = await db.query(
      'SELECT t.amount, t.currency, t.is_hidden, tg.name as tag_name, d.name as description_name '
      'FROM transactions t LEFT JOIN tags tg ON t.tag_id = tg.id AND tg.is_deleted = 0 '
      'LEFT JOIN descriptions d ON t.description_id = d.id AND d.is_deleted = 0 '
      'WHERE t.transaction_type = ? AND t.date >= ? AND t.date <= ? AND t.user_id = ? AND t.is_deleted = 0',
      [transactionType, startDate, clampedEnd, _userId],
    );

    final result = <String, Decimal>{};
    for (final row in rows) {
      final desc = await _decryptValue(row['description_name']);
      if (_isTransferDescription(desc)) continue;
      final rowTag = row['tag_name'] as String? ?? Translator.t('tag_untagged');
      if (rowTag != tag) continue;
      final category = _detailDescriptionLabel(
        desc,
        (row['is_hidden'] as int? ?? 0) != 0,
      );
      final rawAmount = await _decryptAmount(row['amount']);
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';

      Decimal convertedAmount;
      if (txnCurrency == targetCurrency) {
        convertedAmount = rawAmount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        convertedAmount = rawAmount * Decimal.parse((rate ?? 1.0).toString());
      }

      result[category] = (result[category] ?? Decimal.zero) + convertedAmount;
    }
    return result;
  }

  Future<Map<String, Decimal>> getCurrentMonthTagDescriptionBreakdown({
    required String transactionType,
    required String tag,
    String targetCurrency = 'EUR',
  }) async {
    final now = DateTime.now();
    final startDate = DateTime(now.year, now.month, 1)
        .toIso8601String()
        .substring(0, 10);
    final endDate = now.toIso8601String().substring(0, 10);
    return getTagDescriptionBreakdown(
      transactionType: transactionType,
      tag: tag,
      startDate: startDate,
      endDate: endDate,
      targetCurrency: targetCurrency,
    );
  }

  Future<Map<String, Decimal>> getRollingMonthTagDescriptionBreakdown({
    required String transactionType,
    required String tag,
    int days = 30,
    String targetCurrency = 'EUR',
  }) async {
    final now = DateTime.now();
    final endDate = now.toIso8601String().substring(0, 10);
    final startDate = now.subtract(Duration(days: days)).toIso8601String().substring(0, 10);
    return getTagDescriptionBreakdown(
      transactionType: transactionType,
      tag: tag,
      startDate: startDate,
      endDate: endDate,
      targetCurrency: targetCurrency,
    );
  }

  Map<String, String>? _tagColorsCache;
  String? _tagColorsCacheUser;

  Future<Map<String, String>> getTagColors() async {
    if (_userId == null) return {};
    if (_tagColorsCache != null && _tagColorsCacheUser == _userId) {
      return _tagColorsCache!;
    }
    final db = await database;
    final rows = await db.query(
      'SELECT name, color FROM tags WHERE user_id = ? AND is_deleted = 0',
      [_userId],
    );
    _tagColorsCache = {
      for (final r in rows)
        (r['name'] as String): (r['color'] as String? ?? '#1976D2'),
    };
    _tagColorsCacheUser = _userId;
    return _tagColorsCache!;
  }

  void _invalidateTagColorsCache() {
    _tagColorsCache = null;
    _tagColorsCacheUser = null;
  }

  // ==================== GOALS ====================

  Future<List<BudgetGoal>> getGoals() async {
    if (_userId == null) return [];
    final db = await database;
    final rows = await db.query(
      'SELECT * FROM goals WHERE user_id = ? AND is_deleted = 0 ORDER BY created_at ASC, id ASC',
      [_userId],
    );
    final goals = <BudgetGoal>[];
    for (final r in rows) {
      goals.add(BudgetGoal(
        id: r['id'] as String?,
        userId: r['user_id'] as String,
        kind: r['kind'] as String? ?? BudgetGoal.kindTotalAssets,
        name: await _decryptValue(r['name']),
        accountId: r['account_id'] as String?,
        tagId: r['tag_id'] as String?,
        transactionType: r['transaction_type'] as String? ?? '',
        targetAmount: await _decryptAmount(r['target_amount']),
        savedAmount: await _decryptAmount(r['saved_amount']),
        currency: r['currency'] as String? ?? 'EUR',
        period: r['period'] as String? ?? BudgetGoal.periodMonthly,
        deadline: r['deadline'] as String?,
        startDate: r['start_date'] as String?,
        createdAt: r['created_at'] as String?,
      ));
    }
    return goals;
  }

  Future<String?> createGoal({
    required String kind,
    String? name,
    String? accountId,
    String? tagId,
    String transactionType = '',
    required Decimal targetAmount,
    Decimal? savedAmount,
    String currency = 'EUR',
    String period = BudgetGoal.periodMonthly,
    String? deadline,
    String? startDate,
  }) async {
    if (_userId == null) return null;
    if (targetAmount <= Decimal.zero) return null;
    final db = await database;
    final id = _newId();
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final effectiveStart =
        period == BudgetGoal.periodCustom ? (startDate ?? today) : null;
    final effectiveDeadline =
        period == BudgetGoal.periodCustom ? deadline : null;
    await db.execute(
      'INSERT INTO goals (id, user_id, kind, name, account_id, tag_id, transaction_type, target_amount, saved_amount, currency, period, deadline, start_date) '
      'VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)',
      [
        id,
        _userId,
        kind,
        await _encrypt(name),
        accountId,
        tagId,
        transactionType,
        await _encrypt(targetAmount.toString()),
        await _encrypt((savedAmount ?? Decimal.zero).toString()),
        currency,
        period,
        effectiveDeadline,
        effectiveStart,
      ],
    );
    return id;
  }

  Future<bool> updateGoal(
    String goalId, {
    String? name,
    Decimal? targetAmount,
    Decimal? savedAmount,
    String? currency,
    String? period,
    String? deadline,
    String? startDate,
  }) async {
    if (_userId == null) return false;
    final db = await database;
    final existing = await db.query(
      'SELECT id FROM goals WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [goalId, _userId],
    );
    if (existing.isEmpty) return false;
    final updates = <String, dynamic>{};
    if (name != null) updates['name'] = await _encrypt(name);
    if (targetAmount != null) {
      if (targetAmount <= Decimal.zero) return false;
      updates['target_amount'] = await _encrypt(targetAmount.toString());
    }
    if (savedAmount != null) {
      if (savedAmount < Decimal.zero) return false;
      updates['saved_amount'] = await _encrypt(savedAmount.toString());
    }
    if (currency != null) updates['currency'] = currency;
    if (period != null) updates['period'] = period;
    if (deadline != null) {
      updates['deadline'] = deadline;
    }
    if (startDate != null) updates['start_date'] = startDate;
    // Switching back to monthly clears the custom deadline window.
    if (period == BudgetGoal.periodMonthly) {
      updates['deadline'] = null;
      updates['start_date'] = null;
    }
    if (updates.isEmpty) return false;
    var sql = 'UPDATE goals SET';
    final args = <Object?>[];
    var first = true;
    for (final entry in updates.entries) {
      if (!first) sql += ',';
      sql += ' ${entry.key} = ?';
      args.add(entry.value);
      first = false;
    }
    sql += ' WHERE id = ? AND user_id = ?';
    args.add(goalId);
    args.add(_userId);
    await db.execute(sql, args);
    return true;
  }

  Future<bool> deleteGoal(String goalId) async {
    if (_userId == null) return false;
    final db = await database;
    final existing = await db.query(
      'SELECT id FROM goals WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [goalId, _userId],
    );
    if (existing.isEmpty) return false;
    await db.execute(
      'DELETE FROM goals WHERE id = ? AND user_id = ?',
      [goalId, _userId],
    );
    return true;
  }

  /// Current value of [goal] expressed in the goal's currency.
  ///
  /// - total/account goals: point-in-time balance (all transactions with
  ///   `date <= today`).
  /// - sub-account goals: the manually earmarked [BudgetGoal.savedAmount].
  /// - tag goals: sum of matching tagged transactions over the goal window
  ///   (current calendar month for monthly goals, `startDate..deadline/today`
  ///   for custom goals).
  Future<Decimal> getGoalCurrentValue(BudgetGoal goal,
      {String? todayStr}) async {
    final today = todayStr ??
        DateTime.now().toIso8601String().substring(0, 10);
    final targetCurrency =
        goal.currency.isNotEmpty ? goal.currency : 'EUR';
    if (goal.isTotalAssets) {
      return getTotalPatrimony(targetCurrency: targetCurrency);
    }
    if (goal.isAccount) {
      if (goal.accountId == null) return Decimal.zero;
      return _getAccountBalanceAsOf(
        goal.accountId!,
        today,
        targetCurrency: targetCurrency,
      );
    }
    if (goal.isSubAccount) return goal.savedAmount;
    // Tag goal.
    final tagId = goal.tagId;
    if (tagId == null || tagId.isEmpty) return Decimal.zero;
    final type = goal.transactionType.isNotEmpty
        ? goal.transactionType
        : 'expense';
    late final String start;
    late final String end;
    if (goal.isCustom) {
      start = (goal.startDate != null && goal.startDate!.isNotEmpty)
          ? goal.startDate!
          : today;
      final dl = (goal.deadline != null && goal.deadline!.isNotEmpty)
          ? goal.deadline!
          : today;
      end = dl.compareTo(today) < 0 ? dl : today;
      if (start.compareTo(end) > 0) return Decimal.zero;
    } else {
      start = '${today.substring(0, 7)}-01';
      end = today;
    }
    final db = await database;
    final rows = await db.query(
      'SELECT amount, currency FROM transactions '
      'WHERE tag_id = ? AND transaction_type = ? AND user_id = ? '
      'AND is_deleted = 0 AND date >= ? AND date <= ?',
      [tagId, type, _userId, start, end],
    );
    Decimal total = Decimal.zero;
    for (final row in rows) {
      final amount = await _decryptAmount(row['amount']);
      final txnCurrency = (row['currency'] as String?) ?? 'EUR';
      if (txnCurrency == targetCurrency) {
        total += amount;
      } else {
        final rate = await getExchangeRate(txnCurrency, targetCurrency);
        total += amount * Decimal.parse((rate ?? 1.0).toString());
      }
    }
    return total;
  }

  /// Balance of a single account (starting amount + income/expense up to
  /// [today]), converted to [targetCurrency]. Returns zero when the account
  /// no longer exists.
  Future<Decimal> _getAccountBalanceAsOf(
    String accountId,
    String today, {
    String targetCurrency = 'EUR',
  }) async {
    final db = await database;
    final acctRows = await db.query(
      'SELECT starting_amount, currency FROM accounts WHERE id = ? AND user_id = ? AND is_deleted = 0',
      [accountId, _userId],
    );
    if (acctRows.isEmpty) return Decimal.zero;
    final acctCurrency = (acctRows.first['currency'] as String?) ?? 'EUR';
    Decimal balance = await _decryptAmount(acctRows.first['starting_amount']);
    final txnRows = await db.query(
      'SELECT amount, transaction_type, currency FROM transactions '
      'WHERE account_id = ? AND user_id = ? AND is_deleted = 0 AND date <= ?',
      [accountId, _userId, today],
    );
    for (final row in txnRows) {
      final amount = await _decryptAmount(row['amount']);
      final type = row['transaction_type'] as String;
      if (type == 'income') {
        balance += amount;
      } else if (type == 'expense') {
        balance -= amount;
      }
    }
    if (acctCurrency == targetCurrency) return balance;
    // Account balances are stored in the account's native currency, so the
    // transaction rows above are already native amounts; convert the total.
    final rate = await getExchangeRate(acctCurrency, targetCurrency);
    return balance * Decimal.parse((rate ?? 1.0).toString());
  }

  /// Amount still available to earmark in [accountId], expressed in
  /// [currency]: the account balance minus the saved amounts of its
  /// sub-account goals (optionally excluding [excludeGoalId], used when
  /// editing that goal). Never negative.
  Future<Decimal> getSubAccountAvailable(
    String accountId, {
    String currency = 'EUR',
    String? excludeGoalId,
  }) async {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final balance = await _getAccountBalanceAsOf(
      accountId,
      today,
      targetCurrency: currency,
    );
    final db = await database;
    final rows = await db.query(
      'SELECT id, saved_amount, currency FROM goals '
      'WHERE account_id = ? AND kind = ? AND user_id = ? AND is_deleted = 0'
      '${excludeGoalId != null ? ' AND id <> ?' : ''}',
      [
        accountId,
        BudgetGoal.kindSubAccount,
        _userId,
        ?excludeGoalId,
      ],
    );    Decimal allocated = Decimal.zero;
    for (final row in rows) {
      final saved = await _decryptAmount(row['saved_amount']);
      if (saved == Decimal.zero) continue;
      final goalCurrency = (row['currency'] as String?) ?? 'EUR';
      if (goalCurrency == currency) {
        allocated += saved;
      } else {
        final rate = await getExchangeRate(goalCurrency, currency);
        allocated += saved * Decimal.parse((rate ?? 1.0).toString());
      }
    }
    final available = balance - allocated;
    return available > Decimal.zero ? available : Decimal.zero;
  }

  /// Net upcoming (strictly future-dated) value of [goal] in the goal's
  /// currency, bounded by the goal's effective deadline (end of the month
  /// for monthly goals). Returns zero once the deadline has passed.
  ///
  /// For tag goals this is the signed sum of matching future transactions;
  /// for total/account goals it is the signed balance delta those future
  /// transactions would produce. It can be negative (more expenses coming
  /// than income); callers clamp it for display.
  Future<Decimal> getGoalUpcomingValue(BudgetGoal goal,
      {String? todayStr}) async {
    final today = todayStr ??
        DateTime.now().toIso8601String().substring(0, 10);
    final end = goal.effectiveDeadline(today);
    if (end.compareTo(today) <= 0) return Decimal.zero;
    // Sub-account goals are manual earmarks: no transactions feed them.
    if (goal.isSubAccount) return Decimal.zero;
    final targetCurrency =
        goal.currency.isNotEmpty ? goal.currency : 'EUR';
    final db = await database;

    Future<Decimal> convert(Decimal amount, String fromCurrency) async {
      if (amount == Decimal.zero) return Decimal.zero;
      if (fromCurrency == targetCurrency) return amount;
      final rate = await getExchangeRate(fromCurrency, targetCurrency);
      return amount * Decimal.parse((rate ?? 1.0).toString());
    }

    Decimal signedOf(String type, Decimal amount) {
      if (type == 'income') return amount;
      if (type == 'expense') return -amount;
      return Decimal.zero;
    }

    if (goal.isTotalAssets) {
      final rows = await db.query(
        'SELECT t.amount, t.transaction_type, '
        'COALESCE(NULLIF(a.currency, \'\'), \'EUR\') as currency '
        'FROM transactions t LEFT JOIN accounts a ON t.account_id = a.id AND a.is_deleted = 0 '
        'WHERE t.user_id = ? AND t.is_deleted = 0 AND t.date > ? AND t.date <= ?',
        [_userId, today, end],
      );
      Decimal total = Decimal.zero;
      for (final row in rows) {
        final amount = await _decryptAmount(row['amount']);
        final signed =
            signedOf(row['transaction_type'] as String, amount);
        total +=
            await convert(signed, (row['currency'] as String?) ?? 'EUR');
      }
      return total;
    }

    if (goal.isAccount) {
      if (goal.accountId == null) return Decimal.zero;
      final acctRows = await db.query(
        'SELECT currency FROM accounts WHERE id = ? AND user_id = ? AND is_deleted = 0',
        [goal.accountId, _userId],
      );
      if (acctRows.isEmpty) return Decimal.zero;
      final acctCurrency = (acctRows.first['currency'] as String?) ?? 'EUR';
      final txnRows = await db.query(
        'SELECT amount, transaction_type FROM transactions '
        'WHERE account_id = ? AND user_id = ? AND is_deleted = 0 AND date > ? AND date <= ?',
        [goal.accountId, _userId, today, end],
      );
      Decimal delta = Decimal.zero;
      for (final row in txnRows) {
        final amount = await _decryptAmount(row['amount']);
        delta += signedOf(row['transaction_type'] as String, amount);
      }
      return convert(delta, acctCurrency);
    }

    final tagId = goal.tagId;
    if (tagId == null || tagId.isEmpty) return Decimal.zero;
    final type = goal.transactionType.isNotEmpty
        ? goal.transactionType
        : 'expense';
    final rows = await db.query(
      'SELECT amount, currency FROM transactions '
      'WHERE tag_id = ? AND transaction_type = ? AND user_id = ? '
      'AND is_deleted = 0 AND date > ? AND date <= ?',
      [tagId, type, _userId, today, end],
    );
    Decimal total = Decimal.zero;
    for (final row in rows) {
      total += await convert(await _decryptAmount(row['amount']),
          (row['currency'] as String?) ?? 'EUR');
    }
    return total;
  }

  // ==================== SETTINGS ====================

  Future<String?> getSetting(String key, {String? defaultValue}) async {
    final cacheKey = '${_userId}_$key';
    if (_settingCache.containsKey(cacheKey)) return _settingCache[cacheKey];

    final db = await database;
    final result = await db.query(
      'SELECT value FROM settings WHERE "key" = ? AND user_id = ? AND is_deleted = 0',
      [key, _userId],
    );
    if (result.isNotEmpty) {
      final value = result.first['value'] as String?;
      _settingCache[cacheKey] = value;
      return value;
    }
    return defaultValue;
  }

  Future<String?> getThemeForUser(String username, {String? defaultValue}) async {
    final db = await database;
    final result = await db.query(
      'SELECT s.value FROM settings s JOIN users u ON u.id = s.user_id '
      'WHERE u.username = ? AND s."key" = ? AND s.is_deleted = 0 AND u.is_deleted = 0',
      [username, 'theme_mode'],
    );
    if (result.isNotEmpty) {
      return result.first['value'] as String?;
    }
    return defaultValue;
  }

  Future<void> setSetting(String key, String value) async {
    final db = await database;
    await db.execute(
      'INSERT OR REPLACE INTO settings (user_id, "key", value) VALUES (?, ?, ?)',
      [_userId, key, value],
    );
    _settingCache['${_userId}_$key'] = value;
  }

  Future<String?> getAppSetting(String key, {String? defaultValue}) async {
    if (_appSettingCache.containsKey(key)) return _appSettingCache[key];

    final db = await database;
    final result = await db.query(
      'SELECT value FROM settings WHERE "key" = ? AND user_id = ? AND is_deleted = 0',
      [key, globalSettingsUserId],
    );
    if (result.isNotEmpty) {
      final value = result.first['value'] as String?;
      _appSettingCache[key] = value;
      return value;
    }
    return defaultValue;
  }

  Future<void> setAppSetting(String key, String value) async {
    final db = await database;
    await db.execute(
      'INSERT OR REPLACE INTO settings (user_id, "key", value) VALUES (?, ?, ?)',
      [globalSettingsUserId, key, value],
    );
    _appSettingCache[key] = value;
  }

  // ==================== EXCHANGE RATES ====================

  Future<bool> fetchExchangeRates({String baseCurrency = 'EUR'}) async {
    if (!CurrencyService.isValid(baseCurrency)) baseCurrency = 'EUR';
    final url = 'https://open.er-api.com/v6/latest/$baseCurrency';
    try {
      final client = HttpClient();
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set('User-Agent', 'Peadra/2.0');
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      client.close();

      final data = json.decode(body) as Map<String, dynamic>;
      final apiRates = (data['rates'] as Map<String, dynamic>?) ?? {};

      final db = await database;
      final now = DateTime.now().toIso8601String();
      for (final entry in apiRates.entries) {
        if (CurrencyService.isValid(entry.key) && entry.key != baseCurrency) {
          await db.execute(
            'INSERT OR REPLACE INTO exchange_rates (from_currency, to_currency, rate, updated_at) VALUES (?1, ?2, ?3, ?4)',
            [baseCurrency, entry.key, (entry.value as num).toDouble(), now],
          );
        }
      }
      _exchangeRateCache.clear();
    _accountCurrencyCache.clear();
    _invalidateTagColorsCache();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<double?> getExchangeRate(String fromCurrency, String toCurrency) async {
    if (fromCurrency == toCurrency) return 1.0;
    if (!CurrencyService.isValid(fromCurrency) || !CurrencyService.isValid(toCurrency)) {
      return null;
    }
    final cacheKey = '$fromCurrency|$toCurrency';
    if (_exchangeRateCache.containsKey(cacheKey)) return _exchangeRateCache[cacheKey];
    final db = await database;

    double? rate;

    // Direct rate
    var result = await db.query(
      'SELECT rate FROM exchange_rates WHERE from_currency = ? AND to_currency = ? AND is_deleted = 0',
      [fromCurrency, toCurrency],
    );
    if (result.isNotEmpty) rate = (result.first['rate'] as num).toDouble();

    if (rate == null) {
      // Inverse
      result = await db.query(
        'SELECT rate FROM exchange_rates WHERE from_currency = ? AND to_currency = ? AND is_deleted = 0',
        [toCurrency, fromCurrency],
      );
      if (result.isNotEmpty) rate = 1.0 / (result.first['rate'] as num).toDouble();
    }

    if (rate == null && fromCurrency != 'EUR' && toCurrency != 'EUR') {
      // Via EUR. Guarded to pairs where neither side is EUR: EUR-based
      // pairs resolve via direct/inverse lookups above, and recursing
      // here with fromCurrency == 'EUR' would re-enter this same branch
      // forever on an empty rates table.
      final fromEur = await getExchangeRate('EUR', fromCurrency);
      final toEur = await getExchangeRate('EUR', toCurrency);
      if (fromEur != null && toEur != null) rate = toEur / fromEur;
    }

    _exchangeRateCache[cacheKey] = rate;
    return rate;
  }

  // ==================== ACCOUNT DELETION ====================

  Future<bool> deleteUserAccount(String password) async {
    if (_userId == null) return false;
    final db = await database;

    final rows = await db.query(
      'SELECT password_hash, password_salt FROM users WHERE id = ? AND is_deleted = 0',
      [_userId],
    );
    if (rows.isEmpty) return false;

    if (!await AuthService.verifyPassword(
      password,
      rows.first['password_hash'] as String,
      salt: rows.first['password_salt'] as String?,
    )) {
      return false;
    }

    await db.execute('DELETE FROM transactions WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM recurring_exceptions WHERE recurring_id IN (SELECT id FROM recurring_transactions WHERE user_id = ?)', [_userId]);
    await db.execute('DELETE FROM recurring_transactions WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM stock_sales WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM stock_lines WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM stock_cash_flows WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM accounts WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM descriptions WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM tags WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM goals WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM imported_files WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM settings WHERE user_id = ?', [_userId]);
    await db.execute('DELETE FROM users WHERE id = ?', [_userId]);
    _userId = null;
    _descriptionCache.clear();
    _exchangeRateCache.clear();
    _amountCache.clear();
    _accountCurrencyCache.clear();
    _invalidateTagColorsCache();
    return true;
  }

  // ==================== CRDT (SYNC) HELPERS ====================

  /// Generates a changeset of all rows modified after [since]. Used by the
  /// sync layer.
  Future<CrdtChangeset> getChangeset({String? since, Iterable<String>? onlyTables}) async {
    final crdt = await database;
    return crdt.getChangeset(
      onlyTables: onlyTables,
      modifiedAfter: since != null ? Hlc.parse(since) : null,
    );
  }

  /// Applies a remote changeset.
  Future<void> applyChangeset(CrdtChangeset changeset) async {
    final crdt = await database;
    await crdt.merge(parseCrdtChangeset(changeset));
    _descriptionCache.clear();
    _settingCache.clear();
    _appSettingCache.clear();
    _exchangeRateCache.clear();
    _accountCurrencyCache.clear();
    _invalidateTagColorsCache();
  }

  // ==================== CLOSE ====================

  Future<void> close() async {
    final db = await database;
    await db.close();
    _database = null;
  }

  // ==================== BACKUP ====================

  /// Number of most recent backups always kept.
  static const int rollingBackups = 3;

  Future<void> backup() async {
    final path = _dbPath;
    if (path == null) return;
    final dbFile = File(path);
    if (!dbFile.existsSync()) return;

    final timestamp = DateTime.now().toIso8601String().substring(0, 19).replaceAll(':', '-');
    final backupPath = join(dbFile.parent.path, 'peadra_$timestamp.db');
    await dbFile.copy(backupPath);

    _cleanupOldBackups(dbFile.parent.path);
  }

  /// Retention policy: keep the [rollingBackups] newest backups, plus two
  /// protected restore points (unless already covered):
  /// * the newest backup dated strictly before today ("yesterday"),
  /// * the newest backup dated at least 7 days ago ("last week").
  /// The protected backups survive repeated restarts piling up fresh (and
  /// possibly already corrupt) backups of the current day.
  void _cleanupOldBackups(String dirPath) {
    final dir = Directory(dirPath);
    final backups = dir.listSync().whereType<File>().where((f) {
      final name = f.path.split(Platform.pathSeparator).last;
      return name.startsWith('peadra_') && name.endsWith('.db');
    }).toList();

    if (backups.isEmpty) return;

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final weekAgo = today.subtract(const Duration(days: 7));

    DateTime fileDate(File f) => _backupDate(f) ?? today;

    backups.sort((a, b) {
      final cmp = fileDate(a).compareTo(fileDate(b));
      return cmp != 0 ? cmp : a.path.compareTo(b.path);
    });

    final keep = <String>{};
    // Rolling window: the newest backups.
    for (final f in backups.reversed.take(rollingBackups)) {
      keep.add(f.path);
    }
    // Newest backup from a previous day.
    for (final f in backups.reversed) {
      final d = fileDate(f);
      if (d.isBefore(today)) {
        keep.add(f.path);
        break;
      }
    }
    // Newest backup at least a week old.
    for (final f in backups.reversed) {
      final d = fileDate(f);
      if (!d.isAfter(weekAgo)) {
        keep.add(f.path);
        break;
      }
    }

    for (final file in backups) {
      if (!keep.contains(file.path)) {
        file.deleteSync();
      }
    }
  }

  /// Calendar date a backup file was taken, parsed from its
  /// `peadra_YYYY-MM-DDTHH-MM-SS.db` name. Falls back to the file's
  /// modification time, or null if neither is available.
  DateTime? _backupDate(File file) {
    final name = file.path.split(Platform.pathSeparator).last;
    final match = RegExp(r'peadra_(\d{4})-(\d{2})-(\d{2})T').firstMatch(name);
    if (match != null) {
      final y = int.tryParse(match.group(1)!);
      final m = int.tryParse(match.group(2)!);
      final d = int.tryParse(match.group(3)!);
      if (y != null && m != null && d != null && m >= 1 && m <= 12 && d >= 1 && d <= 31) {
        return DateTime(y, m, d);
      }
    }
    try {
      final modified = file.lastModifiedSync();
      return DateTime(modified.year, modified.month, modified.day);
    } catch (_) {
      return null;
    }
  }

  /// Returns a list of backup files sorted by date (newest first).
  List<File> getBackups() {
    final path = _dbPath;
    if (path == null) return [];
    final dir = Directory(File(path).parent.path);
    if (!dir.existsSync()) return [];

    final backups = dir.listSync().whereType<File>().where((f) {
      final name = f.path.split(Platform.pathSeparator).last;
      return name.startsWith('peadra_') && name.endsWith('.db');
    }).toList();

    backups.sort((a, b) => b.path.compareTo(a.path));
    return backups;
  }

  /// Switches to a backup database.
  /// 1. Closes the current database
  /// 2. Deletes the current peadra.db
  /// 3. Renames the backup to peadra.db
  Future<void> switchToBackup(String backupPath) async {
    final path = _dbPath;
    if (path == null) throw Exception('Database path not resolved');

    final dbFile = File(path);
    final backupFile = File(backupPath);

    if (!backupFile.existsSync()) {
      throw Exception('Backup file does not exist');
    }

    // Close the current database
    await close();

    // Delete the current database
    if (dbFile.existsSync()) {
      await dbFile.delete();
    }

    // Rename the backup to peadra.db
    await backupFile.rename(path);

    // Clear caches
    _settingCache.clear();
    _appSettingCache.clear();
    _descriptionCache.clear();
    _exchangeRateCache.clear();
    _accountCurrencyCache.clear();
    _invalidateTagColorsCache();
    _userId = null;
    _encryptionKey = null;

    // Reopen the database
    _database = null;
    await database;
  }
}
