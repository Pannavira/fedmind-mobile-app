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
  authRequired,
  revoked,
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
      case FlConnectionStatus.authRequired:
        return 'Token Klinik Diperlukan';
      case FlConnectionStatus.revoked:
        return 'Perangkat Dicabut';
    }
  }
}

/// Konfigurasi koneksi & kebijakan partisipasi FL di perangkat klinisi.
@immutable
class FlClientConfig {
  static const String defaultProductionServerUrl = String.fromEnvironment(
    'FEDMIND_FL_SERVER_URL',
    defaultValue: 'https://fl.fedmind.app',
  );

  final String serverUrl;
  final String nodeId;
  final String clinicLabel;
  final String? clientToken;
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
    this.serverUrl =
        kReleaseMode ? defaultProductionServerUrl : 'http://10.0.2.2:8000',
    this.nodeId = 'CLINIC-NODE-01',
    this.clinicLabel = 'Klinik Psikologi Edge Node',
    this.clientToken,
    this.participationEnabled = true,
    this.wifiOnly = true,
    this.chargingOnly = false,
    this.minVerifiedSamples = 3,
    this.localEpochs = 3,
    this.learningRate = 0.0005,
    this.differentialPrivacyEnabled = true,
    this.dpClipNorm = 1.0,
    this.dpNoiseMultiplier = 0.5,
    this.usePreviewSimulation = !kReleaseMode,
  });

  bool get hasClientToken =>
      clientToken != null && clientToken!.trim().isNotEmpty;

  FlClientConfig copyWith({
    String? serverUrl,
    String? nodeId,
    String? clinicLabel,
    String? clientToken,
    bool clearClientToken = false,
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
      clientToken: clearClientToken ? null : (clientToken ?? this.clientToken),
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
      usePreviewSimulation:
          kReleaseMode ? false : (usePreviewSimulation ?? this.usePreviewSimulation),
    );
  }

  /// Serialisasi ke SQLite lokal — secara eksplisit MENGECUALIKAN [clientToken]
  /// karena token rahasia hanya boleh disimpan di Android Keystore.
  Map<String, dynamic> toPersistenceJson() => {
        'server_url': serverUrl,
        'node_id': nodeId,
        'clinic_label': clinicLabel,
        'participation_enabled': participationEnabled,
        'wifi_only': wifiOnly,
        'charging_only': chargingOnly,
        'min_verified_samples': minVerifiedSamples,
        'local_epochs': localEpochs,
        'learning_rate': learningRate,
        'differential_privacy_enabled': differentialPrivacyEnabled,
        'dp_clip_norm': dpClipNorm,
        'dp_noise_multiplier': dpNoiseMultiplier,
        'use_preview_simulation': usePreviewSimulation,
      };

  factory FlClientConfig.fromPersistenceJson(Map<String, dynamic> json) {
    const defaults = FlClientConfig();
    return FlClientConfig(
      serverUrl: (json['server_url'] as String?)?.trim().isNotEmpty == true
          ? (json['server_url'] as String).trim()
          : defaults.serverUrl,
      nodeId: (json['node_id'] as String?)?.trim().isNotEmpty == true
          ? (json['node_id'] as String).trim()
          : defaults.nodeId,
      clinicLabel: (json['clinic_label'] as String?)?.trim().isNotEmpty == true
          ? (json['clinic_label'] as String).trim()
          : defaults.clinicLabel,
      participationEnabled:
          json['participation_enabled'] as bool? ?? defaults.participationEnabled,
      wifiOnly: json['wifi_only'] as bool? ?? defaults.wifiOnly,
      chargingOnly: json['charging_only'] as bool? ?? defaults.chargingOnly,
      minVerifiedSamples:
          (json['min_verified_samples'] as num?)?.toInt().clamp(1, 20) ??
              defaults.minVerifiedSamples,
      localEpochs: (json['local_epochs'] as num?)?.toInt().clamp(1, 20) ??
          defaults.localEpochs,
      learningRate: (json['learning_rate'] as num?)?.toDouble() ??
          defaults.learningRate,
      differentialPrivacyEnabled:
          json['differential_privacy_enabled'] as bool? ??
              defaults.differentialPrivacyEnabled,
      dpClipNorm:
          (json['dp_clip_norm'] as num?)?.toDouble() ?? defaults.dpClipNorm,
      dpNoiseMultiplier: (json['dp_noise_multiplier'] as num?)?.toDouble() ??
          defaults.dpNoiseMultiplier,
      usePreviewSimulation: kReleaseMode
          ? false
          : (json['use_preview_simulation'] as bool? ??
              defaults.usePreviewSimulation),
    );
  }
}

/// Versi model global yang aktif di perangkat saat ini.
@immutable
class FlGlobalModelInfo {
  final int activeRound;
  final int? availableServerRound;
  final String serverRoundStatus;
  final bool intakePaused;
  final int pendingUpdatesInRound;
  final int minClientsPerRound;
  final String modelVersion;
  final String aggregationStrategy;
  final String checkpointSource;
  final int activeParticipants;
  final DateTime? lastSyncedAt;
  final int? serverLocalEpochs;
  final double? serverLearningRate;
  final int? serverBatchSize;
  final double? serverFedProxMu;
  final int? serverMinSamples;

  const FlGlobalModelInfo({
    this.activeRound = 0,
    this.availableServerRound,
    this.serverRoundStatus = 'open',
    this.intakePaused = false,
    this.pendingUpdatesInRound = 0,
    this.minClientsPerRound = 2,
    this.modelVersion = 'v3.0.0-edge',
    this.aggregationStrategy = 'FedAvg (Regressor Head 384D→PHQ-8)',
    this.checkpointSource = 'Bundled Asset (Pre-Trained)',
    this.activeParticipants = 0,
    this.lastSyncedAt,
    this.serverLocalEpochs,
    this.serverLearningRate,
    this.serverBatchSize,
    this.serverFedProxMu,
    this.serverMinSamples,
  });

  bool get hasNewerRoundAvailable =>
      availableServerRound != null && availableServerRound! > activeRound;

  FlGlobalModelInfo copyWith({
    int? activeRound,
    int? availableServerRound,
    bool clearAvailableServerRound = false,
    String? serverRoundStatus,
    bool? intakePaused,
    int? pendingUpdatesInRound,
    int? minClientsPerRound,
    String? modelVersion,
    String? aggregationStrategy,
    String? checkpointSource,
    int? activeParticipants,
    DateTime? lastSyncedAt,
    int? serverLocalEpochs,
    double? serverLearningRate,
    int? serverBatchSize,
    double? serverFedProxMu,
    int? serverMinSamples,
  }) {
    return FlGlobalModelInfo(
      activeRound: activeRound ?? this.activeRound,
      availableServerRound: clearAvailableServerRound
          ? null
          : (availableServerRound ?? this.availableServerRound),
      serverRoundStatus: serverRoundStatus ?? this.serverRoundStatus,
      intakePaused: intakePaused ?? this.intakePaused,
      pendingUpdatesInRound:
          pendingUpdatesInRound ?? this.pendingUpdatesInRound,
      minClientsPerRound: minClientsPerRound ?? this.minClientsPerRound,
      modelVersion: modelVersion ?? this.modelVersion,
      aggregationStrategy: aggregationStrategy ?? this.aggregationStrategy,
      checkpointSource: checkpointSource ?? this.checkpointSource,
      activeParticipants: activeParticipants ?? this.activeParticipants,
      lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
      serverLocalEpochs: serverLocalEpochs ?? this.serverLocalEpochs,
      serverLearningRate: serverLearningRate ?? this.serverLearningRate,
      serverBatchSize: serverBatchSize ?? this.serverBatchSize,
      serverFedProxMu: serverFedProxMu ?? this.serverFedProxMu,
      serverMinSamples: serverMinSamples ?? this.serverMinSamples,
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
  final bool intakePaused;
  final String roundStatus;
  final int? updatesReceivedInRound;
  final int? minClientsPerRound;
  final bool authVerified;
  final bool isUnauthorized;
  final bool isRevoked;
  final int? httpStatusCode;
  final int? serverLocalEpochs;
  final double? serverLearningRate;
  final int? serverBatchSize;
  final double? serverFedProxMu;
  final int? serverMinSamples;

  const FlServerHealthResult({
    required this.reachable,
    required this.isSimulated,
    required this.latencyMs,
    required this.currentGlobalRound,
    required this.serverVersion,
    required this.aggregationStrategy,
    required this.connectedClients,
    required this.message,
    this.intakePaused = false,
    this.roundStatus = 'open',
    this.updatesReceivedInRound,
    this.minClientsPerRound,
    this.authVerified = false,
    this.isUnauthorized = false,
    this.isRevoked = false,
    this.httpStatusCode,
    this.serverLocalEpochs,
    this.serverLearningRate,
    this.serverBatchSize,
    this.serverFedProxMu,
    this.serverMinSamples,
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
  final int? activatedGlobalRound;
  final bool aggregationQueued;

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
    this.activatedGlobalRound,
    this.aggregationQueued = false,
  });

  double get maeImprovement => maeBefore - maeAfter;

  Map<String, dynamic> toDbMap() => {
        'round_number': roundNumber,
        'completed_at': completedAt.toUtc().toIso8601String(),
        'samples_used': samplesUsed,
        'local_epochs': localEpochs,
        'mae_before': maeBefore,
        'mae_after': maeAfter,
        'delta_payload_kb': deltaPayloadKb,
        'dp_applied': dpApplied ? 1 : 0,
        'is_simulated': isSimulated ? 1 : 0,
        'status': status,
        'activated_global_round': activatedGlobalRound,
        'aggregation_queued': aggregationQueued ? 1 : 0,
      };

  factory FlRoundHistoryItem.fromDbMap(Map<String, dynamic> row) {
    return FlRoundHistoryItem(
      roundNumber: (row['round_number'] as num).toInt(),
      completedAt:
          DateTime.tryParse(row['completed_at']?.toString() ?? '') ??
              DateTime.now().toUtc(),
      samplesUsed: (row['samples_used'] as num).toInt(),
      localEpochs: (row['local_epochs'] as num).toInt(),
      maeBefore: (row['mae_before'] as num).toDouble(),
      maeAfter: (row['mae_after'] as num).toDouble(),
      deltaPayloadKb: (row['delta_payload_kb'] as num).toDouble(),
      dpApplied: (row['dp_applied'] as num?) == 1,
      isSimulated: (row['is_simulated'] as num?) == 1,
      status: row['status']?.toString() ?? 'synced',
      activatedGlobalRound: (row['activated_global_round'] as num?)?.toInt(),
      aggregationQueued: (row['aggregation_queued'] as num?) == 1,
    );
  }
}
