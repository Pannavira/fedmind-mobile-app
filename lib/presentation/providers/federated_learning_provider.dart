import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../core/services/fl_client_state_store.dart';
import '../../core/services/fl_device_platform_service.dart';
import '../../core/services/fl_local_dataset_store.dart';
import '../../core/services/fl_model_storage_service.dart';
import '../../data/models/federated_learning_models.dart';
import '../../data/models/screening_models.dart';
import '../../data/repositories/federated_learning_repository.dart';

/// Provider terpusat untuk manajemen UI, persistensi konfigurasi/token,
/// guardrail perangkat, dan siklus klien Federated Learning.
class FederatedLearningProvider extends ChangeNotifier {
  final FederatedLearningRepository repository;
  final FlClientStateStore? stateStore;
  final FlModelStorageService? modelStorage;
  final FlLocalDatasetStore? datasetStore;
  final FlDevicePlatformService? devicePlatformService;

  FederatedLearningProvider({
    FederatedLearningRepository? repository,
    FlClientConfig? initialConfig,
    this.stateStore,
    this.modelStorage,
    this.datasetStore,
    this.devicePlatformService,
  })  : repository = repository ?? PreviewFederatedLearningRepository(),
        _config = initialConfig ?? const FlClientConfig(),
        _hasExplicitInitialConfig = initialConfig != null {
    _connectionStatus = _config.usePreviewSimulation
        ? FlConnectionStatus.simulatedReady
        : FlConnectionStatus.disconnected;
  }

  /// Lookup aman agar widget/screen yang dipasang di test lama tanpa provider ini
  /// tetap berjalan tanpa ProviderNotFoundException.
  static FederatedLearningProvider? maybeOf(
    BuildContext context, {
    bool listen = true,
  }) {
    try {
      return Provider.of<FederatedLearningProvider>(context, listen: listen);
    } on ProviderNotFoundException {
      return null;
    }
  }

  final bool _hasExplicitInitialConfig;
  Future<void>? _initFuture;
  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;

  FlClientConfig _config;
  FlClientConfig get config => _config;

  late FlConnectionStatus _connectionStatus;
  FlConnectionStatus get connectionStatus => _connectionStatus;

  FlGlobalModelInfo _modelInfo = const FlGlobalModelInfo();
  FlGlobalModelInfo get modelInfo => _modelInfo;

  FlLocalDatasetSummary _datasetSummary = const FlLocalDatasetSummary();
  FlLocalDatasetSummary get datasetSummary => _datasetSummary;

  FlTrainingProgress _progress = const FlTrainingProgress();
  FlTrainingProgress get progress => _progress;

  final List<FlRoundHistoryItem> _roundHistory = [];
  List<FlRoundHistoryItem> get roundHistory => List.unmodifiable(_roundHistory);

  int? _lastLatencyMs;
  int? get lastLatencyMs => _lastLatencyMs;

  String? _lastConnectionMessage;
  String? get lastConnectionMessage => _lastConnectionMessage;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  int _trainedSamplesCounter = 0;
  int? _storeEligibleCount;

  bool get isBusy => _progress.stage.isBusy;

  bool get hasMinimumSamples =>
      _datasetSummary.eligibleForFlCount >= _config.minVerifiedSamples;

  bool get canStartTrainingRound {
    if (isBusy) return false;
    if (!_config.participationEnabled) return false;
    if (!hasMinimumSamples) return false;
    if (!_config.usePreviewSimulation) {
      if (_connectionStatus != FlConnectionStatus.connected) return false;
      if (_modelInfo.intakePaused) return false;
    }
    return true;
  }

  double get readinessFraction {
    if (_config.minVerifiedSamples <= 0) return 1.0;
    return (_datasetSummary.eligibleForFlCount / _config.minVerifiedSamples)
        .clamp(0.0, 1.0);
  }

  /// Memuat konfigurasi tersimpan, token perangkat dari Android Keystore,
  /// riwayat ronde FL, bundel model aktif, dan kesiapan dataset lokal.
  Future<void> initialize() {
    _initFuture ??= _initializeInternal();
    return _initFuture!;
  }

  Future<void> _initializeInternal() async {
    if (_isInitialized) return;

    FlClientConfig loadedConfig = _config;

    // 1. Muat konfigurasi non-rahasia dari SQLite atau buat nodeId unik baru
    if (stateStore != null) {
      try {
        final persisted = await stateStore!.loadConfig();
        if (persisted != null) {
          loadedConfig = persisted;
        } else {
          if (!_hasExplicitInitialConfig &&
              loadedConfig.nodeId == 'CLINIC-NODE-01') {
            loadedConfig = loadedConfig.copyWith(
              nodeId: FlClientStateStore.generateUniqueNodeId(),
            );
          }
          await stateStore!.saveConfig(loadedConfig);
        }
      } catch (_) {
        // Aman saat widget test berjalan tanpa sqflite ffi
      }

      try {
        final history = await stateStore!.loadRoundHistory(limit: 50);
        if (history.isNotEmpty) {
          _roundHistory
            ..clear()
            ..addAll(history);
        }
      } catch (_) {}
    }

    // 2. Muat token per-klinik dari Android Keystore (terenkripsi AES-256-GCM)
    if (devicePlatformService != null) {
      try {
        final token = await devicePlatformService!.readClientToken();
        if (token != null && token.isNotEmpty) {
          loadedConfig = loadedConfig.copyWith(clientToken: token);
        }
      } catch (_) {}
    }

    _config = loadedConfig;
    _connectionStatus = _config.usePreviewSimulation
        ? FlConnectionStatus.simulatedReady
        : FlConnectionStatus.disconnected;

    // 3. Hidrasi bundel model global aktif dari penyimpanan lokal
    if (modelStorage != null) {
      try {
        final bundle = await modelStorage!.getActiveBundle();
        if (bundle != null && bundle.filesExistSync()) {
          _modelInfo = _modelInfo.copyWith(
            activeRound: bundle.roundId,
            modelVersion: bundle.modelVersion,
            checkpointSource:
                'FedAvg Synced Head (Round #${bundle.roundId})',
            lastSyncedAt: bundle.downloadedAt,
          );
        }
      } catch (_) {}
    }

    // 4. Sinkronkan jumlah sampel laten 384D terverifikasi dari SQLite FL lokal
    await refreshDatasetStoreCount(notify: false);

    _isInitialized = true;
    notifyListeners();
  }

  Future<void> refreshDatasetStoreCount({bool notify = true}) async {
    if (datasetStore == null) return;
    try {
      final count = await datasetStore!.countEligibleSamples();
      _storeEligibleCount = count;
      _datasetSummary = FlLocalDatasetSummary(
        totalRealSessions: _datasetSummary.totalRealSessions,
        verifiedRealSessions: _datasetSummary.verifiedRealSessions,
        eligibleForFlCount: count,
        excludedArtifactOrOptOutCount:
            _datasetSummary.excludedArtifactOrOptOutCount,
        simulationSessionsExcluded: _datasetSummary.simulationSessionsExcluded,
        alreadyTrainedCount: _trainedSamplesCounter.clamp(0, count),
      );
      if (notify) notifyListeners();
    } catch (_) {
      // Abaikan bila SQLite belum tersedia (mis. di widget test)
    }
  }

  /// Sinkronkan ringkasan dataset lokal yang siap latih dari riwayat skrining SQLite.
  void syncDatasetFromHistory(
    List<ScreeningSummaryItem> historyItems, {
    bool notify = true,
  }) {
    int totalReal = 0;
    int verifiedReal = 0;
    int eligibleFromHistory = 0;
    int excludedArtifactOrOptOut = 0;
    int simulations = 0;

    for (final item in historyItems) {
      if (item.isSimulation) {
        simulations++;
        continue;
      }
      totalReal++;
      if (!item.isVerified || item.groundTruthPhq8 == null) {
        continue;
      }
      verifiedReal++;
      final isArtifact = item.concordanceStatus?.toLowerCase() == 'artifact';
      if (isArtifact || !item.includeInFlTraining) {
        excludedArtifactOrOptOut++;
      } else {
        eligibleFromHistory++;
      }
    }

    final effectiveEligible = _storeEligibleCount ?? eligibleFromHistory;

    final nextSummary = FlLocalDatasetSummary(
      totalRealSessions: totalReal,
      verifiedRealSessions: verifiedReal,
      eligibleForFlCount: effectiveEligible,
      excludedArtifactOrOptOutCount: excludedArtifactOrOptOut,
      simulationSessionsExcluded: simulations,
      alreadyTrainedCount: _trainedSamplesCounter.clamp(0, effectiveEligible),
    );

    if (nextSummary.totalRealSessions == _datasetSummary.totalRealSessions &&
        nextSummary.verifiedRealSessions ==
            _datasetSummary.verifiedRealSessions &&
        nextSummary.eligibleForFlCount == _datasetSummary.eligibleForFlCount &&
        nextSummary.excludedArtifactOrOptOutCount ==
            _datasetSummary.excludedArtifactOrOptOutCount &&
        nextSummary.simulationSessionsExcluded ==
            _datasetSummary.simulationSessionsExcluded &&
        nextSummary.alreadyTrainedCount == _datasetSummary.alreadyTrainedCount) {
      if (datasetStore != null) {
        refreshDatasetStoreCount(notify: true);
      }
      return;
    }

    _datasetSummary = nextSummary;
    if (notify) {
      notifyListeners();
    }
    if (datasetStore != null) {
      refreshDatasetStoreCount(notify: true);
    }
  }

  Future<void> _persistConfig(FlClientConfig cfg) async {
    if (stateStore == null) return;
    try {
      await stateStore!.saveConfig(cfg);
    } catch (_) {}
  }

  void updateConfig(FlClientConfig updated) {
    final modeChanged =
        updated.usePreviewSimulation != _config.usePreviewSimulation ||
            updated.serverUrl != _config.serverUrl ||
            updated.clientToken != _config.clientToken ||
            updated.nodeId != _config.nodeId;
    _config = updated;
    if (modeChanged) {
      _connectionStatus = updated.usePreviewSimulation
          ? FlConnectionStatus.simulatedReady
          : FlConnectionStatus.disconnected;
      _lastConnectionMessage = null;
      _lastLatencyMs = null;
    }
    _errorMessage = null;
    _persistConfig(updated);
    notifyListeners();
  }

  void setParticipationEnabled(bool enabled) {
    updateConfig(_config.copyWith(participationEnabled: enabled));
  }

  void setWifiOnly(bool wifiOnly) {
    updateConfig(_config.copyWith(wifiOnly: wifiOnly));
  }

  void setChargingOnly(bool chargingOnly) {
    updateConfig(_config.copyWith(chargingOnly: chargingOnly));
  }

  void setDifferentialPrivacyEnabled(bool enabled) {
    updateConfig(_config.copyWith(differentialPrivacyEnabled: enabled));
  }

  void setLocalEpochs(int epochs) {
    updateConfig(_config.copyWith(localEpochs: epochs.clamp(1, 10)));
  }

  void setMinVerifiedSamples(int count) {
    updateConfig(_config.copyWith(minVerifiedSamples: count.clamp(1, 20)));
  }

  void setUsePreviewSimulation(bool enabled) {
    updateConfig(_config.copyWith(usePreviewSimulation: enabled));
  }

  Future<void> updateServerIdentity({
    required String serverUrl,
    required String nodeId,
    String? clinicLabel,
    String? clientToken,
    bool clearClientToken = false,
  }) async {
    final trimmedToken = clientToken?.trim();
    final shouldUpdateToken = clearClientToken || clientToken != null;

    if (devicePlatformService != null && shouldUpdateToken) {
      if (clearClientToken || trimmedToken == null || trimmedToken.isEmpty) {
        await devicePlatformService!.deleteClientToken();
      } else {
        await devicePlatformService!.saveClientToken(trimmedToken);
      }
    }

    updateConfig(
      _config.copyWith(
        serverUrl: serverUrl.trim(),
        nodeId: nodeId.trim().isEmpty ? _config.nodeId : nodeId.trim(),
        clinicLabel: clinicLabel?.trim().isNotEmpty == true
            ? clinicLabel!.trim()
            : _config.clinicLabel,
        clientToken:
            (trimmedToken != null && trimmedToken.isNotEmpty) ? trimmedToken : null,
        clearClientToken:
            clearClientToken || (clientToken != null && (trimmedToken == null || trimmedToken.isEmpty)),
      ),
    );
  }

  void _applyHealthResultToState(FlServerHealthResult result) {
    _lastLatencyMs = result.latencyMs;
    _lastConnectionMessage = result.message;

    if (result.reachable) {
      _connectionStatus = result.isSimulated
          ? FlConnectionStatus.simulatedReady
          : FlConnectionStatus.connected;
      _modelInfo = _modelInfo.copyWith(
        availableServerRound: result.currentGlobalRound,
        serverRoundStatus: result.roundStatus,
        intakePaused: result.intakePaused,
        pendingUpdatesInRound:
            result.updatesReceivedInRound ?? _modelInfo.pendingUpdatesInRound,
        minClientsPerRound:
            result.minClientsPerRound ?? _modelInfo.minClientsPerRound,
        aggregationStrategy: result.aggregationStrategy,
        activeParticipants: result.connectedClients,
        serverLocalEpochs: result.serverLocalEpochs,
        serverLearningRate: result.serverLearningRate,
        serverBatchSize: result.serverBatchSize,
        serverFedProxMu: result.serverFedProxMu,
        serverMinSamples: result.serverMinSamples,
      );
      _progress = FlTrainingProgress(
        stage: FlSyncStage.idle,
        progress: 0.0,
        statusMessage: result.message,
      );
    } else {
      if (result.isRevoked) {
        _connectionStatus = FlConnectionStatus.revoked;
      } else if (result.isUnauthorized) {
        _connectionStatus = FlConnectionStatus.authRequired;
      } else {
        _connectionStatus = FlConnectionStatus.unreachable;
      }
      _errorMessage = result.message;
      _progress = FlTrainingProgress(
        stage: FlSyncStage.error,
        progress: 0.0,
        statusMessage: result.message,
      );
    }
  }

  /// Menguji koneksi & autentikasi token ke Aggregator Server FL.
  Future<bool> testServerConnection() async {
    if (isBusy) return false;

    _connectionStatus = FlConnectionStatus.connecting;
    _errorMessage = null;
    _progress = const FlTrainingProgress(
      stage: FlSyncStage.checkingConnection,
      progress: 0.35,
      statusMessage: 'Menghubungi & memverifikasi token di Aggregator Server FL...',
    );
    notifyListeners();

    try {
      final result = await repository.checkServerConnection(_config);
      _applyHealthResultToState(result);
      notifyListeners();
      return result.reachable;
    } catch (e) {
      _connectionStatus = FlConnectionStatus.unreachable;
      _errorMessage = 'Gagal menguji koneksi server FL: $e';
      _progress = FlTrainingProgress(
        stage: FlSyncStage.error,
        progress: 0.0,
        statusMessage: _errorMessage!,
      );
      notifyListeners();
      return false;
    }
  }

  /// Memeriksa ketersediaan ronde global terbaru dari server.
  Future<void> checkForGlobalRound() async {
    if (isBusy) return;

    _errorMessage = null;
    _progress = const FlTrainingProgress(
      stage: FlSyncStage.checkingRound,
      progress: 0.45,
      statusMessage: 'Memeriksa ketersediaan ronde global terbaru...',
    );
    notifyListeners();

    try {
      final result = await repository.fetchAvailableRound(_config);
      _applyHealthResultToState(result);
      if (result.reachable) {
        _progress = FlTrainingProgress(
          stage: FlSyncStage.idle,
          progress: 0.0,
          statusMessage: result.message,
        );
      }
    } catch (e) {
      _errorMessage = 'Gagal memeriksa ronde global: $e';
      _progress = FlTrainingProgress(
        stage: FlSyncStage.error,
        progress: 0.0,
        statusMessage: _errorMessage!,
      );
    }

    notifyListeners();
  }

  /// Menarik & mengaktifkan model global terbaru tanpa melatih terlebih dahulu
  /// (digunakan saat ronde diagregasi oleh klinik lain atau setelah polling asinkron).
  Future<bool> pullGlobalModelUpdate() async {
    if (isBusy) return false;

    if (!_config.usePreviewSimulation && devicePlatformService != null) {
      final constraints = await devicePlatformService!.getDeviceConstraints();
      if (constraints.platformSupported &&
          _config.wifiOnly &&
          !constraints.isWifi) {
        _errorMessage =
            'Unduhan model ditunda: kebijakan "Hanya via Wi-Fi" aktif. Hubungkan perangkat ke Wi-Fi terlebih dahulu.';
        notifyListeners();
        return false;
      }
    }

    _errorMessage = null;
    try {
      final bundle = await repository.pullLatestGlobalModel(
        _config,
        onProgress: (p) {
          _progress = p;
          notifyListeners();
        },
      );
      if (bundle != null) {
        _modelInfo = _modelInfo.copyWith(
          activeRound: bundle.roundId,
          availableServerRound: bundle.roundId,
          serverRoundStatus: 'open',
          modelVersion: bundle.modelVersion,
          checkpointSource: 'FedAvg Synced Head (Round #${bundle.roundId})',
          lastSyncedAt: bundle.downloadedAt,
        );
      }
      notifyListeners();
      return true;
    } catch (e) {
      _errorMessage = 'Gagal menarik model global: $e';
      _progress = FlTrainingProgress(
        stage: FlSyncStage.error,
        progress: 0.0,
        statusMessage: _errorMessage!,
      );
      notifyListeners();
      return false;
    }
  }

  /// Menjalankan pelatihan lokal on-device dan sinkronisasi delta bobot (ΔW).
  Future<bool> runLocalTrainingAndSync({int? overrideSampleCount}) async {
    if (isBusy) return false;

    if (!_config.participationEnabled) {
      _errorMessage =
          'Partisipasi Federated Learning sedang dinonaktifkan pada pengaturan.';
      notifyListeners();
      return false;
    }

    final effectiveSamples =
        overrideSampleCount ?? _datasetSummary.eligibleForFlCount;
    if (effectiveSamples < _config.minVerifiedSamples) {
      _errorMessage =
          'Minimal ${_config.minVerifiedSamples} kasus terverifikasi diperlukan sebelum pelatihan lokal (saat ini: $effectiveSamples).';
      notifyListeners();
      return false;
    }

    if (!_config.usePreviewSimulation &&
        _connectionStatus != FlConnectionStatus.connected) {
      _errorMessage =
          'Hubungkan & verifikasi token ke Aggregator Server FL terlebih dahulu.';
      notifyListeners();
      return false;
    }

    if (!_config.usePreviewSimulation && _modelInfo.intakePaused) {
      _errorMessage =
          'Penerimaan pembaruan FL sedang dijeda oleh operator server. Coba lagi nanti.';
      notifyListeners();
      return false;
    }

    // Penegakan guardrail perangkat nyata (Wi-Fi & Mengisi Daya)
    if (!_config.usePreviewSimulation && devicePlatformService != null) {
      final constraints = await devicePlatformService!.getDeviceConstraints();
      if (constraints.platformSupported) {
        if (_config.wifiOnly && !constraints.isWifi) {
          _errorMessage =
              'Pelatihan & unggah FL ditunda: kebijakan "Hanya Sinkronisasi via Wi-Fi" aktif. Hubungkan ke Wi-Fi terlebih dahulu.';
          notifyListeners();
          return false;
        }
        if (_config.chargingOnly && !constraints.isCharging) {
          _errorMessage =
              'Pelatihan lokal ditunda: kebijakan "Hanya Latih saat Mengisi Daya" aktif. Hubungkan pengisi daya terlebih dahulu.';
          notifyListeners();
          return false;
        }
      }
    }

    _errorMessage = null;
    final targetRound = _config.usePreviewSimulation
        ? (_modelInfo.availableServerRound ?? (_modelInfo.activeRound + 1))
        : (_modelInfo.availableServerRound ?? _modelInfo.activeRound);

    final startingMae = _roundHistory.isNotEmpty
        ? _roundHistory.first.maeAfter
        : 2.84;

    try {
      final completed = await repository.executeClientRound(
        config: _config,
        targetRound: targetRound,
        sampleCount: effectiveSamples,
        baselineMae: startingMae,
        onProgress: (p) {
          _progress = p;
          notifyListeners();
        },
      );

      _roundHistory.insert(0, completed);
      if (stateStore != null) {
        try {
          await stateStore!.appendRoundHistory(completed);
        } catch (_) {}
      }

      _trainedSamplesCounter = effectiveSamples;
      _datasetSummary = FlLocalDatasetSummary(
        totalRealSessions: _datasetSummary.totalRealSessions,
        verifiedRealSessions: _datasetSummary.verifiedRealSessions,
        eligibleForFlCount: _datasetSummary.eligibleForFlCount,
        excludedArtifactOrOptOutCount:
            _datasetSummary.excludedArtifactOrOptOutCount,
        simulationSessionsExcluded: _datasetSummary.simulationSessionsExcluded,
        alreadyTrainedCount: effectiveSamples,
      );

      if (completed.isSimulated) {
        _modelInfo = _modelInfo.copyWith(
          activeRound: targetRound,
          availableServerRound: targetRound,
          modelVersion: 'v3.0.$targetRound-fl',
          checkpointSource: 'Preview Synced Head (Round #$targetRound)',
          lastSyncedAt: completed.completedAt,
        );
      } else if (completed.activatedGlobalRound != null) {
        final newActiveRound = completed.activatedGlobalRound!;
        _modelInfo = _modelInfo.copyWith(
          activeRound: newActiveRound,
          availableServerRound: newActiveRound,
          serverRoundStatus: completed.aggregationQueued ? 'aggregating' : 'open',
          modelVersion:
              'fedmind-edge-r${newActiveRound.toString().padLeft(4, '0')}',
          checkpointSource: 'FedAvg Synced Head (Round #$newActiveRound)',
          lastSyncedAt: completed.completedAt,
        );
      } else if (completed.aggregationQueued) {
        _modelInfo = _modelInfo.copyWith(
          serverRoundStatus: 'aggregating',
        );
      }

      await refreshDatasetStoreCount(notify: false);
      notifyListeners();
      return true;
    } catch (e) {
      _errorMessage = 'Gagal menjalankan ronde pelatihan lokal: $e';
      _progress = FlTrainingProgress(
        stage: FlSyncStage.error,
        progress: 0.0,
        statusMessage: _errorMessage!,
      );
      notifyListeners();
      return false;
    }
  }

  void clearError() {
    _errorMessage = null;
    if (_progress.stage == FlSyncStage.error) {
      _progress = const FlTrainingProgress();
    }
    notifyListeners();
  }
}
