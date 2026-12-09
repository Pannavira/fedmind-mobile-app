import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../data/models/federated_learning_models.dart';
import '../../data/models/screening_models.dart';
import '../../data/repositories/federated_learning_repository.dart';

/// Provider terpusat untuk manajemen UI & siklus klien Federated Learning.
class FederatedLearningProvider extends ChangeNotifier {
  final FederatedLearningRepository repository;

  FederatedLearningProvider({
    FederatedLearningRepository? repository,
    FlClientConfig? initialConfig,
  })  : repository = repository ?? PreviewFederatedLearningRepository(),
        _config = initialConfig ?? const FlClientConfig();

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

  FlClientConfig _config;
  FlClientConfig get config => _config;

  FlConnectionStatus _connectionStatus = FlConnectionStatus.simulatedReady;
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

  bool get isBusy => _progress.stage.isBusy;

  bool get hasMinimumSamples =>
      _datasetSummary.eligibleForFlCount >= _config.minVerifiedSamples;

  bool get canStartTrainingRound {
    if (isBusy) return false;
    if (!_config.participationEnabled) return false;
    if (!hasMinimumSamples) return false;
    if (!_config.usePreviewSimulation &&
        _connectionStatus != FlConnectionStatus.connected) {
      return false;
    }
    return true;
  }

  double get readinessFraction {
    if (_config.minVerifiedSamples <= 0) return 1.0;
    return (_datasetSummary.eligibleForFlCount / _config.minVerifiedSamples)
        .clamp(0.0, 1.0);
  }

  /// Sinkronkan ringkasan dataset lokal yang siap latih dari riwayat skrining SQLite.
  void syncDatasetFromHistory(
    List<ScreeningSummaryItem> historyItems, {
    bool notify = true,
  }) {
    int totalReal = 0;
    int verifiedReal = 0;
    int eligible = 0;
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
        eligible++;
      }
    }

    final nextSummary = FlLocalDatasetSummary(
      totalRealSessions: totalReal,
      verifiedRealSessions: verifiedReal,
      eligibleForFlCount: eligible,
      excludedArtifactOrOptOutCount: excludedArtifactOrOptOut,
      simulationSessionsExcluded: simulations,
      alreadyTrainedCount: _trainedSamplesCounter.clamp(0, eligible),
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
      return;
    }

    _datasetSummary = nextSummary;
    if (notify) {
      notifyListeners();
    }
  }

  void updateConfig(FlClientConfig updated) {
    final modeChanged =
        updated.usePreviewSimulation != _config.usePreviewSimulation ||
            updated.serverUrl != _config.serverUrl;
    _config = updated;
    if (modeChanged) {
      _connectionStatus = updated.usePreviewSimulation
          ? FlConnectionStatus.simulatedReady
          : FlConnectionStatus.disconnected;
      _lastConnectionMessage = null;
      _lastLatencyMs = null;
    }
    _errorMessage = null;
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

  void updateServerIdentity({
    required String serverUrl,
    required String nodeId,
    String? clinicLabel,
  }) {
    updateConfig(
      _config.copyWith(
        serverUrl: serverUrl.trim(),
        nodeId: nodeId.trim().isEmpty ? _config.nodeId : nodeId.trim(),
        clinicLabel: clinicLabel?.trim().isNotEmpty == true
            ? clinicLabel!.trim()
            : _config.clinicLabel,
      ),
    );
  }

  /// Menguji koneksi ke Aggregator Server FL.
  Future<bool> testServerConnection() async {
    if (isBusy) return false;

    _connectionStatus = FlConnectionStatus.connecting;
    _errorMessage = null;
    _progress = const FlTrainingProgress(
      stage: FlSyncStage.checkingConnection,
      progress: 0.35,
      statusMessage: 'Menghubungi Aggregator Server FL...',
    );
    notifyListeners();

    try {
      final result = await repository.checkServerConnection(_config);
      _lastLatencyMs = result.latencyMs;
      _lastConnectionMessage = result.message;

      if (result.reachable) {
        _connectionStatus = result.isSimulated
            ? FlConnectionStatus.simulatedReady
            : FlConnectionStatus.connected;
        final nextAvailableRound = result.currentGlobalRound > _modelInfo.activeRound
            ? result.currentGlobalRound
            : _modelInfo.activeRound + 1;
        _modelInfo = _modelInfo.copyWith(
          availableServerRound: nextAvailableRound,
          aggregationStrategy: result.aggregationStrategy,
          activeParticipants: result.connectedClients,
        );
        _progress = FlTrainingProgress(
          stage: FlSyncStage.idle,
          progress: 0.0,
          statusMessage: result.message,
        );
      } else {
        _connectionStatus = FlConnectionStatus.unreachable;
        _errorMessage = result.message;
        _progress = FlTrainingProgress(
          stage: FlSyncStage.error,
          progress: 0.0,
          statusMessage: result.message,
        );
      }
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
      _lastLatencyMs = result.latencyMs;
      _lastConnectionMessage = result.message;

      if (result.reachable) {
        _connectionStatus = result.isSimulated
            ? FlConnectionStatus.simulatedReady
            : FlConnectionStatus.connected;
        final serverRound = result.currentGlobalRound > _modelInfo.activeRound
            ? result.currentGlobalRound
            : _modelInfo.activeRound + 1;
        _modelInfo = _modelInfo.copyWith(
          availableServerRound: serverRound,
          aggregationStrategy: result.aggregationStrategy,
          activeParticipants: result.connectedClients,
        );
        _progress = FlTrainingProgress(
          stage: FlSyncStage.idle,
          progress: 0.0,
          statusMessage:
              'Ronde Global #$serverRound tersedia (${result.connectedClients} node aktif).',
        );
      } else {
        _connectionStatus = FlConnectionStatus.unreachable;
        _errorMessage = result.message;
        _progress = FlTrainingProgress(
          stage: FlSyncStage.error,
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
          'Hubungkan ke Aggregator Server FL terlebih dahulu atau aktifkan Mode Preview Klien.';
      notifyListeners();
      return false;
    }

    _errorMessage = null;
    final targetRound = (_modelInfo.availableServerRound != null &&
            _modelInfo.availableServerRound! > _modelInfo.activeRound)
        ? _modelInfo.availableServerRound!
        : _modelInfo.activeRound + 1;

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

      _modelInfo = _modelInfo.copyWith(
        activeRound: targetRound,
        availableServerRound: targetRound,
        modelVersion: 'v3.0.$targetRound-fl',
        checkpointSource: completed.isSimulated
            ? 'Preview Synced Head (Round #$targetRound)'
            : 'FedAvg Synced Head (Round #$targetRound)',
        lastSyncedAt: completed.completedAt,
      );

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
