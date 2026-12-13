import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Metadata bundel model global FL yang sudah diunduh & terverifikasi SHA-256 di penyimpanan lokal.
class FlActiveModelBundle {
  final int roundId;
  final String modelVersion;
  final String clientOnnxPath;
  final String regressorOnnxPath;
  final String xaiBaselinePath;
  final String normStatsPath;
  final DateTime downloadedAt;

  const FlActiveModelBundle({
    required this.roundId,
    required this.modelVersion,
    required this.clientOnnxPath,
    required this.regressorOnnxPath,
    required this.xaiBaselinePath,
    required this.normStatsPath,
    required this.downloadedAt,
  });

  bool filesExistSync() =>
      File(clientOnnxPath).existsSync() &&
      File(regressorOnnxPath).existsSync() &&
      File(xaiBaselinePath).existsSync() &&
      File(normStatsPath).existsSync();

  Map<String, dynamic> toJson() => {
        'round_id': roundId,
        'model_version': modelVersion,
        'client_onnx_path': clientOnnxPath,
        'regressor_onnx_path': regressorOnnxPath,
        'xai_baseline_path': xaiBaselinePath,
        'norm_stats_path': normStatsPath,
        'downloaded_at': downloadedAt.toUtc().toIso8601String(),
      };

  factory FlActiveModelBundle.fromJson(Map<String, dynamic> json) {
    return FlActiveModelBundle(
      roundId: (json['round_id'] as num).toInt(),
      modelVersion: json['model_version']?.toString() ?? 'unknown',
      clientOnnxPath: json['client_onnx_path'] as String,
      regressorOnnxPath: json['regressor_onnx_path'] as String,
      xaiBaselinePath: json['xai_baseline_path'] as String,
      normStatsPath: json['norm_stats_path'] as String,
      downloadedAt: DateTime.tryParse(json['downloaded_at']?.toString() ?? '') ??
          DateTime.now().toUtc(),
    );
  }
}

/// Mengelola pengunduhan, verifikasi integritas SHA-256, dan aktivasi atomik
/// artefak model global FL (`fedmind_edge_client.onnx`, `fedmind_edge_regressor.onnx`,
/// `xai_baseline_edge.json`, `train_norm_stats_edge.json`) di perangkat.
class FlModelStorageService {
  static const List<String> requiredInferenceArtifacts = [
    'fedmind_edge_client.onnx',
    'fedmind_edge_regressor.onnx',
    'xai_baseline_edge.json',
    'train_norm_stats_edge.json',
  ];

  final Future<Directory> Function()? baseDirectoryProvider;
  final int keepRecentRounds;

  FlModelStorageService({
    this.baseDirectoryProvider,
    this.keepRecentRounds = 2,
  });

  Future<Directory> _getFlModelsRoot() async {
    final base = baseDirectoryProvider != null
        ? await baseDirectoryProvider!()
        : await getApplicationDocumentsDirectory();
    final root = Directory(p.join(base.path, 'fl_models'));
    if (!await root.exists()) {
      await root.create(recursive: true);
    }
    return root;
  }

  /// Mengunduh dan memverifikasi SHA-256 bundel model global untuk [roundId],
  /// lalu mengaktifkannya secara atomik sebagai model inference/XAI aktif.
  Future<FlActiveModelBundle> downloadAndActivateRoundBundle({
    required Dio dio,
    required int roundId,
    required String modelVersion,
    required Map<String, dynamic> artifactsMap,
    void Function(double progress, String filename)? onFileProgress,
  }) async {
    final root = await _getFlModelsRoot();
    final roundTag = 'round_${roundId.toString().padLeft(4, '0')}';
    final stageDir = Directory(
      p.join(root.path, '.stage_${roundTag}_${DateTime.now().millisecondsSinceEpoch}'),
    );
    await stageDir.create(recursive: true);

    try {
      for (int i = 0; i < requiredInferenceArtifacts.length; i++) {
        final filename = requiredInferenceArtifacts[i];
        final meta = artifactsMap[filename] as Map<String, dynamic>?;
        if (meta == null) {
          throw StateError('Manifest server tidak memuat artefak wajib: $filename');
        }
        final downloadUrl = meta['download_url']?.toString();
        final expectedSha = meta['sha256']?.toString().toLowerCase();
        final expectedSize = (meta['size_bytes'] as num?)?.toInt();
        if (downloadUrl == null || downloadUrl.isEmpty) {
          throw StateError('download_url kosong untuk artefak $filename');
        }

        final resp = await dio.get<List<int>>(
          downloadUrl,
          options: Options(responseType: ResponseType.bytes),
        );
        final rawBytes = resp.data;
        if (rawBytes == null || rawBytes.isEmpty) {
          throw StateError('Respons unduhan kosong untuk artefak $filename');
        }
        final bytes = rawBytes is Uint8List ? rawBytes : Uint8List.fromList(rawBytes);

        if (expectedSize != null && bytes.lengthInBytes != expectedSize) {
          throw StateError(
            'Ukuran $filename tidak cocok: diterima ${bytes.lengthInBytes}, '
            'seharusnya $expectedSize bytes.',
          );
        }
        if (expectedSha != null && expectedSha.isNotEmpty) {
          final actualSha = computeSha256Hex(bytes);
          if (actualSha != expectedSha) {
            throw StateError(
              'Verifikasi SHA-256 gagal untuk $filename '
              '(diharapkan $expectedSha, didapat $actualSha).',
            );
          }
        }

        final outFile = File(p.join(stageDir.path, filename));
        await outFile.writeAsBytes(bytes, flush: true);
        onFileProgress?.call(
          (i + 1) / requiredInferenceArtifacts.length,
          filename,
        );
      }

      final targetDir = Directory(p.join(root.path, roundTag));
      if (await targetDir.exists()) {
        await targetDir.delete(recursive: true);
      }
      await stageDir.rename(targetDir.path);

      final bundle = FlActiveModelBundle(
        roundId: roundId,
        modelVersion: modelVersion,
        clientOnnxPath: p.join(targetDir.path, 'fedmind_edge_client.onnx'),
        regressorOnnxPath: p.join(targetDir.path, 'fedmind_edge_regressor.onnx'),
        xaiBaselinePath: p.join(targetDir.path, 'xai_baseline_edge.json'),
        normStatsPath: p.join(targetDir.path, 'train_norm_stats_edge.json'),
        downloadedAt: DateTime.now().toUtc(),
      );

      final pointerFile = File(p.join(root.path, 'active_round.json'));
      final tmpPointer = File(p.join(root.path, 'active_round.json.tmp'));
      await tmpPointer.writeAsString(jsonEncode(bundle.toJson()), flush: true);
      if (await pointerFile.exists()) {
        await pointerFile.delete();
      }
      await tmpPointer.rename(pointerFile.path);
      await _pruneOldRoundDirectories(root, activeRoundId: roundId);
      return bundle;
    } catch (_) {
      if (await stageDir.exists()) {
        await stageDir.delete(recursive: true);
      }
      rethrow;
    }
  }

  /// Mengambil bundel model global FL yang saat ini aktif di penyimpanan lokal (jika ada).
  Future<FlActiveModelBundle?> getActiveBundle() async {
    final root = await _getFlModelsRoot();
    final pointerFile = File(p.join(root.path, 'active_round.json'));
    if (!await pointerFile.exists()) return null;
    try {
      final decoded =
          jsonDecode(await pointerFile.readAsString()) as Map<String, dynamic>;
      final bundle = FlActiveModelBundle.fromJson(decoded);
      return bundle.filesExistSync() ? bundle : null;
    } catch (_) {
      return null;
    }
  }

  /// Menghapus direktori ronde FL lama agar penggunaan penyimpanan tidak membengkak.
  Future<void> _pruneOldRoundDirectories(
    Directory root, {
    required int activeRoundId,
  }) async {
    try {
      final entries = await root.list(followLinks: false).toList();
      final roundRegex = RegExp(r'^round_(\d+)$');
      final roundEntries = <({int roundId, Directory dir})>[];

      for (final entity in entries) {
        if (entity is! Directory) continue;
        final name = p.basename(entity.path);
        if (name.startsWith('.stage_')) {
          try {
            await entity.delete(recursive: true);
          } on FileSystemException {
            // Abaikan bila masih terkunci sementara
          }
          continue;
        }
        final m = roundRegex.firstMatch(name);
        if (m != null) {
          final rid = int.tryParse(m.group(1)!);
          if (rid != null) {
            roundEntries.add((roundId: rid, dir: entity));
          }
        }
      }

      roundEntries.sort((a, b) => b.roundId.compareTo(a.roundId));
      final keepIds = <int>{activeRoundId};
      final extraQuota = max(0, keepRecentRounds - 1);
      int added = 0;
      for (final entry in roundEntries) {
        if (entry.roundId == activeRoundId) continue;
        if (added >= extraQuota) break;
        keepIds.add(entry.roundId);
        added++;
      }

      for (final entry in roundEntries) {
        if (keepIds.contains(entry.roundId)) continue;
        try {
          await entry.dir.delete(recursive: true);
        } on FileSystemException {
          // Abaikan kegagalan pembersihan non-kritis
        }
      }
    } on FileSystemException {
      // Abaikan kegagalan listing non-kritis
    }
  }

  /// Menghapus seluruh model FL unduhan agar aplikasi kembali memakai aset APK bawaan.
  Future<void> clearDownloadedModels() async {
    final root = await _getFlModelsRoot();
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  }

  /// Implementasi SHA-256 (FIPS 180-4) murni Dart agar tidak menambah dependensi eksternal.
  static String computeSha256Hex(Uint8List message) {
    const k = <int>[
      0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
      0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
      0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
      0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
      0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
      0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
      0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
      0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];

    int h0 = 0x6a09e667;
    int h1 = 0xbb67ae85;
    int h2 = 0x3c6ef372;
    int h3 = 0xa54ff53a;
    int h4 = 0x510e527f;
    int h5 = 0x9b05688c;
    int h6 = 0x1f83d9ab;
    int h7 = 0x5be0cd19;

    final bitLen = message.lengthInBytes * 8;
    final rem = (message.lengthInBytes + 9) % 64;
    final padZeros = rem == 0 ? 0 : 64 - rem;
    final totalLen = message.lengthInBytes + 1 + padZeros + 8;
    final padded = Uint8List(totalLen);
    padded.setRange(0, message.lengthInBytes, message);
    padded[message.lengthInBytes] = 0x80;

    final bd = ByteData.sublistView(padded);
    final highBits = (bitLen ~/ 0x100000000) & 0xFFFFFFFF;
    final lowBits = bitLen & 0xFFFFFFFF;
    bd.setUint32(totalLen - 8, highBits, Endian.big);
    bd.setUint32(totalLen - 4, lowBits, Endian.big);

    final w = Uint32List(64);
    int rotr(int x, int n) => ((x >>> n) | (x << (32 - n))) & 0xFFFFFFFF;

    for (int offset = 0; offset < totalLen; offset += 64) {
      for (int i = 0; i < 16; i++) {
        w[i] = bd.getUint32(offset + i * 4, Endian.big);
      }
      for (int i = 16; i < 64; i++) {
        final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF;
      }

      int a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;

      for (int i = 0; i < 64; i++) {
        final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        final ch = (e & f) ^ ((~e & 0xFFFFFFFF) & g);
        final temp1 = (h + s1 + ch + k[i] + w[i]) & 0xFFFFFFFF;
        final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        final maj = (a & b) ^ (a & c) ^ (b & c);
        final temp2 = (s0 + maj) & 0xFFFFFFFF;

        h = g;
        g = f;
        f = e;
        e = (d + temp1) & 0xFFFFFFFF;
        d = c;
        c = b;
        b = a;
        a = (temp1 + temp2) & 0xFFFFFFFF;
      }

      h0 = (h0 + a) & 0xFFFFFFFF;
      h1 = (h1 + b) & 0xFFFFFFFF;
      h2 = (h2 + c) & 0xFFFFFFFF;
      h3 = (h3 + d) & 0xFFFFFFFF;
      h4 = (h4 + e) & 0xFFFFFFFF;
      h5 = (h5 + f) & 0xFFFFFFFF;
      h6 = (h6 + g) & 0xFFFFFFFF;
      h7 = (h7 + h) & 0xFFFFFFFF;
    }

    String hex32(int v) => v.toRadixString(16).padLeft(8, '0');
    return '${hex32(h0)}${hex32(h1)}${hex32(h2)}${hex32(h3)}'
        '${hex32(h4)}${hex32(h5)}${hex32(h6)}${hex32(h7)}';
  }
}
