import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb, kReleaseMode;

import '../../core/constants/app_metadata.dart';
import '../../core/services/fl_device_platform_service.dart';
import '../../core/services/fl_local_dataset_store.dart';
import '../../core/services/fl_model_storage_service.dart';
import '../../core/services/on_device_fl_trainer_service.dart';
import '../models/federated_learning_models.dart';
import 'federated_learning_repository.dart';

/// Implementasi produksi [FederatedLearningRepository] yang terhubung ke
/// `fedmind-centralized-server` (FastAPI Pure-ONNX FedAvg) dan menjalankan
/// pelatihan lokal on-device nyata melalui [OnDeviceFlTrainerService].
///
/// Ketika [FlClientConfig.usePreviewSimulation] bernilai `true` (hanya debug),
/// repositori ini mendelegasikan panggilan ke [PreviewFederatedLearningRepository].
class HttpFederatedLearningRepository implements FederatedLearningRepository {
  final FlLocalDatasetStore datasetStore;
  final FlModelStorageService modelStorage;
  final OnDeviceFlTrainerService trainer;
  final PreviewFederatedLearningRepository previewFallback;
  final FlDevicePlatformService? devicePlatformService;
  final String? apiKey;
  final Dio Function(String baseUrl, String? credential)? dioFactory;
  final Future<void> Function(FlActiveModelBundle bundle)? onGlobalModelUpdated;
  final bool enforceHttpsInRelease;
  final Duration asyncPollInterval;
  final int maxAsyncPollAttempts;

  HttpFederatedLearningRepository({
    FlLocalDatasetStore? datasetStore,
    FlModelStorageService? modelStorage,
    OnDeviceFlTrainerService? trainer,
    PreviewFederatedLearningRepository? previewFallback,
    this.devicePlatformService,
    this.apiKey,
    this.dioFactory,
    this.onGlobalModelUpdated,
    this.enforceHttpsInRelease = kReleaseMode,
    this.asyncPollInterval = const Duration(milliseconds: 1500),
    this.maxAsyncPollAttempts = 8,
  })  : datasetStore = datasetStore ?? FlLocalDatasetStore(),
        modelStorage = modelStorage ?? FlModelStorageService(),
        trainer = trainer ?? OnDeviceFlTrainerService(),
        previewFallback =
            previewFallback ?? PreviewFederatedLearningRepository();

  String? _resolveCredential(FlClientConfig config) {
    final token = config.clientToken?.trim();
    if (token != null && token.isNotEmpty) return token;
    final legacy = apiKey?.trim();
    if (legacy != null && legacy.isNotEmpty) return legacy;
    return null;
  }

  Dio _createDio(FlClientConfig config) {
    final normalized = config.serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final credential = _resolveCredential(config);
    if (dioFactory != null) {
      return dioFactory!(normalized, credential);
    }
    final headers = <String, dynamic>{
      'Accept': 'application/json',
      'Content-Type': 'application/json',
    };
    if (credential != null && credential.isNotEmpty) {
      if (credential.startsWith('fmc_')) {
        headers['X-Client-Token'] = credential;
      } else {
        headers['X-API-Key'] = credential;
      }
    }
    return Dio(
      BaseOptions(
        baseUrl: normalized,
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 120),
        headers: headers,
      ),
    );
  }

  String? _validateServerUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) {
      return 'URL server FL tidak boleh kosong.';
    }
    if (enforceHttpsInRelease) {
      if (!trimmed.startsWith('https://')) {
        return 'Build rilis produksi mewajibkan URL server HTTPS (https://...).';
      }
    } else if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      return 'URL server harus diawali http:// atau https://.';
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null || parsed.host.isEmpty) {
      return 'Format URL server FL tidak valid.';
    }
    return null;
  }

  @override
  Future<FlServerHealthResult> checkServerConnection(
    FlClientConfig config,
  ) async {
    if (config.usePreviewSimulation && !kReleaseMode) {
      return previewFallback.checkServerConnection(config);
    }

    final normalizedUrl = config.serverUrl.trim();
    final urlError = _validateServerUrl(normalizedUrl);
    if (urlError != null) {
      return FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: 0,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        message: urlError,
      );
    }

    final dio = _createDio(config);
    final sw = Stopwatch()..start();
    try {
      final healthResp = await dio.get<dynamic>('/fl/health');
      final healthData = _asMap(healthResp.data);

      String? deviceName;
      if (devicePlatformService != null) {
        try {
          final constraints = await devicePlatformService!.getDeviceConstraints();
          deviceName = constraints.deviceName;
        } catch (_) {}
      }

      // Wajib verifikasi otentikasi & registrasi node klien (jangan telan 401/403!)
      try {
        await dio.post<dynamic>(
          '/fl/clients/register',
          data: {
            'client_id': config.nodeId,
            'clinic_label': config.clinicLabel,
            if (deviceName != null && deviceName.isNotEmpty)
              'device_name': deviceName,
            'platform': kIsWeb ? 'web' : Platform.operatingSystem,
            'app_version': AppMetadata.fullVersion,
          },
        );
      } on DioException catch (regErr) {
        sw.stop();
        final code = regErr.response?.statusCode;
        if (code == 401 || code == 403) {
          return _buildAuthFailureResult(
            statusCode: code!,
            latencyMs: sw.elapsedMilliseconds,
            healthData: healthData,
            detail: _extractDetail(regErr),
          );
        }
        rethrow;
      }

      // Ambil metadata ronde aktif agar status & kuorum sinkron
      Map<String, dynamic> roundData = const <String, dynamic>{};
      try {
        final roundResp = await dio.get<dynamic>('/fl/rounds/current');
        roundData = _asMap(roundResp.data);
      } on DioException catch (roundErr) {
        final code = roundErr.response?.statusCode;
        if (code == 401 || code == 403) {
          sw.stop();
          return _buildAuthFailureResult(
            statusCode: code!,
            latencyMs: sw.elapsedMilliseconds,
            healthData: healthData,
            detail: _extractDetail(roundErr),
          );
        }
      }

      sw.stop();
      final roundId = (roundData['round_id'] as num?)?.toInt() ??
          (healthData['current_round'] as num?)?.toInt() ??
          (healthData['current_round_id'] as num?)?.toInt() ??
          0;
      final intakePaused = healthData['intake_paused'] == true;
      final roundStatus = roundData['status']?.toString() ?? 'open';
      final connectedClients =
          (healthData['connected_clients'] as num?)?.toInt() ?? 1;
      final updatesInRound = (roundData['updates_received'] as num?)?.toInt() ??
          (healthData['pending_updates'] as num?)?.toInt();
      final minClients =
          (roundData['min_clients_per_round'] as num?)?.toInt() ??
              (healthData['min_clients_per_round'] as num?)?.toInt();
      final version = roundData['model_version']?.toString() ??
          healthData['version']?.toString() ??
          healthData['model_version']?.toString() ??
          'FedMind-FL Server';
      final strategy = healthData['strategy']?.toString() ??
          'FedAvg (Regressor Head 384D→PHQ-8)';
      final roundHp = _asMap(roundData['hyperparameters']);

      final pausedSuffix =
          intakePaused ? ' (Penerimaan pembaruan dijeda oleh operator)' : '';

      return FlServerHealthResult(
        reachable: true,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: roundId,
        serverVersion: version,
        aggregationStrategy: strategy,
        connectedClients: connectedClients,
        intakePaused: intakePaused,
        roundStatus: roundStatus,
        updatesReceivedInRound: updatesInRound,
        minClientsPerRound: minClients,
        authVerified: true,
        httpStatusCode: 200,
        serverLocalEpochs: (roundHp['local_epochs'] as num?)?.toInt(),
        serverLearningRate: (roundHp['learning_rate'] as num?)?.toDouble(),
        serverBatchSize: (roundHp['batch_size'] as num?)?.toInt(),
        serverFedProxMu: (roundHp['fedprox_mu'] as num?)?.toDouble(),
        serverMinSamples: (roundHp['min_samples_per_update'] as num?)?.toInt(),
        message:
            'Terhubung & terautentikasi ke Server FL ($normalizedUrl) • Ronde aktif #$roundId$pausedSuffix.',
      );
    } on DioException catch (e) {
      sw.stop();
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        return _buildAuthFailureResult(
          statusCode: code!,
          latencyMs: sw.elapsedMilliseconds,
          healthData: const <String, dynamic>{},
          detail: _extractDetail(e),
        );
      }
      return FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        httpStatusCode: code,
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
    if (config.usePreviewSimulation && !kReleaseMode) {
      return previewFallback.fetchAvailableRound(config);
    }

    final normalizedUrl = config.serverUrl.trim();
    final urlError = _validateServerUrl(normalizedUrl);
    if (urlError != null) {
      return FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: 0,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        message: urlError,
      );
    }

    final dio = _createDio(config);
    final sw = Stopwatch()..start();
    try {
      final roundResp = await dio.get<dynamic>('/fl/rounds/current');
      final roundData = _asMap(roundResp.data);

      int connectedClients = 1;
      bool intakePaused = false;
      try {
        final healthResp = await dio.get<dynamic>('/fl/health');
        final healthData = _asMap(healthResp.data);
        connectedClients =
            (healthData['connected_clients'] as num?)?.toInt() ?? 1;
        intakePaused = healthData['intake_paused'] == true;
      } catch (_) {}

      sw.stop();
      final roundId = (roundData['round_id'] as num?)?.toInt() ?? 0;
      final roundStatus = roundData['status']?.toString() ?? 'open';
      final modelVersion =
          roundData['model_version']?.toString() ?? 'fedmind-edge-r$roundId';
      final updatesInRound =
          (roundData['updates_received'] as num?)?.toInt() ?? 0;
      final minClients =
          (roundData['min_clients_per_round'] as num?)?.toInt() ?? 2;
      final roundHp = _asMap(roundData['hyperparameters']);

      final pausedSuffix =
          intakePaused ? ' • Intake dijeda operator' : '';
      return FlServerHealthResult(
        reachable: true,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: roundId,
        serverVersion: modelVersion,
        aggregationStrategy: 'FedAvg (Regressor Head 384D→PHQ-8)',
        connectedClients: connectedClients,
        intakePaused: intakePaused,
        roundStatus: roundStatus,
        updatesReceivedInRound: updatesInRound,
        minClientsPerRound: minClients,
        authVerified: true,
        httpStatusCode: 200,
        serverLocalEpochs: (roundHp['local_epochs'] as num?)?.toInt(),
        serverLearningRate: (roundHp['learning_rate'] as num?)?.toDouble(),
        serverBatchSize: (roundHp['batch_size'] as num?)?.toInt(),
        serverFedProxMu: (roundHp['fedprox_mu'] as num?)?.toDouble(),
        serverMinSamples: (roundHp['min_samples_per_update'] as num?)?.toInt(),
        message:
            'Ronde Global #$roundId ($modelVersion • $roundStatus) • $updatesInRound/$minClients klien telah menyetor pembaruan$pausedSuffix.',
      );
    } on DioException catch (e) {
      sw.stop();
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        return _buildAuthFailureResult(
          statusCode: code!,
          latencyMs: sw.elapsedMilliseconds,
          healthData: const <String, dynamic>{},
          detail: _extractDetail(e),
        );
      }
      return FlServerHealthResult(
        reachable: false,
        isSimulated: false,
        latencyMs: sw.elapsedMilliseconds,
        currentGlobalRound: 0,
        serverVersion: '-',
        aggregationStrategy: 'FedAvg',
        connectedClients: 0,
        httpStatusCode: code,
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
    if (config.usePreviewSimulation && !kReleaseMode) {
      return previewFallback.executeClientRound(
        config: config,
        targetRound: targetRound,
        sampleCount: sampleCount,
        baselineMae: baselineMae,
        onProgress: onProgress,
      );
    }

    final normalizedUrl = config.serverUrl.trim();
    final urlError = _validateServerUrl(normalizedUrl);
    if (urlError != null) {
      throw StateError(urlError);
    }

    final dio = _createDio(config);
    final requestedEpochs = config.localEpochs.clamp(1, 20);

    // 1. Ambil metadata ronde aktif & periksa status intake/ronde
    onProgress(
      FlTrainingProgress(
        stage: FlSyncStage.downloadingGlobalModel,
        progress: 0.08,
        currentEpoch: 0,
        totalEpochs: requestedEpochs,
        currentMae: baselineMae,
        statusMessage: 'Memeriksa ronde terbuka & mengunduh bobot global...',
      ),
    );

    final Map<String, dynamic> currentRoundData;
    try {
      final currentRoundResp = await dio.get<dynamic>('/fl/rounds/current');
      currentRoundData = _asMap(currentRoundResp.data);
    } on DioException catch (e) {
      throw StateError(_formatDioError(normalizedUrl, e));
    }

    try {
      final healthResp = await dio.get<dynamic>('/fl/health');
      final healthData = _asMap(healthResp.data);
      if (healthData['intake_paused'] == true) {
        throw StateError(
          'Penerimaan pembaruan FL sedang dijeda oleh operator server (intake_paused). Coba lagi nanti.',
        );
      }
    } on StateError {
      rethrow;
    } catch (_) {
      // Abaikan kegagalan probe sekunder /fl/health bila /fl/rounds/current berhasil
    }

    final activeServerRound =
        (currentRoundData['round_id'] as num?)?.toInt() ?? targetRound;
    final roundStatus = currentRoundData['status']?.toString() ?? 'open';
    if (roundStatus != 'open') {
      throw StateError(
        'Ronde #$activeServerRound sedang berstatus "$roundStatus" (agregasi berlangsung). '
        'Tunggu beberapa saat lalu tarik model global terbaru.',
      );
    }

    // Sinkronkan model inferensi lokal jika masih tertinggal dari activeServerRound
    int? activatedGlobalRound;
    if (activeServerRound > 0) {
      final existingBundle = await modelStorage.getActiveBundle();
      if (existingBundle == null ||
          existingBundle.roundId < activeServerRound ||
          !existingBundle.filesExistSync()) {
        onProgress(
          FlTrainingProgress(
            stage: FlSyncStage.downloadingGlobalModel,
            progress: 0.12,
            currentEpoch: 0,
            totalEpochs: requestedEpochs,
            currentMae: baselineMae,
            statusMessage:
                'Menyelaraskan model inferensi lokal ke Ronde #$activeServerRound...',
          ),
        );
        final catchUpBundle = await _activateRoundFromMap(
          dio: dio,
          roundData: currentRoundData,
          roundId: activeServerRound,
        );
        activatedGlobalRound = catchUpBundle.roundId;
      }
    }

    // 2. Muat sampel laten 384D terverifikasi klinisi dari SQLite FL lokal
    final eligibleSamples = await datasetStore.loadEligibleSamples();
    if (eligibleSamples.isEmpty) {
      throw StateError(
        'Belum ada vektor laten 384D terverifikasi di penyimpanan FL lokal. '
        'Lakukan skrining baru dan simpan verifikasi klinis PHQ-8 terlebih dahulu.',
      );
    }

    final roundHp = _asMap(currentRoundData['hyperparameters']);
    final serverMinSamples =
        (roundHp['min_samples_per_update'] as num?)?.toInt() ?? 1;
    final effectiveMinSamples =
        serverMinSamples > config.minVerifiedSamples
            ? serverMinSamples
            : config.minVerifiedSamples;
    if (eligibleSamples.length < effectiveMinSamples) {
      throw StateError(
        'Jumlah sampel laten terverifikasi (${eligibleSamples.length}) belum memenuhi '
        'syarat minimal ($effectiveMinSamples sampel, kebijakan server: $serverMinSamples).',
      );
    }

    final Map<String, dynamic> weightsData;
    try {
      final weightsResp =
          await dio.get<dynamic>('/fl/rounds/$activeServerRound/weights');
      weightsData = _asMap(weightsResp.data);
    } on DioException catch (e) {
      throw StateError(_formatDioError(normalizedUrl, e));
    }

    final globalWeights = OnDeviceFlTrainerService.decodeWeightsFromRawB64(
      _asMap(weightsData['weights']),
    );
    final baselines = _asMap(weightsData['baselines']);
    final audioBase = _toFloat32List(baselines['audio_base'], 128);
    final visualBase = _toFloat32List(baselines['visual_base'], 128);
    final textBase = _toFloat32List(baselines['text_base'], 128);

    // Hormati hyperparameter resmi dari server (dengan fallback ke config lokal)
    final serverHp = _asMap(weightsData['hyperparameters']);
    final learningRate = (serverHp['learning_rate'] as num?)?.toDouble() ??
        (roundHp['learning_rate'] as num?)?.toDouble() ??
        config.learningRate;
    final serverEpochs = (serverHp['local_epochs'] as num?)?.toInt() ??
        (roundHp['local_epochs'] as num?)?.toInt() ??
        requestedEpochs;
    final totalEpochs = serverEpochs.clamp(1, 20);
    final batchSize = (serverHp['batch_size'] as num?)?.toInt() ??
        (roundHp['batch_size'] as num?)?.toInt() ??
        8;
    final fedProxMu = (serverHp['fedprox_mu'] as num?)?.toDouble() ??
        (roundHp['fedprox_mu'] as num?)?.toDouble() ??
        0.01;

    onProgress(
      FlTrainingProgress(
        stage: FlSyncStage.trainingLocal,
        progress: 0.18,
        currentEpoch: 0,
        totalEpochs: totalEpochs,
        currentMae: baselineMae,
        statusMessage:
            'Memulai pelatihan on-device Ronde #$activeServerRound (${eligibleSamples.length} kasus, $totalEpochs epoch, LR=${learningRate.toStringAsFixed(4)})...',
      ),
    );

    // 3. Pelatihan lokal on-device di background Isolate (Exact autodiff + AdamW + FedProx + Secure DP)
    final trainResult = await trainer.trainLocalInBackground(
      initialWeights: globalWeights,
      samples: eligibleSamples,
      audioBase: audioBase,
      visualBase: visualBase,
      textBase: textBase,
      localEpochs: totalEpochs,
      learningRate: learningRate,
      batchSize: batchSize,
      fedProxMu: fedProxMu,
      differentialPrivacyEnabled: config.differentialPrivacyEnabled,
      dpClipNorm: config.dpClipNorm,
      dpNoiseMultiplier: config.dpNoiseMultiplier,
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

    final Map<String, dynamic> updateData;
    try {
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
      updateData = _asMap(updateResp.data);
    } on DioException catch (e) {
      throw StateError(_formatDioError(normalizedUrl, e));
    }

    await datasetStore.markSamplesTrained(
      eligibleSamples.map((s) => s.screeningId).toList(),
      activeServerRound,
    );

    final autoAggregated = updateData['auto_aggregated'] == true;
    final aggregationQueued = updateData['aggregation_queued'] == true;
    final newRoundId = (updateData['new_round_id'] as num?)?.toInt();

    // 5. Tangani hasil sinkronisasi: sync auto-aggregate, async aggregation_queued, atau waiting quorum
    int reportedRoundNumber = activeServerRound;
    String itemStatus = 'submitted_waiting';
    bool queuedRemaining = false;
    String statusNote =
        'Pembaruan Ronde #$activeServerRound diterima server (${updateData['updates_received_in_round']}/${updateData['min_clients_per_round']} klien). Menunggu kuorum klinik lain.';

    if (autoAggregated && newRoundId != null) {
      reportedRoundNumber = newRoundId;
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
      final bundle = await _activateRoundFromMap(
        dio: dio,
        roundData: nextRoundData,
        roundId: newRoundId,
      );
      activatedGlobalRound = bundle.roundId;
      itemStatus = 'aggregated_synced';
      statusNote =
          'Ronde #$activeServerRound diagregasi → Model Global Ronde #$newRoundId aktif di perangkat.';
    } else if (aggregationQueued) {
      onProgress(
        FlTrainingProgress(
          stage: FlSyncStage.downloadingGlobalModel,
          progress: 0.88,
          currentEpoch: totalEpochs,
          totalEpochs: totalEpochs,
          currentMae: double.parse(trainResult.finalMae.toStringAsFixed(2)),
          statusMessage:
              'Kuorum Ronde #$activeServerRound tercapai! Menunggu worker agregasi server menerbitkan ronde baru...',
        ),
      );

      final readyRoundData = await _pollForNextOpenRound(
        dio: dio,
        completedRoundId: activeServerRound,
      );
      if (readyRoundData != null) {
        final nextRid = (readyRoundData['round_id'] as num).toInt();
        final bundle = await _activateRoundFromMap(
          dio: dio,
          roundData: readyRoundData,
          roundId: nextRid,
        );
        activatedGlobalRound = bundle.roundId;
        reportedRoundNumber = bundle.roundId;
        itemStatus = 'aggregated_synced';
        statusNote =
            'Agregasi latar selesai → Model Global Ronde #${bundle.roundId} aktif di perangkat.';
      } else {
        queuedRemaining = true;
        itemStatus = 'aggregation_queued';
        statusNote =
            'Pembaruan diterima & agregasi sedang diproses di server. Gunakan "Cek Ronde" / "Tarik Model Global" sebentar lagi.';
      }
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
      roundNumber: reportedRoundNumber,
      completedAt: DateTime.now().toUtc(),
      samplesUsed: trainResult.samplesUsed,
      localEpochs: trainResult.epochsCompleted,
      maeBefore: maeBefore,
      maeAfter: maeAfter,
      deltaPayloadKb: trainResult.payloadSizeKb,
      dpApplied: trainResult.dpApplied,
      isSimulated: false,
      status: itemStatus,
      activatedGlobalRound: activatedGlobalRound,
      aggregationQueued: queuedRemaining,
    );
  }

  /// Mengunduh dan mengaktifkan bundel ONNX ronde terbaru tanpa melatih terlebih dahulu.
  @override
  Future<FlActiveModelBundle?> pullLatestGlobalModel(
    FlClientConfig config, {
    void Function(FlTrainingProgress progress)? onProgress,
  }) async {
    if (config.usePreviewSimulation && !kReleaseMode) {
      return previewFallback.pullLatestGlobalModel(config, onProgress: onProgress);
    }

    final normalizedUrl = config.serverUrl.trim();
    final urlError = _validateServerUrl(normalizedUrl);
    if (urlError != null) {
      throw StateError(urlError);
    }

    final dio = _createDio(config);
    onProgress?.call(
      const FlTrainingProgress(
        stage: FlSyncStage.checkingRound,
        progress: 0.25,
        statusMessage: 'Memeriksa versi model global terbaru di server...',
      ),
    );

    final Map<String, dynamic> roundData;
    try {
      final roundResp = await dio.get<dynamic>('/fl/rounds/current');
      roundData = _asMap(roundResp.data);
    } on DioException catch (e) {
      throw StateError(_formatDioError(normalizedUrl, e));
    }

    final serverRoundId = (roundData['round_id'] as num).toInt();
    final existingBundle = await modelStorage.getActiveBundle();
    if (existingBundle != null &&
        existingBundle.roundId >= serverRoundId &&
        existingBundle.filesExistSync()) {
      onProgress?.call(
        FlTrainingProgress(
          stage: FlSyncStage.synced,
          progress: 1.0,
          statusMessage:
              'Perangkat sudah memakai model global terbaru (Ronde #$serverRoundId).',
        ),
      );
      return existingBundle;
    }

    onProgress?.call(
      FlTrainingProgress(
        stage: FlSyncStage.downloadingGlobalModel,
        progress: 0.65,
        statusMessage:
            'Mengunduh & memverifikasi SHA-256 model global Ronde #$serverRoundId...',
      ),
    );

    final bundle = await _activateRoundFromMap(
      dio: dio,
      roundData: roundData,
      roundId: serverRoundId,
    );

    onProgress?.call(
      FlTrainingProgress(
        stage: FlSyncStage.synced,
        progress: 1.0,
        statusMessage:
            'Model Global Ronde #${bundle.roundId} (${bundle.modelVersion}) berhasil diaktifkan.',
      ),
    );
    return bundle;
  }

  Future<FlActiveModelBundle> _activateRoundFromMap({
    required Dio dio,
    required Map<String, dynamic> roundData,
    required int roundId,
  }) async {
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

  Future<Map<String, dynamic>?> _pollForNextOpenRound({
    required Dio dio,
    required int completedRoundId,
  }) async {
    for (int attempt = 0; attempt < maxAsyncPollAttempts; attempt++) {
      if (asyncPollInterval > Duration.zero) {
        await Future<void>.delayed(asyncPollInterval);
      }
      try {
        final resp = await dio.get<dynamic>('/fl/rounds/current');
        final data = _asMap(resp.data);
        final rid = (data['round_id'] as num?)?.toInt() ?? 0;
        final st = data['status']?.toString() ?? '';
        if (rid > completedRoundId && st == 'open') {
          return data;
        }
      } catch (_) {
        // Lanjutkan polling hingga batas percobaan habis
      }
    }
    return null;
  }

  static FlServerHealthResult _buildAuthFailureResult({
    required int statusCode,
    required int latencyMs,
    required Map<String, dynamic> healthData,
    String? detail,
  }) {
    final isRevoked = statusCode == 403;
    final roundId = (healthData['current_round'] as num?)?.toInt() ??
        (healthData['current_round_id'] as num?)?.toInt() ??
        0;
    final version = healthData['version']?.toString() ??
        healthData['model_version']?.toString() ??
        '-';
    final message = isRevoked
        ? 'Akses perangkat/token klinik ditolak atau telah dicabut administrator (HTTP 403). '
            '${detail ?? 'Hubungi operator server FL.'}'
        : 'Autentikasi gagal (HTTP 401): masukkan Token Perangkat Klinik (fmc_...) yang valid dari konsol operator. '
            '${detail ?? ''}';

    return FlServerHealthResult(
      reachable: false,
      isSimulated: false,
      latencyMs: latencyMs,
      currentGlobalRound: roundId,
      serverVersion: version,
      aggregationStrategy:
          healthData['strategy']?.toString() ?? 'FedAvg (Regressor Head 384D→PHQ-8)',
      connectedClients: (healthData['connected_clients'] as num?)?.toInt() ?? 0,
      intakePaused: healthData['intake_paused'] == true,
      authVerified: false,
      isUnauthorized: statusCode == 401,
      isRevoked: isRevoked,
      httpStatusCode: statusCode,
      message: message.trim(),
    );
  }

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

  static String? _extractDetail(DioException e) {
    final data = e.response?.data;
    if (data is Map) {
      return data['detail']?.toString();
    }
    return null;
  }

  static String _formatDioError(String baseUrl, DioException e) {
    final statusCode = e.response?.statusCode;
    final detail = _extractDetail(e);
    if (statusCode == 401) {
      return 'Token klinik tidak valid atau hilang (HTTP 401). Periksa Token Perangkat (fmc_...).';
    }
    if (statusCode == 403) {
      return 'Kredensial klinik dicabut atau ID node tidak cocok dengan token (HTTP 403).';
    }
    if (statusCode == 409) {
      return 'Ronde berubah atau sedang diagregasi di server (HTTP 409): ${detail ?? 'Silakan Cek Ronde & coba lagi.'}';
    }
    if (statusCode == 422) {
      return 'Pembaruan bobot ditolak guardrail server (HTTP 422): ${detail ?? 'Periksa jumlah sampel atau delta L2.'}';
    }
    if (statusCode == 503) {
      return 'Layanan FL sementara dijeda oleh operator server (HTTP 503): ${detail ?? 'Coba lagi nanti.'}';
    }
    if (statusCode != null && detail != null) {
      return 'Server FL error ($statusCode): $detail';
    }
    if (statusCode != null) {
      return 'Server FL merespons status HTTP $statusCode di $baseUrl.';
    }
    return 'Server FL belum merespons di $baseUrl (${e.type.name}). '
        'Pastikan server aktif dan dapat dijangkau.';
  }
}
