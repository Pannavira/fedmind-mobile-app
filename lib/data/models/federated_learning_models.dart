import 'package:flutter/foundation.dart';

/// Tahapan siklus Federated Learning pada perangkat klien.
enum FlSyncStage {
  idle,
  checkingConnection,
  checkingRound,
  downloadingGlobalModel,
  trainingLocal,
  uploadingUpdate,
  synced,
  error,
}

extension FlSyncStageX on FlSyncStage {
  bool get isBusy =>
      this == FlSyncStage.checkingConnection ||
      this == FlSyncStage.checkingRound ||
      this == FlSyncStage.downloadingGlobalModel ||
      this == FlSyncStage.trainingLocal ||
      this == FlSyncStage.uploadingUpdate;

  String get label {
    switch (this) {
      case FlSyncStage.idle:
        return 'Siap Sinkronisasi';
      case FlSyncStage.checkingConnection:
        return 'Menguji Koneksi Server';
      case FlSyncStage.checkingRound:
        return 'Memeriksa Ronde Global';
      case FlSyncStage.downloadingGlobalModel:
        return 'Mengunduh Bobot Global';
      case FlSyncStage.trainingLocal:
        return 'Pelatihan Lokal On-Device';
      case FlSyncStage.uploadingUpdate:
        return 'Mengunggah Delta Bobot (ΔW)';
      case FlSyncStage.synced:
        return 'Tersinkronisasi';
      case FlSyncStage.error:
        return 'Perlu Perhatian';
    }
  }
}

/// Status koneksi ke Aggregator Server FL.
enum FlConnectionStatus {
  disconnected,
  connecting,
  connected,
  simulatedReady,
  unreachable,
}

extension FlConnectionStatusX on FlConnectionStatus {
  String get label {
    switch (this) {
      case FlConnectionStatus.disconnected:
        return 'Belum Terhubung';
      case FlConnectionStatus.connecting:
        return 'Menghubungkan...';
      case FlConnectionStatus.connected:
        return 'Server FL Terhubung';
      case FlConnectionStatus.simulatedReady:
        return 'Mode Preview Klien';
      case FlConnectionStatus.unreachable:
        return 'Server Tidak Terjangkau';
    }
  }
}

/// Konfigurasi koneksi & kebijakan partisipasi FL di perangkat klinisi.
@immutable
class FlClientConfig {
  final String serverUrl;
  final String nodeId;
  final String clinicLabel;
  final bool participationEnabled;
  final bool wifiOnly;
  final bool chargingOnly;
  final int minVerifiedSamples;
  final int localEpochs;
  final double learningRate;
  final bool differentialPrivacyEnabled;
  final double dpClipNorm;
  final double dpNoiseMultiplier;
  final bool usePreviewSimulation;

  const FlClientConfig({
    this.serverUrl = 'http://10.0.2.2:8000',
    this.nodeId = 'CLINIC-NODE-01',
    this.clinicLabel = 'Klinik Psikologi Edge Node',
    this.participationEnabled = true,
    this.wifiOnly = true,
    this.chargingOnly = false,
    this.minVerifiedSamples = 3,
    this.localEpochs = 3,
    this.learningRate = 0.001,
    this.differentialPrivacyEnabled = true,
    this.dpClipNorm = 1.0,
    this.dpNoiseMultiplier = 0.5,
    this.usePreviewSimulation = true,
  });

  FlClientConfig copyWith({
    String? serverUrl,
    String? nodeId,
    String? clinicLabel,
    bool? participationEnabled,
    bool? wifiOnly,
    bool? chargingOnly,
    int? minVerifiedSamples,
    int? localEpochs,
    double? learningRate,
    bool? differentialPrivacyEnabled,
    double? dpClipNorm,
    double? dpNoiseMultiplier,
    bool? usePreviewSimulation,
  }) {
    return FlClientConfig(
      serverUrl: serverUrl ?? this.serverUrl,
      nodeId: nodeId ?? this.nodeId,
      clinicLabel: clinicLabel ?? this.clinicLabel,
      participationEnabled: participationEnabled ?? this.participationEnabled,
      wifiOnly: wifiOnly ?? this.wifiOnly,
      chargingOnly: chargingOnly ?? this.chargingOnly,
      minVerifiedSamples: minVerifiedSamples ?? this.minVerifiedSamples,
      localEpochs: localEpochs ?? this.localEpochs,
      learningRate: learningRate ?? this.learningRate,
      differentialPrivacyEnabled:
          differentialPrivacyEnabled ?? this.differentialPrivacyEnabled,
      dpClipNorm: dpClipNorm ?? this.dpClipNorm,
      dpNoiseMultiplier: dpNoiseMultiplier ?? this.dpNoiseMultiplier,
      usePreviewSimulation: usePreviewSimulation ?? this.usePreviewSimulation,
    );
  }
}

/// Versi model global yang aktif di perangkat saat ini.
@immutable
class FlGlobalModelInfo {
  final int activeRound;
  final int? availableServerRound;
  final String modelVersion;
  final String aggregationStrategy;
  final String checkpointSource;
  final int activeParticipants;
  final DateTime? lastSyncedAt;

  const FlGlobalModelInfo({
    this.activeRound = 0,
    this.availableServerRound,
    this.modelVersion = 'v3.0.0-edge',
    this.aggregationStrategy = 'FedAvg (Regressor Head 384D→PHQ-8)',
    this.checkpointSource = 'Bundled Asset (Pre-Trained)',
    this.activeParticipants = 0,
    this.lastSyncedAt,
  });

  bool get hasNewerRoundAvailable =>
      availableServerRound != null && availableServerRound! > activeRound;

  FlGlobalModelInfo copyWith({
    int? activeRound,
    int? availableServerRound,
    bool clearAvailableServerRound = false,
    String? modelVersion,
    String? aggregationStrategy,
    String? checkpointSource,
    int? activeParticipants,
    DateTime? lastSyncedAt,
  }) {
    return FlGlobalModelInfo(
      activeRound: activeRound ?? this.activeRound,
      availableServerRound: clearAvailableServerRound
          ? null
          : (availableServerRound ?? this.availableServerRound),
      modelVersion: modelVersion ?? this.modelVersion,
      aggregationStrategy: aggregationStrategy ?? this.aggregationStrategy,
      checkpointSource: checkpointSource ?? this.checkpointSource,
      activeParticipants: activeParticipants ?? this.activeParticipants,
      lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
    );
  }
}

/// Ringkasan kesiapan dataset lokal (berasal dari SQLite klinis yang terverifikasi).
@immutable
class FlLocalDatasetSummary {
  final int totalRealSessions;
  final int verifiedRealSessions;
  final int eligibleForFlCount;
  final int excludedArtifactOrOptOutCount;
  final int simulationSessionsExcluded;
  final int alreadyTrainedCount;

  const FlLocalDatasetSummary({
    this.totalRealSessions = 0,
    this.verifiedRealSessions = 0,
    this.eligibleForFlCount = 0,
    this.excludedArtifactOrOptOutCount = 0,
    this.simulationSessionsExcluded = 0,
    this.alreadyTrainedCount = 0,
  });

  int get pendingNewSamples {
    final diff = eligibleForFlCount - alreadyTrainedCount;
    return diff > 0 ? diff : 0;
  }
}

/// Hasil pengecekan koneksi ke server FL.
@immutable
class FlServerHealthResult {
  final bool reachable;
  final bool isSimulated;
  final int latencyMs;
  final int currentGlobalRound;
  final String serverVersion;
  final String aggregationStrategy;
  final int connectedClients;
  final String message;

  const FlServerHealthResult({
    required this.reachable,
    required this.isSimulated,
    required this.latencyMs,
    required this.currentGlobalRound,
    required this.serverVersion,
    required this.aggregationStrategy,
    required this.connectedClients,
    required this.message,
  });
}

/// Progress live saat pelatihan lokal atau sinkronisasi ronde berjalan.
@immutable
class FlTrainingProgress {
  final FlSyncStage stage;
  final double progress; // 0.0 - 1.0
  final int currentEpoch;
  final int totalEpochs;
  final double? currentMae;
  final String statusMessage;

  const FlTrainingProgress({
    this.stage = FlSyncStage.idle,
    this.progress = 0.0,
    this.currentEpoch = 0,
    this.totalEpochs = 0,
    this.currentMae,
    this.statusMessage = 'Menunggu perintah sinkronisasi ronde.',
  });
}

/// Rekam jejak satu ronde FL yang telah diikuti oleh perangkat ini.
@immutable
class FlRoundHistoryItem {
  final int roundNumber;
  final DateTime completedAt;
  final int samplesUsed;
  final int localEpochs;
  final double maeBefore;
  final double maeAfter;
  final double deltaPayloadKb;
  final bool dpApplied;
  final bool isSimulated;
  final String status;

  const FlRoundHistoryItem({
    required this.roundNumber,
    required this.completedAt,
    required this.samplesUsed,
    required this.localEpochs,
    required this.maeBefore,
    required this.maeAfter,
    required this.deltaPayloadKb,
    required this.dpApplied,
    required this.isSimulated,
    this.status = 'synced',
  });

  double get maeImprovement => maeBefore - maeAfter;
}
