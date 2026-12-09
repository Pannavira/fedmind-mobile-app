import 'dart:convert';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// Satu sampel terverifikasi klinisi untuk pelatihan lokal Federated Learning.
/// Hanya menyimpan representasi laten 384D (audio 128D + visual 128D + teks 128D)
/// dan skor ground-truth PHQ-8 — tanpa audio, video, atau transkrip mentah.
class FlTrainingSample {
  final String screeningId;
  final Float32List fusedLatents; // panjang 384
  final double targetPhq8;
  final int? lastTrainedRound;

  const FlTrainingSample({
    required this.screeningId,
    required this.fusedLatents,
    required this.targetPhq8,
    this.lastTrainedRound,
  });
}

/// Penyimpanan SQLite terisolasi (`fedmind_fl_samples.db`) untuk vektor laten 384D
/// dan label verifikasi PHQ-8 yang siap dipakai pelatihan on-device FL.
///
/// Sengaja dipisahkan dari `fedmind_clinical.db` agar tidak mengganggu migrasi
/// skema riwayat klinis dan mudah dibersihkan secara independen.
class FlLocalDatasetStore {
  static const String databaseName = 'fedmind_fl_samples.db';
  static const int databaseVersion = 1;
  static const String tableName = 'fl_latent_samples';
  static const int fusedLatentDim = 384;

  Database? _database;
  final Future<Database> Function()? customDbOpener;

  FlLocalDatasetStore({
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
      CREATE TABLE $tableName (
        screening_id TEXT PRIMARY KEY,
        fused_latent_b64 TEXT NOT NULL,
        ground_truth_phq8 REAL,
        include_in_fl INTEGER NOT NULL DEFAULT 1,
        is_simulation INTEGER NOT NULL DEFAULT 0,
        last_trained_round INTEGER,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_fl_samples_eligible '
      'ON $tableName (is_simulation, include_in_fl, ground_truth_phq8)',
    );
  }

  /// Simpan atau perbarui vektor laten 384D (audio 128D + visual 128D + text 128D)
  /// setelah inferensi lokal selesai.
  Future<void> saveLatents({
    required String screeningId,
    required List<double> audioLatent,
    required List<double> visualLatent,
    required List<double> textLatent,
    bool isSimulation = false,
  }) async {
    if (audioLatent.length != 128 ||
        visualLatent.length != 128 ||
        textLatent.length != 128) {
      throw ArgumentError(
        'Expected 128D latents per modality, got '
        '(${audioLatent.length}, ${visualLatent.length}, ${textLatent.length})',
      );
    }

    final fused = Float32List(fusedLatentDim);
    for (int i = 0; i < 128; i++) {
      fused[i] = audioLatent[i];
      fused[128 + i] = visualLatent[i];
      fused[256 + i] = textLatent[i];
    }

    await saveFusedLatent(
      screeningId: screeningId,
      fusedLatents: fused,
      isSimulation: isSimulation,
    );
  }

  /// Simpan atau perbarui vektor laten 384D langsung.
  Future<void> saveFusedLatent({
    required String screeningId,
    required Float32List fusedLatents,
    double? groundTruthPhq8,
    bool includeInFl = true,
    bool isSimulation = false,
  }) async {
    if (fusedLatents.length != fusedLatentDim) {
      throw ArgumentError(
        'Expected $fusedLatentDim fused latents, got ${fusedLatents.length}',
      );
    }

    final db = await database;
    final b64 = encodeFloat32List(fusedLatents);
    final now = DateTime.now().toUtc().toIso8601String();

    final existing = await db.query(
      tableName,
      columns: ['ground_truth_phq8', 'include_in_fl', 'last_trained_round'],
      where: 'screening_id = ?',
      whereArgs: [screeningId],
      limit: 1,
    );

    final effectivePhq8 = groundTruthPhq8 ??
        (existing.isNotEmpty
            ? (existing.first['ground_truth_phq8'] as num?)?.toDouble()
            : null);
    final effectiveInclude = groundTruthPhq8 != null
        ? (includeInFl ? 1 : 0)
        : (existing.isNotEmpty
            ? (existing.first['include_in_fl'] as int? ?? 1)
            : (includeInFl ? 1 : 0));
    final effectiveTrainedRound = existing.isNotEmpty
        ? existing.first['last_trained_round'] as int?
        : null;

    await db.insert(
      tableName,
      {
        'screening_id': screeningId,
        'fused_latent_b64': b64,
        'ground_truth_phq8': effectivePhq8,
        'include_in_fl': effectiveInclude,
        'is_simulation': isSimulation ? 1 : 0,
        'last_trained_round': effectiveTrainedRound,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Kaitkan skor verifikasi klinis (Ground-Truth PHQ-8) ke sampel laten yang tersimpan.
  Future<bool> attachClinicalLabel({
    required String screeningId,
    required double groundTruthPhq8,
    required bool includeInFl,
  }) async {
    final db = await database;
    final updated = await db.update(
      tableName,
      {
        'ground_truth_phq8': groundTruthPhq8.clamp(0.0, 24.0),
        'include_in_fl': includeInFl ? 1 : 0,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      },
      where: 'screening_id = ?',
      whereArgs: [screeningId],
    );
    return updated > 0;
  }

  /// Muat seluruh sampel riil terverifikasi yang memenuhi syarat pelatihan FL.
  Future<List<FlTrainingSample>> loadEligibleSamples() async {
    final db = await database;
    final rows = await db.query(
      tableName,
      where:
          'is_simulation = 0 AND include_in_fl = 1 AND ground_truth_phq8 IS NOT NULL',
      orderBy: 'updated_at ASC',
    );

    final samples = <FlTrainingSample>[];
    for (final row in rows) {
      final b64 = row['fused_latent_b64'] as String?;
      final phq8 = (row['ground_truth_phq8'] as num?)?.toDouble();
      if (b64 == null || phq8 == null) continue;
      final latents = decodeFloat32List(b64, expectedLength: fusedLatentDim);
      samples.add(
        FlTrainingSample(
          screeningId: row['screening_id'] as String,
          fusedLatents: latents,
          targetPhq8: phq8,
          lastTrainedRound: row['last_trained_round'] as int?,
        ),
      );
    }
    return samples;
  }

  /// Tandai sampel yang sudah ikut pelatihan pada ronde tertentu.
  Future<void> markSamplesTrained(
    List<String> screeningIds,
    int roundNumber,
  ) async {
    if (screeningIds.isEmpty) return;
    final db = await database;
    final batch = db.batch();
    final now = DateTime.now().toUtc().toIso8601String();
    for (final id in screeningIds) {
      batch.update(
        tableName,
        {
          'last_trained_round': roundNumber,
          'updated_at': now,
        },
        where: 'screening_id = ?',
        whereArgs: [id],
      );
    }
    await batch.commit(noResult: true);
  }

  Future<int> countEligibleSamples() async {
    final db = await database;
    final res = await db.rawQuery(
      'SELECT COUNT(*) AS cnt FROM $tableName '
      'WHERE is_simulation = 0 AND include_in_fl = 1 AND ground_truth_phq8 IS NOT NULL',
    );
    return (res.first['cnt'] as num?)?.toInt() ?? 0;
  }

  Future<void> deleteSample(String screeningId) async {
    final db = await database;
    await db.delete(
      tableName,
      where: 'screening_id = ?',
      whereArgs: [screeningId],
    );
  }

  Future<void> clearAll() async {
    final db = await database;
    await db.delete(tableName);
  }

  /// Encode Float32List ke little-endian IEEE-754 bytes + base64.
  static String encodeFloat32List(Float32List data) {
    final bd = ByteData(data.length * 4);
    for (int i = 0; i < data.length; i++) {
      bd.setFloat32(i * 4, data[i], Endian.little);
    }
    return base64Encode(bd.buffer.asUint8List());
  }

  /// Decode base64 little-endian IEEE-754 bytes ke Float32List.
  static Float32List decodeFloat32List(
    String b64, {
    int? expectedLength,
  }) {
    final bytes = base64Decode(b64);
    if (bytes.lengthInBytes % 4 != 0) {
      throw FormatException(
        'Invalid float32 byte length: ${bytes.lengthInBytes}',
      );
    }
    final count = bytes.lengthInBytes ~/ 4;
    if (expectedLength != null && count != expectedLength) {
      throw FormatException(
        'Expected $expectedLength float32 values, got $count',
      );
    }
    final bd = ByteData.sublistView(bytes);
    final out = Float32List(count);
    for (int i = 0; i < count; i++) {
      out[i] = bd.getFloat32(i * 4, Endian.little);
    }
    return out;
  }
}
