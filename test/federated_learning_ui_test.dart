import 'dart:io';

import 'package:fedmind_mobile_app/core/network/api_client.dart';
import 'package:fedmind_mobile_app/core/services/fl_client_state_store.dart';
import 'package:fedmind_mobile_app/core/services/fl_device_platform_service.dart';
import 'package:fedmind_mobile_app/core/services/fl_model_storage_service.dart';
import 'package:fedmind_mobile_app/core/services/local_inference_service.dart';
import 'package:fedmind_mobile_app/data/datasources/screening_remote_datasource.dart';
import 'package:fedmind_mobile_app/data/models/federated_learning_models.dart';
import 'package:fedmind_mobile_app/data/models/screening_models.dart';
import 'package:fedmind_mobile_app/data/repositories/federated_learning_repository.dart';
import 'package:fedmind_mobile_app/data/repositories/screening_repository.dart';
import 'package:fedmind_mobile_app/presentation/providers/federated_learning_provider.dart';
import 'package:fedmind_mobile_app/presentation/providers/screening_provider.dart';
import 'package:fedmind_mobile_app/presentation/screens/federated/federated_learning_hub_screen.dart';
import 'package:fedmind_mobile_app/presentation/screens/system/system_info_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeLocalInferenceService extends LocalInferenceService {
  @override
  Future<void> initialize() async {}
}

class _FakeScreeningRepository extends ScreeningRepository {
  _FakeScreeningRepository()
      : super(
          remoteDataSource: ScreeningRemoteDataSource(apiClient: ApiClient()),
          localInferenceService: _FakeLocalInferenceService(),
        );

  @override
  Future<List<ScreeningSummaryItem>> getLocalScreeningHistory({
    int skip = 0,
    int limit = 50,
    String? participantId,
    String? riskCategory,
  }) async {
    return [];
  }

  @override
  Future<int> getLocalScreeningTotalCount() async => 0;
}

void main() {
  group('FederatedLearningProvider unit tests', () {
    test('filters eligible real verified cases and excludes simulations, artifacts, and opt-outs', () {
      final flProvider = FederatedLearningProvider(
        repository: PreviewFederatedLearningRepository(
          stepDelay: Duration.zero,
        ),
      );

      final items = [
        // 1. Eligible real verified case
        ScreeningSummaryItem(
          screeningId: 'S-1',
          participantId: 'P-01',
          status: 'completed',
          createdAt: '2026-12-01T10:00:00Z',
          isVerified: true,
          concordanceStatus: 'concordant',
          groundTruthPhq8: 12.0,
          includeInFlTraining: true,
        ),
        // 2. Eligible real verified case (implicit includeInFlTraining = true)
        ScreeningSummaryItem(
          screeningId: 'S-2',
          participantId: 'P-02',
          status: 'completed',
          createdAt: '2026-12-02T10:00:00Z',
          isVerified: true,
          concordanceStatus: 'overestimated',
          groundTruthPhq8: 6.0,
        ),
        // 3. Excluded: artifact
        ScreeningSummaryItem(
          screeningId: 'S-3',
          participantId: 'P-03',
          status: 'completed',
          createdAt: '2026-12-03T10:00:00Z',
          isVerified: true,
          concordanceStatus: 'artifact',
          groundTruthPhq8: 9.0,
          includeInFlTraining: true,
        ),
        // 4. Excluded: clinician opt-out
        ScreeningSummaryItem(
          screeningId: 'S-4',
          participantId: 'P-04',
          status: 'completed',
          createdAt: '2026-12-04T10:00:00Z',
          isVerified: true,
          concordanceStatus: 'concordant',
          groundTruthPhq8: 14.0,
          includeInFlTraining: false,
        ),
        // 5. Excluded: simulation session
        ScreeningSummaryItem(
          screeningId: 'S-5',
          participantId: 'P600',
          status: 'completed',
          createdAt: '2026-12-05T10:00:00Z',
          isVerified: true,
          concordanceStatus: 'concordant',
          groundTruthPhq8: 3.0,
          sessionType: 'simulation',
        ),
        // 6. Unverified real case
        ScreeningSummaryItem(
          screeningId: 'S-6',
          participantId: 'P-06',
          status: 'completed',
          createdAt: '2026-12-06T10:00:00Z',
          isVerified: false,
        ),
      ];

      flProvider.syncDatasetFromHistory(items);

      expect(flProvider.datasetSummary.totalRealSessions, equals(5));
      expect(flProvider.datasetSummary.verifiedRealSessions, equals(4));
      expect(flProvider.datasetSummary.eligibleForFlCount, equals(2));
      expect(flProvider.datasetSummary.excludedArtifactOrOptOutCount, equals(2));
      expect(flProvider.datasetSummary.simulationSessionsExcluded, equals(1));
      expect(flProvider.hasMinimumSamples, isFalse);
    });

    test('runs preview training & sync round and records convergence history', () async {
      final flProvider = FederatedLearningProvider(
        repository: PreviewFederatedLearningRepository(
          stepDelay: Duration.zero,
        ),
        initialConfig: const FlClientConfig(
          minVerifiedSamples: 2,
          localEpochs: 3,
          usePreviewSimulation: true,
        ),
      );

      final connected = await flProvider.testServerConnection();
      expect(connected, isTrue);
      expect(
        flProvider.connectionStatus,
        equals(FlConnectionStatus.simulatedReady),
      );

      final ok = await flProvider.runLocalTrainingAndSync(
        overrideSampleCount: 3,
      );
      expect(ok, isTrue);
      expect(flProvider.modelInfo.activeRound, equals(1));
      expect(flProvider.roundHistory.length, equals(1));
      expect(flProvider.roundHistory.first.samplesUsed, equals(3));
      expect(
        flProvider.roundHistory.first.maeAfter,
        lessThan(flProvider.roundHistory.first.maeBefore),
      );
    });

    test('enforces wifiOnly and chargingOnly device guardrails before training', () async {
      bool isWifi = false;
      bool isCharging = false;
      final repo = _FakeProductionFlRepo();
      final flProvider = FederatedLearningProvider(
        repository: repo,
        initialConfig: const FlClientConfig(
          serverUrl: 'https://fl.fedmind.app',
          nodeId: 'clinic-01',
          clientToken: 'fmc_token',
          minVerifiedSamples: 2,
          wifiOnly: true,
          chargingOnly: true,
          usePreviewSimulation: false,
        ),
        devicePlatformService: FlDevicePlatformService.inMemory(
          onGetConstraints: () async => FlDeviceConstraints(
            isWifi: isWifi,
            isCharging: isCharging,
            platformSupported: true,
          ),
        ),
      );

      expect(await flProvider.testServerConnection(), isTrue);

      // Blocked by wifiOnly
      expect(
        await flProvider.runLocalTrainingAndSync(overrideSampleCount: 4),
        isFalse,
      );
      expect(flProvider.errorMessage, contains('Wi-Fi'));
      expect(repo.executeCalls, equals(0));

      // Wi-Fi connected, still blocked by chargingOnly
      isWifi = true;
      expect(
        await flProvider.runLocalTrainingAndSync(overrideSampleCount: 4),
        isFalse,
      );
      expect(flProvider.errorMessage, contains('Mengisi Daya'));
      expect(repo.executeCalls, equals(0));

      // Both satisfied -> executes & does NOT prematurely bump activeRound on submitted_waiting
      isCharging = true;
      expect(
        await flProvider.runLocalTrainingAndSync(overrideSampleCount: 4),
        isTrue,
      );
      expect(repo.executeCalls, equals(1));
      expect(flProvider.modelInfo.activeRound, equals(0));
      expect(flProvider.roundHistory.first.status, equals('submitted_waiting'));

      // pullGlobalModelUpdate activates Round 2 from server
      repo.latestPullBundleRound = 2;
      expect(await flProvider.pullGlobalModelUpdate(), isTrue);
      expect(flProvider.modelInfo.activeRound, equals(2));
      expect(flProvider.modelInfo.modelVersion, equals('fedmind-edge-r0002'));
    });

    test('hydrates persisted config, Keystore token, round history, and active bundle across restart', () async {
      sqfliteFfiInit();
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: FlClientStateStore.databaseVersion,
          onCreate: FlClientStateStore.onCreate,
        ),
      );
      final tmpDir = await Directory.systemTemp.createTemp('fedmind_prov_');
      addTearDown(() async {
        await db.close();
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final stateStore = FlClientStateStore(initialDatabase: db);
      String? keystoreToken;
      final platformSvc = FlDevicePlatformService.inMemory(
        onSaveToken: (t) async => keystoreToken = t,
        onReadToken: () async => keystoreToken,
        onDeleteToken: () async => keystoreToken = null,
      );

      // Session 1: save identity + token + history
      final session1 = FederatedLearningProvider(
        repository: _FakeProductionFlRepo(),
        stateStore: stateStore,
        devicePlatformService: platformSvc,
      );
      await session1.initialize();
      expect(session1.config.nodeId, startsWith('CLINIC-'));

      await session1.updateServerIdentity(
        serverUrl: 'https://fl.fedmind.app',
        nodeId: 'clinic-bandung-01',
        clinicLabel: 'RS Bandung',
        clientToken: 'fmc_keystore_secret',
      );
      await stateStore.appendRoundHistory(
        FlRoundHistoryItem(
          roundNumber: 3,
          completedAt: DateTime.utc(2026, 12, 12, 12, 0),
          samplesUsed: 10,
          localEpochs: 3,
          maeBefore: 2.8,
          maeAfter: 2.0,
          deltaPayloadKb: 324.0,
          dpApplied: true,
          isSimulated: false,
          status: 'aggregated_synced',
          activatedGlobalRound: 3,
        ),
      );

      // Session 2: simulate cold restart with active bundle on disk
      final r3Dir = Directory('${tmpDir.path}/fl_models/round_0003')
        ..createSync(recursive: true);
      for (final f in FlModelStorageService.requiredInferenceArtifacts) {
        File('${r3Dir.path}/$f').writeAsStringSync('{}');
      }
      final bundle = FlActiveModelBundle(
        roundId: 3,
        modelVersion: 'fedmind-edge-r0003',
        clientOnnxPath: '${r3Dir.path}/fedmind_edge_client.onnx',
        regressorOnnxPath: '${r3Dir.path}/fedmind_edge_regressor.onnx',
        xaiBaselinePath: '${r3Dir.path}/xai_baseline_edge.json',
        normStatsPath: '${r3Dir.path}/train_norm_stats_edge.json',
        downloadedAt: DateTime.utc(2026, 12, 12, 12, 1),
      );
      File('${tmpDir.path}/fl_models/active_round.json')
          .writeAsStringSync(
        '{"round_id":3,"model_version":"fedmind-edge-r0003",'
        '"client_onnx_path":"${bundle.clientOnnxPath.replaceAll('\\', '\\\\')}",'
        '"regressor_onnx_path":"${bundle.regressorOnnxPath.replaceAll('\\', '\\\\')}",'
        '"xai_baseline_path":"${bundle.xaiBaselinePath.replaceAll('\\', '\\\\')}",'
        '"norm_stats_path":"${bundle.normStatsPath.replaceAll('\\', '\\\\')}",'
        '"downloaded_at":"2026-12-12T12:01:00Z"}',
      );

      final modelStorage = FlModelStorageService(
        baseDirectoryProvider: () async => tmpDir,
      );
      final session2 = FederatedLearningProvider(
        repository: _FakeProductionFlRepo(),
        stateStore: stateStore,
        modelStorage: modelStorage,
        devicePlatformService: platformSvc,
      );
      await session2.initialize();

      expect(session2.config.serverUrl, equals('https://fl.fedmind.app'));
      expect(session2.config.nodeId, equals('clinic-bandung-01'));
      expect(session2.config.clinicLabel, equals('RS Bandung'));
      expect(session2.config.clientToken, equals('fmc_keystore_secret'));
      expect(session2.roundHistory.length, equals(1));
      expect(session2.roundHistory.first.roundNumber, equals(3));
      expect(session2.modelInfo.activeRound, equals(3));
      expect(session2.modelInfo.modelVersion, equals('fedmind-edge-r0003'));
    });
  });

  group('FederatedLearningHubScreen widget tests', () {
    testWidgets('SystemInfoScreen opens FederatedLearningHubScreen and runs dry-run round',
        (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1080, 2220);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final screeningProvider = ScreeningProvider(
        repository: _FakeScreeningRepository(),
      );
      final flProvider = FederatedLearningProvider(
        repository: PreviewFederatedLearningRepository(
          stepDelay: Duration.zero,
        ),
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ScreeningProvider>.value(
              value: screeningProvider,
            ),
            ChangeNotifierProvider<FederatedLearningProvider>.value(
              value: flProvider,
            ),
          ],
          child: const MaterialApp(home: SystemInfoScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Federated Learning Klien (On-Device)'), findsOneWidget);
      expect(find.text('Buka Konsol Federated Learning'), findsOneWidget);

      await tester.tap(find.text('Buka Konsol Federated Learning'));
      await tester.pumpAndSettle();

      expect(find.byType(FederatedLearningHubScreen), findsOneWidget);
      expect(find.text('Konsol Federated Learning'), findsOneWidget);
      expect(find.text('Koneksi Aggregator & Identitas Node'), findsOneWidget);
      expect(
        find.text('Kesiapan Dataset Lokal & Pelatihan On-Device'),
        findsOneWidget,
      );

      // Scroll ke tombol dry-run di dalam FederatedLearningHubScreen dan jalankan simulasi ronde 1
      final dryRunBtn = find.text(
        'Jalankan Simulasi Dry-Run (3 sampel sintetis)',
      );
      await tester.scrollUntilVisible(
        dryRunBtn,
        300,
        scrollable: find
            .descendant(
              of: find.byType(FederatedLearningHubScreen),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      await tester.tap(dryRunBtn);
      await tester.pumpAndSettle();

      expect(flProvider.roundHistory.length, equals(1));
      expect(flProvider.modelInfo.activeRound, equals(1));

      // Scroll ke bawah untuk memastikan grafik konvergensi & kartu Ronde #1 ter-render
      final chartTitle = find.text('Kurva Konvergensi MAE Lokal (PHQ-8)');
      await tester.scrollUntilVisible(
        chartTitle,
        300,
        scrollable: find
            .descendant(
              of: find.byType(FederatedLearningHubScreen),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();

      expect(chartTitle, findsOneWidget);
      expect(find.text('Ronde #1'), findsOneWidget);
    });
  });
}

class _FakeProductionFlRepo implements FederatedLearningRepository {
  int executeCalls = 0;
  int latestPullBundleRound = 1;

  @override
  Future<FlServerHealthResult> checkServerConnection(FlClientConfig config) async {
    return const FlServerHealthResult(
      reachable: true,
      isSimulated: false,
      latencyMs: 25,
      currentGlobalRound: 0,
      serverVersion: 'fedmind-edge-r0000',
      aggregationStrategy: 'FedAvg',
      connectedClients: 2,
      authVerified: true,
      message: 'Connected',
    );
  }

  @override
  Future<FlServerHealthResult> fetchAvailableRound(FlClientConfig config) =>
      checkServerConnection(config);

  @override
  Future<FlRoundHistoryItem> executeClientRound({
    required FlClientConfig config,
    required int targetRound,
    required int sampleCount,
    required double baselineMae,
    required void Function(FlTrainingProgress progress) onProgress,
  }) async {
    executeCalls++;
    return FlRoundHistoryItem(
      roundNumber: targetRound,
      completedAt: DateTime.now().toUtc(),
      samplesUsed: sampleCount,
      localEpochs: config.localEpochs,
      maeBefore: baselineMae,
      maeAfter: baselineMae - 0.5,
      deltaPayloadKb: 324.0,
      dpApplied: config.differentialPrivacyEnabled,
      isSimulated: false,
      status: 'submitted_waiting',
      activatedGlobalRound: null,
    );
  }

  @override
  Future<FlActiveModelBundle?> pullLatestGlobalModel(
    FlClientConfig config, {
    void Function(FlTrainingProgress progress)? onProgress,
  }) async {
    return FlActiveModelBundle(
      roundId: latestPullBundleRound,
      modelVersion:
          'fedmind-edge-r${latestPullBundleRound.toString().padLeft(4, '0')}',
      clientOnnxPath: 'client.onnx',
      regressorOnnxPath: 'reg.onnx',
      xaiBaselinePath: 'xai.json',
      normStatsPath: 'norm.json',
      downloadedAt: DateTime.now().toUtc(),
    );
  }
}
