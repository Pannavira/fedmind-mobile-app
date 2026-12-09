import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import 'core/network/api_client.dart';
import 'core/services/fl_local_dataset_store.dart';
import 'core/services/fl_model_storage_service.dart';
import 'core/services/local_inference_service.dart';
import 'core/theme/app_theme.dart';
import 'data/datasources/screening_remote_datasource.dart';
import 'data/repositories/federated_learning_repository.dart';
import 'data/repositories/http_federated_learning_repository.dart';
import 'data/repositories/screening_repository.dart';
import 'presentation/providers/federated_learning_provider.dart';
import 'presentation/providers/screening_provider.dart';
import 'presentation/screens/main_navigation_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const FedMindApp());
}

class FedMindApp extends StatelessWidget {
  final ScreeningRepository? repository;
  final FederatedLearningRepository? flRepository;
  final FlLocalDatasetStore? flDatasetStore;

  const FedMindApp({
    super.key,
    this.repository,
    this.flRepository,
    this.flDatasetStore,
  });

  @override
  Widget build(BuildContext context) {
    final activeFlDatasetStore = flDatasetStore ?? FlLocalDatasetStore();
    final activeFlModelStorage = FlModelStorageService();

    final repo = repository ??
        ScreeningRepository(
          remoteDataSource: ScreeningRemoteDataSource(apiClient: ApiClient()),
          localInferenceService: LocalInferenceService(
            flModelStorage: activeFlModelStorage,
          ),
        );

    final activeFlRepository = flRepository ??
        HttpFederatedLearningRepository(
          datasetStore: activeFlDatasetStore,
          modelStorage: activeFlModelStorage,
          onGlobalModelUpdated: (bundle) async {
            await repo.localInferenceService.reloadWithFlBundle(bundle);
          },
        );

    return MultiProvider(
      providers: [
        ChangeNotifierProvider(
          create: (_) => ScreeningProvider(
            repository: repo,
            flDatasetStore: activeFlDatasetStore,
          ),
        ),
        ChangeNotifierProxyProvider<ScreeningProvider,
            FederatedLearningProvider>(
          create: (_) => FederatedLearningProvider(
            repository: activeFlRepository,
          ),
          update: (_, screeningProvider, flProvider) {
            final target = flProvider ??
                FederatedLearningProvider(repository: activeFlRepository);
            target.syncDatasetFromHistory(
              screeningProvider.historyItems,
              notify: false,
            );
            return target;
          },
        ),
      ],
      child: MaterialApp(
        title: 'FED-MIND Clinical',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.lightTheme,
        home: const MainNavigationScreen(),
      ),
    );
  }
}
