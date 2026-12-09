import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import '../../core/services/fl_local_dataset_store.dart';
import '../../core/services/fl_model_storage_service.dart';
import '../../core/services/on_device_fl_trainer_service.dart';
import '../models/federated_learning_models.dart';
import 'federated_learning_repository.dart';

/// Implementasi produksi [FederatedLearningRepository] yang terhubung ke
/// `fedmind-centralized-server` (FastAPI Pure-ONNX FedAvg) dan menjalankan
/// pelatihan lokal on-device nyata melalui [OnDeviceFlTrainerService].
///
/// Ketika [FlClientConfig.usePreviewSimulation] bernilai `true`, repositori ini
/// secara transparan mendelegasikan panggilan ke [PreviewFederatedLearningRepository]
/// agar mode preview UI tetap berjalan identik tanpa konflik.
class HttpFederatedLearningRepository implements FederatedLearningRepository {
  final FlLocalDatasetStore datasetStore;
  final FlModelStorageService modelStorage;
  final OnDeviceFlTrainerService trainer;
  final PreviewFederatedLearningRepository previewFallback;
  final String? apiKey;
  final Dio Function(String baseUrl, String? apiKey)? dioFactory;
  final Future<void> Function(FlActiveModelBundle bundle)? onGlobalModelUpdated;

  HttpFederatedLearningRepository({
    FlLocalDatasetStore? datasetStore,
    FlModelStorageService? modelStorage,
    OnDeviceFlTrainerService? trainer,
    PreviewFederatedLearningRepository? previewFallback,
    this.apiKey,
    this.dioFactory,
    this.onGlobalModelUpdated,
  })  : datasetStore = datasetStore ?? FlLocalDatasetStore(),
        modelStorage = modelStorage ?? FlModelStorageService(),
        trainer = trainer ?? OnDeviceFlTrainerService(),
        previewFallback =
            previewFallback ?? PreviewFederatedLearningRepository();

  Dio _createDio(String baseUrl) {
    final normalized = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (dioFactory != null) {
      return dioFactory!(normalized, apiKey);
    }
    final headers = <String, dynamic>{
      'Accept': 'application/json',
      'Content-Type': 'application/json',
    };
    if (apiKey != null && apiKey!.isNotEmpty) {
      headers['X-API-Key'] = apiKey;
    }
    return Dio(
      BaseOptions(
        baseUrl: normalized,
        connectTimeout: const Duration(seconds: 10),
        receiveTimeout: const Duration(seconds: 30),
        headers: headers,
      ),
    );
  }

  @override
  Future<FlServerHealthResult> checkServerConnection(
    FlClientConfig config,
  ) async {
    if (config.usePreviewSimulation) {
      return previewFallback.checkServerConnection(config);
    }

    final normalizedUrl = config.serverUrl.trim();
    if (!_isValidHttpUrl(normalizedUrl)) {
      return const FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: 0,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        message: 'URL server harus diawali http:// atau https://.',
      );
    }

    final dio = _createDio(normalizedUrl);
    final sw = Stopwatch()..start();
    try {
      final healthResp = await dio.get<dynamic>('/fl/health');
      final healthData = _asMap(healthResp.data);

      // Daftarkan / perbarui heartbeat node klien di aggregator server
      try {
        await dio.post<dynamic>(
          '/fl/clients/register',
          data: {
            'client_id': config.nodeId,
            'clinic_label': config.clinicLabel,
            'platform': kIsWeb ? 'web' : Platform.operatingSystem,
            'app_version': '0.0.1+1',
          },
        );
      } catch (_) {
        // Kegagalan registrasi non-fatal bila server hanya merespons health check
      }

      sw.stop();
      final roundId = (healthData['current_round'] as num?)?.toInt() ??
          (healthData['current_round_id'] as num?)?.toInt() ??
          0;
      final connectedClients =
          (healthData['connected_clients'] as num?)?.toInt() ?? 1;
      final version = healthData['version']?.toString() ??
          healthData['model_version']?.toString() ??
          'FedMind-FL Server';
      final strategy = healthData['strategy']?.toString() ??
          'FedAvg (Regressor Head 384D→PHQ-8)';

      return FlServerHealthResult(
        reachable: true,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: roundId,
        serverVersion: version,
        aggregationStrategy: strategy,
        connectedClients: connectedClients,
        message:
            'Terhubung ke Server FL ($normalizedUrl) • Ronde aktif #$roundId.',
      );
    } on DioException catch (e) {
      sw.stop();
      return FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        message: _formatDioError(normalizedUrl, e),
      );
    } catch (e) {
      sw.stop();
      return FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        message: 'Gagal memeriksa Server FL: $e',
      );
    }
  }

  @override
  Future<FlServerHealthResult> fetchAvailableRound(
    FlClientConfig config,
  ) async {
    if (config.usePreviewSimulation) {
      return previewFallback.fetchAvailableRound(config);
    }

    final normalizedUrl = config.serverUrl.trim();
    if (!_isValidHttpUrl(normalizedUrl)) {
      return const FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: 0,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        message: 'URL server harus diawali http:// atau https://.',
      );
    }

    final dio = _createDio(normalizedUrl);
    final sw = Stopwatch()..start();
    try {
      final roundResp = await dio.get<dynamic>('/fl/rounds/current');
      final roundData = _asMap(roundResp.data);

      int connectedClients = 1;
      try {
        final healthResp = await dio.get<dynamic>('/fl/health');
        final healthData = _asMap(healthResp.data);
        connectedClients =
            (healthData['connected_clients'] as num?)?.toInt() ?? 1;
      } catch (_) {}

      sw.stop();
      final roundId = (roundData['round_id'] as num?)?.toInt() ?? 0;
      final modelVersion =
          roundData['model_version']?.toString() ?? 'fedmind-edge-r$roundId';
      final updatesInRound =
          (roundData['updates_received'] as num?)?.toInt() ?? 0;
      final minClients =
          (roundData['min_clients_per_round'] as num?)?.toInt() ?? 2;

      return FlServerHealthResult(
        reachable: true,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: roundId,
        serverVersion: modelVersion,
        aggregationStrategy: 'FedAvg (Regressor Head 384D→PHQ-8)',
        connectedClients: connectedClients,
        message:
            'Ronde Global #$roundId ($modelVersion) terbuka • $updatesInRound/$minClients klien telah menyetor pembaruan.',
      );
    } on DioException catch (e) {
      sw.stop();
      return FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        message: _formatDioError(normalizedUrl, e),
      );
    } catch (e) {
      sw.stop();
      return FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        message: 'Gagal memeriksa ronde global: $e',
      );
    }
  }

  @override
  Future<FlRoundHistoryItem> executeClientRound({
    required FlClientConfig config,
    required int targetRound,
    required int sampleCount,
    required double baselineMae,
    required void Function(FlTrainingProgress progress) onProgress,
  }) async {
    if (config.usePreviewSimulation) {
      return previewFallback.executeClientRound(
        config: config,
        targetRound: targetRound,
        sampleCount: sampleCount,
        baselineMae: baselineMae,
        onProgress: onProgress,
      );
    }

    final dio = _createDio(config.serverUrl);
    final totalEpochs = config.localEpochs.clamp(1, 10);

    // 1. Ambil metadata ronde aktif & bobot global dari server
    onProgress(
      FlTrainingProgress(
        stage: FlSyncStage.downloadingGlobalModel,
        progress: 0.08,
        currentEpoch: 0,
        totalEpochs: totalEpochs,
        currentMae: baselineMae,
        statusMessage: 'Memeriksa ronde terbuka & mengunduh bobot global...',
      ),
    );

    final currentRoundResp = await dio.get<dynamic>('/fl/rounds/current');
    final currentRoundData = _asMap(currentRoundResp.data);
    final activeServerRound =
        (currentRoundData['round_id'] as num?)?.toInt() ?? targetRound;

    final weightsResp =
        await dio.get<dynamic>('/fl/rounds/$activeServerRound/weights');
    final weightsData = _asMap(weightsResp.data);

    final globalWeights = OnDeviceFlTrainerService.decodeWeightsFromRawB64(
      _asMap(weightsData['weights']),
    );
    final baselines = _asMap(weightsData['baselines']);
    final audioBase = _toFloat32List(baselines['audio_base'], 128);
    final visualBase = _toFloat32List(baselines['visual_base'], 128);
    final textBase = _toFloat32List(baselines['text_base'], 128);

    final serverHp = _asMap(weightsData['hyperparameters']);
    final batchSize = (serverHp['batch_size'] as num?)?.toInt() ?? 8;
    final fedProxMu = (serverHp['fedprox_mu'] as num?)?.toDouble() ?? 0.01;

    // 2. Muat sampel laten 384D terverifikasi klinisi dari SQLite FL lokal
    final eligibleSamples = await datasetStore.loadEligibleSamples();
    if (eligibleSamples.isEmpty) {
      throw StateError(
        'Belum ada vektor laten 384D terverifikasi di penyimpanan FL lokal. '
        'Lakukan skrining baru dan simpan verifikasi klinis PHQ-8 terlebih dahulu.',
      );
    }

    onProgress(
      FlTrainingProgress(
        stage: FlSyncStage.trainingLocal,
        progress: 0.18,
        currentEpoch: 0,
        totalEpochs: totalEpochs,
        currentMae: baselineMae,
        statusMessage:
            'Memulai pelatihan on-device Ronde #$activeServerRound (${eligibleSamples.length} kasus terverifikasi)...',
      ),
    );

    // 3. Pelatihan lokal on-device nyata (Exact reverse-mode autodiff + AdamW + FedProx + DP)
    final trainResult = await trainer.trainLocal(
      initialWeights: globalWeights,
      samples: eligibleSamples,
      audioBase: audioBase,
      visualBase: visualBase,
      textBase: textBase,
      localEpochs: totalEpochs,
      learningRate: config.learningRate,
      batchSize: batchSize,
      fedProxMu: fedProxMu,
      differentialPrivacyEnabled: config.differentialPrivacyEnabled,
      dpClipNorm: config.dpClipNorm,
      dpNoiseMultiplier: config.dpNoiseMultiplier,
      randomSeed: activeServerRound * 997 + eligibleSamples.length,
      onEpochProgress: (epoch, total, epochMse, epochMae) {
        final fraction = 0.20 + 0.56 * (epoch / total);
        onProgress(
          FlTrainingProgress(
            stage: FlSyncStage.trainingLocal,
            progress: fraction,
            currentEpoch: epoch,
            totalEpochs: total,
            currentMae: double.parse(epochMae.toStringAsFixed(2)),
            statusMessage:
                'Pelatihan lokal Epoch $epoch/$total • MSE ${epochMse.toStringAsFixed(2)} • MAE ${epochMae.toStringAsFixed(2)} (data pasien tetap di perangkat)',
          ),
        );
      },
    );

    // 4. Unggah hanya 16 tensor bobot regressor (raw_float32_base64, ~324 KB) ke server
    final dpTag = trainResult.dpApplied
        ? ' + DP (C=${config.dpClipNorm.toStringAsFixed(1)})'
        : '';
    onProgress(
      FlTrainingProgress(
        stage: FlSyncStage.uploadingUpdate,
        progress: 0.82,
        currentEpoch: totalEpochs,
        totalEpochs: totalEpochs,
        currentMae: double.parse(trainResult.finalMae.toStringAsFixed(2)),
        statusMessage:
            'Mengunggah pembaruan bobot (${trainResult.payloadSizeKb.toStringAsFixed(1)} KB$dpTag) ke Ronde #$activeServerRound...',
      ),
    );

    final updateResp = await dio.post<dynamic>(
      '/fl/rounds/$activeServerRound/updates',
      data: {
        'client_id': config.nodeId,
        'num_samples': trainResult.samplesUsed,
        'train_loss': trainResult.finalMse,
        'eval_mae': trainResult.finalMae,
        'local_epochs': trainResult.epochsCompleted,
        'weights_format': 'raw_float32_base64',
        'weights': trainResult.toRawFloat32Base64Map(),
        'client_metrics': {
          'initial_mse': trainResult.initialMse,
          'initial_mae': trainResult.initialMae,
          'final_mae': trainResult.finalMae,
          'dp_applied': trainResult.dpApplied,
          'delta_l2_norm': trainResult.deltaL2Norm,
        },
      },
    );
    final updateData = _asMap(updateResp.data);
    final autoAggregated = updateData['auto_aggregated'] == true;
    final newRoundId = (updateData['new_round_id'] as num?)?.toInt();

    await datasetStore.markSamplesTrained(
      eligibleSamples.map((s) => s.screeningId).toList(),
      activeServerRound,
    );

    // 5. Jika server telah mengagregasi ronde baru, unduh & aktifkan bundel ONNX terverifikasi SHA-256
    int finalRoundNumber = activeServerRound;
    String statusNote =
        'Pembaruan Ronde #$activeServerRound diterima server (${updateData['updates_received_in_round']}/${updateData['min_clients_per_round']} klien).';

    if (autoAggregated && newRoundId != null) {
      finalRoundNumber = newRoundId;
      onProgress(
        FlTrainingProgress(
          stage: FlSyncStage.downloadingGlobalModel,
          progress: 0.90,
          currentEpoch: totalEpochs,
          totalEpochs: totalEpochs,
          currentMae: double.parse(trainResult.finalMae.toStringAsFixed(2)),
          statusMessage:
              'Agregasi FedAvg selesai! Mengunduh & memverifikasi model global Ronde #$newRoundId...',
        ),
      );
      final nextRoundResp = await dio.get<dynamic>('/fl/rounds/$newRoundId');
      final nextRoundData = _asMap(nextRoundResp.data);
      final bundle = await modelStorage.downloadAndActivateRoundBundle(
        dio: dio,
        roundId: newRoundId,
        modelVersion: nextRoundData['model_version']?.toString() ??
            'fedmind-edge-r$newRoundId',
        artifactsMap: _asMap(nextRoundData['artifacts']),
      );
      if (onGlobalModelUpdated != null) {
        await onGlobalModelUpdated!(bundle);
      }
      statusNote =
          'Ronde #$activeServerRound diagregasi → Model Global Ronde #$newRoundId aktif di perangkat.';
    }

    final maeBefore = double.parse(trainResult.initialMae.toStringAsFixed(2));
    final maeAfter = double.parse(trainResult.finalMae.toStringAsFixed(2));

    onProgress(
      FlTrainingProgress(
        stage: FlSyncStage.synced,
        progress: 1.0,
        currentEpoch: totalEpochs,
        totalEpochs: totalEpochs,
        currentMae: maeAfter,
        statusMessage:
            '$statusNote MAE lokal: ${maeBefore.toStringAsFixed(2)} → ${maeAfter.toStringAsFixed(2)}.',
      ),
    );

    return FlRoundHistoryItem(
      roundNumber: finalRoundNumber,
      completedAt: DateTime.now().toUtc(),
      samplesUsed: trainResult.samplesUsed,
      localEpochs: trainResult.epochsCompleted,
      maeBefore: maeBefore,
      maeAfter: maeAfter,
      deltaPayloadKb: trainResult.payloadSizeKb,
      dpApplied: trainResult.dpApplied,
      isSimulated: false,
      status: autoAggregated ? 'aggregated_synced' : 'submitted_waiting',
    );
  }

  /// Mengunduh dan mengaktifkan bundel ONNX ronde terbaru tanpa melatih terlebih dahulu
  /// (berguna saat klien hanya ingin menarik bobot global terbaru).
  Future<FlActiveModelBundle> pullLatestGlobalModel(
    FlClientConfig config,
  ) async {
    final dio = _createDio(config.serverUrl);
    final roundResp = await dio.get<dynamic>('/fl/rounds/current');
    final roundData = _asMap(roundResp.data);
    final roundId = (roundData['round_id'] as num).toInt();
    final modelVersion =
        roundData['model_version']?.toString() ?? 'fedmind-edge-r$roundId';
    final bundle = await modelStorage.downloadAndActivateRoundBundle(
      dio: dio,
      roundId: roundId,
      modelVersion: modelVersion,
      artifactsMap: _asMap(roundData['artifacts']),
    );
    if (onGlobalModelUpdated != null) {
      await onGlobalModelUpdated!(bundle);
    }
    return bundle;
  }

  static bool _isValidHttpUrl(String url) =>
      url.startsWith('http://') || url.startsWith('https://');

  static Map<String, dynamic> _asMap(dynamic data) {
    if (data is Map<String, dynamic>) return data;
    if (data is Map) {
      return data.map((k, v) => MapEntry(k.toString(), v));
    }
    return const <String, dynamic>{};
  }

  static Float32List _toFloat32List(dynamic raw, int expectedLen) {
    if (raw is! List || raw.length != expectedLen) {
      throw FormatException(
        'Baseline latent tidak valid (harus panjang $expectedLen)',
      );
    }
    final out = Float32List(expectedLen);
    for (int i = 0; i < expectedLen; i++) {
      out[i] = (raw[i] as num).toDouble();
    }
    return out;
  }

  static String _formatDioError(String baseUrl, DioException e) {
    final statusCode = e.response?.statusCode;
    final detail = e.response?.data is Map
        ? (e.response?.data as Map)['detail']?.toString()
        : null;
    if (statusCode != null && detail != null) {
      return 'Server FL error ($statusCode): $detail';
    }
    if (statusCode != null) {
      return 'Server FL merespons status HTTP $statusCode di $baseUrl.';
    }
    return 'Server FL belum merespons di $baseUrl (${e.type.name}). '
        'Pastikan uvicorn berjalan atau aktifkan Mode Preview Klien.';
  }
}
