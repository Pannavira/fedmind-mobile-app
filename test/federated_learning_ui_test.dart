import 'package:fedmind_mobile_app/core/network/api_client.dart';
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
