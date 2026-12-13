import 'dart:convert';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../data/models/federated_learning_models.dart';

/// Penyimpanan SQLite persisten (`fedmind_fl_state.db`) untuk konfigurasi klien FL
/// (tanpa token rahasia) serta riwayat ronde pelatihan lokal antar-restart.
class FlClientStateStore {
  static const String databaseName = 'fedmind_fl_state.db';
  static const int databaseVersion = 1;
  static const String configTable = 'fl_client_config';
  static const String historyTable = 'fl_round_history';

  Database? _database;
  final Future<Database> Function()? customDbOpener;

  FlClientStateStore({
    Database? initialDatabase,
    this.customDbOpener,
  }) : _database = initialDatabase;

  Future<Database> get database async {
    if (_database != null) return _database!;
    final opener = customDbOpener;
    if (opener != null) {
      _database = await opener();
      return _database!;
    }
    final dbDir = await getDatabasesPath();
    final dbPath = p.join(dbDir, databaseName);
    _database = await openDatabase(
      dbPath,
      version: databaseVersion,
      onCreate: onCreate,
    );
    return _database!;
  }

  static Future<void> onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE $configTable (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        config_json TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE $historyTable (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        round_number INTEGER NOT NULL,
        completed_at TEXT NOT NULL,
        samples_used INTEGER NOT NULL,
        local_epochs INTEGER NOT NULL,
        mae_before REAL NOT NULL,
        mae_after REAL NOT NULL,
        delta_payload_kb REAL NOT NULL,
        dp_applied INTEGER NOT NULL,
        is_simulated INTEGER NOT NULL,
        status TEXT NOT NULL,
        activated_global_round INTEGER,
        aggregation_queued INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_fl_round_history_completed '
      'ON $historyTable (completed_at DESC, id DESC)',
    );
  }

  /// Menghasilkan ID node unik per instalasi (`CLINIC-XXXXXXXX`) dengan `Random.secure()`.
  static String generateUniqueNodeId() {
    final rng = Random.secure();
    final buf = StringBuffer('CLINIC-');
    for (int i = 0; i < 4; i++) {
      final byte = rng.nextInt(256);
      buf.write(byte.toRadixString(16).padLeft(2, '0').toUpperCase());
    }
    return buf.toString();
  }

  Future<FlClientConfig?> loadConfig() async {
    final db = await database;
    final rows = await db.query(
      configTable,
      where: 'id = 1',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final rawJson = rows.first['config_json'] as String?;
    if (rawJson == null || rawJson.isEmpty) return null;
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map<String, dynamic>) return null;
    return FlClientConfig.fromPersistenceJson(decoded);
  }

  /// Menyimpan konfigurasi non-rahasia (`clientToken` tidak pernah ditulis ke SQLite).
  Future<void> saveConfig(FlClientConfig config) async {
    final db = await database;
    final now = DateTime.now().toUtc().toIso8601String();
    await db.insert(
      configTable,
      {
        'id': 1,
        'config_json': jsonEncode(config.toPersistenceJson()),
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<FlRoundHistoryItem>> loadRoundHistory({int limit = 50}) async {
    final db = await database;
    final rows = await db.query(
      historyTable,
      orderBy: 'id DESC',
      limit: limit,
    );
    return rows.map(FlRoundHistoryItem.fromDbMap).toList();
  }

  Future<void> appendRoundHistory(FlRoundHistoryItem item) async {
    final db = await database;
    await db.insert(historyTable, item.toDbMap());
  }

  Future<void> clearRoundHistory() async {
    final db = await database;
    await db.delete(historyTable);
  }
}
