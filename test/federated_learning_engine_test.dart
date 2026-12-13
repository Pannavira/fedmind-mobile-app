import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:fedmind_mobile_app/core/services/fl_client_state_store.dart';
import 'package:fedmind_mobile_app/core/services/fl_device_platform_service.dart';
import 'package:fedmind_mobile_app/core/services/fl_local_dataset_store.dart';
import 'package:fedmind_mobile_app/core/services/fl_model_storage_service.dart';
import 'package:fedmind_mobile_app/core/services/local_preprocessing_service.dart';
import 'package:fedmind_mobile_app/core/services/on_device_fl_trainer_service.dart';
import 'package:fedmind_mobile_app/data/models/federated_learning_models.dart';
import 'package:fedmind_mobile_app/data/repositories/http_federated_learning_repository.dart';

Map<String, Float32List> _makeDeterministicWeights(int seed) {
  final rng = Random(seed);
  final out = <String, Float32List>{};
  for (final spec in OnDeviceFlTrainerService.tensorSpecs) {
    final arr = Float32List(spec.numel);
    final isLnWeight = spec.name.endsWith('.1.weight') || spec.name.endsWith('.5.weight');
    final isBias = spec.name.endsWith('.bias');
    for (int i = 0; i < arr.length; i++) {
      if (isLnWeight) {
        arr[i] = 1.0 + (rng.nextDouble() - 0.5) * 0.1;
      } else if (isBias) {
        arr[i] = (rng.nextDouble() - 0.5) * 0.1;
      } else {
        arr[i] = (rng.nextDouble() - 0.5) * 0.15;
      }
    }
    out[spec.name] = arr;
  }
  return out;
}

Float32List _makeVec(int len, int seed, {double scale = 1.0}) {
  final rng = Random(seed);
  final out = Float32List(len);
  for (int i = 0; i < len; i++) {
    out[i] = (rng.nextDouble() * 2.0 - 1.0) * scale;
  }
  return out;
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('FlModelStorageService SHA-256', () {
    test('matches standard FIPS 180-4 SHA-256 vectors', () {
      expect(
        FlModelStorageService.computeSha256Hex(Uint8List(0)),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        FlModelStorageService.computeSha256Hex(
          Uint8List.fromList(utf8.encode('abc')),
        ),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });
  });

  group('FlLocalDatasetStore', () {
    test('persists 384D latents and filters only verified non-sim eligible cases', () async {
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: FlLocalDatasetStore.databaseVersion,
          onCreate: FlLocalDatasetStore.onCreate,
        ),
      );
      addTearDown(() async => db.close());

      final store = FlLocalDatasetStore(initialDatabase: db);

      await store.saveLatents(
        screeningId: 'SCR-REAL-1',
        audioLatent: List<double>.filled(128, 0.25),
        visualLatent: List<double>.filled(128, -0.5),
        textLatent: List<double>.filled(128, 0.75),
        isSimulation: false,
      );
      await store.saveLatents(
        screeningId: 'SCR-REAL-OPTOUT',
        audioLatent: List<double>.filled(128, 0.1),
        visualLatent: List<double>.filled(128, 0.2),
        textLatent: List<double>.filled(128, 0.3),
        isSimulation: false,
      );
      await store.saveLatents(
        screeningId: 'SCR-SIM-1',
        audioLatent: List<double>.filled(128, 0.1),
        visualLatent: List<double>.filled(128, 0.2),
        textLatent: List<double>.filled(128, 0.3),
        isSimulation: true,
      );

      // Before verification -> 0 eligible
      expect(await store.countEligibleSamples(), 0);

      await store.attachClinicalLabel(
        screeningId: 'SCR-REAL-1',
        groundTruthPhq8: 14.0,
        includeInFl: true,
      );
      await store.attachClinicalLabel(
        screeningId: 'SCR-REAL-OPTOUT',
        groundTruthPhq8: 8.0,
        includeInFl: false,
      );
      await store.attachClinicalLabel(
        screeningId: 'SCR-SIM-1',
        groundTruthPhq8: 18.0,
        includeInFl: true,
      );

      final samples = await store.loadEligibleSamples();
      expect(samples.length, 1);
      expect(samples.first.screeningId, 'SCR-REAL-1');
      expect(samples.first.targetPhq8, 14.0);
      expect(samples.first.fusedLatents.length, 384);
      expect(samples.first.fusedLatents[0], closeTo(0.25, 1e-6));
      expect(samples.first.fusedLatents[128], closeTo(-0.5, 1e-6));
      expect(samples.first.fusedLatents[256], closeTo(0.75, 1e-6));

      await store.markSamplesTrained(['SCR-REAL-1'], 2);
      final afterMark = await store.loadEligibleSamples();
      expect(afterMark.first.lastTrainedRound, 2);
    });
  });

  group('OnDeviceFlTrainerService', () {
    test('analytic reverse-mode gradients match numerical finite differences', () {
      final trainer = OnDeviceFlTrainerService();
      final weights = _makeDeterministicWeights(101);
      final ab = _makeVec(128, 11);
      final vb = _makeVec(128, 12);
      final tb = _makeVec(128, 13);

      final samples = [
        FlTrainingSample(
          screeningId: 'S1',
          fusedLatents: _makeVec(384, 21),
          targetPhq8: 15.0,
        ),
        FlTrainingSample(
          screeningId: 'S2',
          fusedLatents: _makeVec(384, 22),
          targetPhq8: 4.0,
        ),
      ];

      final analytic = trainer.computeBatchGradients(
        weights: weights,
        samples: samples,
        audioBase: ab,
        visualBase: vb,
        textBase: tb,
      );

      // Spot-check finite differences across all key layer types (gate_net + mlp + LN + bias)
      final checks = <(String, int)>[
        ('regressor.mlp.8.bias', 0),
        ('regressor.mlp.8.weight', 7),
        ('regressor.mlp.5.weight', 12),
        ('regressor.mlp.5.bias', 5),
        ('regressor.mlp.4.weight', 130),
        ('regressor.mlp.1.weight', 33),
        ('regressor.mlp.0.weight', 500),
        ('regressor.gate_net.3.bias', 1),
        ('regressor.gate_net.3.weight', 20),
        ('regressor.gate_net.1.weight', 10),
        ('regressor.gate_net.0.weight', 400),
      ];

      const eps = 1e-3;
      for (final (tensorName, idx) in checks) {
        final orig = weights[tensorName]![idx];

        weights[tensorName]![idx] = orig + eps;
        final lossPlus = trainer
            .evaluate(
              weights: weights,
              samples: samples,
              audioBase: ab,
              visualBase: vb,
              textBase: tb,
            )
            .mse;

        weights[tensorName]![idx] = orig - eps;
        final lossMinus = trainer
            .evaluate(
              weights: weights,
              samples: samples,
              audioBase: ab,
              visualBase: vb,
              textBase: tb,
            )
            .mse;

        weights[tensorName]![idx] = orig;

        final numericalGrad = (lossPlus - lossMinus) / (2.0 * eps);
        final analyticGrad = analytic[tensorName]![idx];
        final tol = max(1e-2, numericalGrad.abs() * 0.05);
        expect(
          (analyticGrad - numericalGrad).abs(),
          lessThan(tol),
          reason:
              'Gradient mismatch on $tensorName[$idx]: analytic=$analyticGrad vs numerical=$numericalGrad',
        );
      }
    });

    test('local AdamW training reduces MSE/MAE and respects DP clip norm', () async {
      final trainer = OnDeviceFlTrainerService();
      final weights = _makeDeterministicWeights(202);
      final ab = _makeVec(128, 31);
      final vb = _makeVec(128, 32);
      final tb = _makeVec(128, 33);

      final samples = List<FlTrainingSample>.generate(
        8,
        (i) => FlTrainingSample(
          screeningId: 'CASE-$i',
          fusedLatents: _makeVec(384, 50 + i),
          targetPhq8: (i * 3.0).clamp(0.0, 24.0),
        ),
      );

      final result = await trainer.trainLocal(
        initialWeights: weights,
        samples: samples,
        audioBase: ab,
        visualBase: vb,
        textBase: tb,
        localEpochs: 5,
        learningRate: 2e-3,
        batchSize: 4,
        differentialPrivacyEnabled: false,
      );

      expect(result.finalMse, lessThan(result.initialMse));
      expect(result.finalMae, lessThan(result.initialMae));
      expect(result.deltaL2Norm, greaterThan(0.0));
      expect(result.toRawFloat32Base64Map().length, 16);

      // Verify DP clipping keeps delta norm well-bounded
      final dpResult = await trainer.trainLocal(
        initialWeights: weights,
        samples: samples,
        audioBase: ab,
        visualBase: vb,
        textBase: tb,
        localEpochs: 5,
        learningRate: 2e-3,
        batchSize: 4,
        differentialPrivacyEnabled: true,
        dpClipNorm: 0.5,
        dpNoiseMultiplier: 0.1,
      );
      expect(dpResult.dpApplied, isTrue);
      // Clipped norm <= 0.5 + small noise norm (~0.05)
      expect(dpResult.deltaL2Norm, lessThan(0.75));
    });

    test('cryptographic DP produces non-deterministic noise even with identical randomSeed', () async {
      final trainer = OnDeviceFlTrainerService();
      final weights = _makeDeterministicWeights(303);
      final ab = _makeVec(128, 41);
      final vb = _makeVec(128, 42);
      final tb = _makeVec(128, 43);
      final samples = List<FlTrainingSample>.generate(
        4,
        (i) => FlTrainingSample(
          screeningId: 'DP-$i',
          fusedLatents: _makeVec(384, 80 + i),
          targetPhq8: 6.0 + i * 3.0,
        ),
      );

      final r1 = await trainer.trainLocal(
        initialWeights: weights,
        samples: samples,
        audioBase: ab,
        visualBase: vb,
        textBase: tb,
        localEpochs: 2,
        differentialPrivacyEnabled: true,
        dpClipNorm: 1.0,
        dpNoiseMultiplier: 0.25,
        randomSeed: 99,
      );
      final r2 = await trainer.trainLocal(
        initialWeights: weights,
        samples: samples,
        audioBase: ab,
        visualBase: vb,
        textBase: tb,
        localEpochs: 2,
        differentialPrivacyEnabled: true,
        dpClipNorm: 1.0,
        dpNoiseMultiplier: 0.25,
        randomSeed: 99,
      );

      final w1 = r1.updatedWeights['regressor.mlp.0.weight']!;
      final w2 = r2.updatedWeights['regressor.mlp.0.weight']!;
      var diffCount = 0;
      for (int i = 0; i < w1.length; i++) {
        if ((w1[i] - w2[i]).abs() > 1e-9) diffCount++;
      }
      expect(diffCount, greaterThan(100));
    });

    test('trainLocalInBackground executes in worker isolate and streams epoch progress', () async {
      final trainer = OnDeviceFlTrainerService();
      final weights = _makeDeterministicWeights(404);
      final ab = _makeVec(128, 51);
      final vb = _makeVec(128, 52);
      final tb = _makeVec(128, 53);
      final samples = List<FlTrainingSample>.generate(
        6,
        (i) => FlTrainingSample(
          screeningId: 'ISO-$i',
          fusedLatents: _makeVec(384, 120 + i),
          targetPhq8: 3.0 + i * 3.0,
        ),
      );

      final seenEpochs = <int>[];
      final result = await trainer.trainLocalInBackground(
        initialWeights: weights,
        samples: samples,
        audioBase: ab,
        visualBase: vb,
        textBase: tb,
        localEpochs: 3,
        learningRate: 2e-3,
        batchSize: 3,
        differentialPrivacyEnabled: false,
        onEpochProgress: (epoch, total, mse, mae) {
          seenEpochs.add(epoch);
        },
      );

      expect(seenEpochs, equals([1, 2, 3]));
      expect(result.epochsCompleted, equals(3));
      expect(result.finalMse, lessThan(result.initialMse));
      expect(result.finalMae, lessThan(result.initialMae));
    });
  });

  group('FlClientStateStore', () {
    test('persists config and round history while excluding clientToken from SQLite JSON', () async {
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: FlClientStateStore.databaseVersion,
          onCreate: FlClientStateStore.onCreate,
        ),
      );
      addTearDown(() async => db.close());

      final store = FlClientStateStore(initialDatabase: db);
      final generatedId = FlClientStateStore.generateUniqueNodeId();
      expect(generatedId, matches(RegExp(r'^CLINIC-[0-9A-F]{8}$')));

      const cfg = FlClientConfig(
        serverUrl: 'https://fl.fedmind.app',
        nodeId: 'clinic-jkt-01',
        clinicLabel: 'RSJ Jakarta',
        clientToken: 'fmc_super_secret_token',
        usePreviewSimulation: false,
        wifiOnly: true,
        chargingOnly: true,
        localEpochs: 5,
      );

      expect(cfg.toPersistenceJson().containsKey('client_token'), isFalse);
      await store.saveConfig(cfg);

      final reloaded = await store.loadConfig();
      expect(reloaded, isNotNull);
      expect(reloaded!.serverUrl, equals('https://fl.fedmind.app'));
      expect(reloaded.nodeId, equals('clinic-jkt-01'));
      expect(reloaded.clinicLabel, equals('RSJ Jakarta'));
      expect(reloaded.clientToken, isNull);
      expect(reloaded.chargingOnly, isTrue);
      expect(reloaded.localEpochs, equals(5));

      await store.appendRoundHistory(
        FlRoundHistoryItem(
          roundNumber: 2,
          completedAt: DateTime.utc(2026, 12, 12, 10, 0),
          samplesUsed: 12,
          localEpochs: 3,
          maeBefore: 3.1,
          maeAfter: 2.2,
          deltaPayloadKb: 324.0,
          dpApplied: true,
          isSimulated: false,
          status: 'aggregated_synced',
          activatedGlobalRound: 2,
          aggregationQueued: false,
        ),
      );

      final history = await store.loadRoundHistory();
      expect(history.length, equals(1));
      expect(history.first.roundNumber, equals(2));
      expect(history.first.activatedGlobalRound, equals(2));
      expect(history.first.status, equals('aggregated_synced'));
    });
  });

  group('HttpFederatedLearningRepository', () {
    test('delegates cleanly to preview mode when usePreviewSimulation=true', () async {
      final repo = HttpFederatedLearningRepository();
      const cfg = FlClientConfig(usePreviewSimulation: true);
      final health = await repo.checkServerConnection(cfg);
      expect(health.reachable, isTrue);
      expect(health.isSimulated, isTrue);
    });

    test('completes real end-to-end round against live server when FL_LIVE_TEST_URL is set', () async {
      final liveUrl = Platform.environment['FL_LIVE_TEST_URL'];
      if (liveUrl == null || liveUrl.isEmpty) {
        return; // Skipped during offline `flutter test`; executed in live E2E verification
      }

      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: FlLocalDatasetStore.databaseVersion,
          onCreate: FlLocalDatasetStore.onCreate,
        ),
      );
      final tmpDir = await Directory.systemTemp.createTemp('fedmind_fl_e2e_');
      addTearDown(() async {
        await db.close();
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final store = FlLocalDatasetStore(initialDatabase: db);
      for (int i = 0; i < 4; i++) {
        await store.saveFusedLatent(
          screeningId: 'LIVE-$i',
          fusedLatents: _makeVec(384, 700 + i),
          groundTruthPhq8: 4.0 + i * 4.5,
          includeInFl: true,
          isSimulation: false,
        );
      }

      FlActiveModelBundle? activatedBundle;
      final storage = FlModelStorageService(
        baseDirectoryProvider: () async => tmpDir,
      );
      final repo = HttpFederatedLearningRepository(
        datasetStore: store,
        modelStorage: storage,
        onGlobalModelUpdated: (b) async => activatedBundle = b,
      );

      final cfg = FlClientConfig(
        serverUrl: liveUrl,
        nodeId: 'FLUTTER-LIVE-TEST-01',
        clinicLabel: 'Dart E2E Test Node',
        usePreviewSimulation: false,
        localEpochs: 3,
        learningRate: 0.001,
        differentialPrivacyEnabled: true,
        dpClipNorm: 1.0,
        dpNoiseMultiplier: 0.1,
      );

      final health = await repo.checkServerConnection(cfg);
      expect(health.reachable, isTrue);
      expect(health.isSimulated, isFalse);

      // Verify exact 1:1 forward-pass parity between Pure-Dart trainer and live server ONNX on v_000
      final probeDio = Dio(BaseOptions(baseUrl: liveUrl));
      final wResp = await probeDio.get<Map<String, dynamic>>(
        '/fl/rounds/${health.currentGlobalRound}/weights',
      );
      final wPayload = wResp.data!;
      final seedWeights = OnDeviceFlTrainerService.decodeWeightsFromRawB64(
        wPayload['weights'] as Map<String, dynamic>,
      );
      final baselines = wPayload['baselines'] as Map<String, dynamic>;
      Float32List toF32(List<dynamic> l) =>
          Float32List.fromList(l.map((e) => (e as num).toDouble()).toList());
      final ab = toF32(baselines['audio_base'] as List);
      final vb = toF32(baselines['visual_base'] as List);
      final tb = toF32(baselines['text_base'] as List);
      final fusedBase = Float32List(384)
        ..setRange(0, 128, ab)
        ..setRange(128, 256, vb)
        ..setRange(256, 384, tb);
      final dartV000 = OnDeviceFlTrainerService().predictSingle(
        weights: seedWeights,
        fusedLatents: fusedBase,
        audioBase: ab,
        visualBase: vb,
        textBase: tb,
      );
      final serverV000 = (wPayload['v_000_baseline'] as num).toDouble();
      expect(
        (dartV000 - serverV000).abs(),
        lessThan(1e-4),
        reason: 'Dart v_000 ($dartV000) must match ONNX server v_000 ($serverV000)',
      );

      final stages = <FlSyncStage>[];
      final item = await repo.executeClientRound(
        config: cfg,
        targetRound: health.currentGlobalRound,
        sampleCount: 4,
        baselineMae: 4.0,
        onProgress: (p) => stages.add(p.stage),
      );

      expect(item.isSimulated, isFalse);
      expect(item.samplesUsed, 4);
      expect(item.maeAfter, lessThan(item.maeBefore));
      expect(stages, contains(FlSyncStage.downloadingGlobalModel));
      expect(stages, contains(FlSyncStage.trainingLocal));
      expect(stages, contains(FlSyncStage.uploadingUpdate));
      expect(stages, contains(FlSyncStage.synced));
      expect(activatedBundle, isNotNull);
      expect(activatedBundle!.roundId, greaterThanOrEqualTo(1));
      expect(activatedBundle!.filesExistSync(), isTrue);
    });
  });

  group('HttpFederatedLearningRepository protocol & auth (mocked HTTP)', () {
    Map<String, String> encodeDummyWeights() {
      final w = _makeDeterministicWeights(777);
      return {
        for (final entry in w.entries)
          entry.key: FlLocalDatasetStore.encodeFloat32List(entry.value),
      };
    }

    Map<String, dynamic> buildArtifactManifest(
      int roundId,
      Map<String, Uint8List> bytesByName,
    ) {
      return {
        for (final e in bytesByName.entries)
          e.key: {
            'filename': e.key,
            'size_bytes': e.value.lengthInBytes,
            'sha256': FlModelStorageService.computeSha256Hex(e.value),
            'download_url': '/fl/rounds/$roundId/artifacts/${e.key}',
          },
      };
    }

    test('sends X-Client-Token for fmc_ tokens and surfaces 401/403 without swallowing', () async {
      final capturedHeaders = <Map<String, dynamic>>[];
      int nextRegisterStatus = 401;

      final adapter = _FakeHttpAdapter((options) async {
        capturedHeaders.add(Map<String, dynamic>.from(options.headers));
        if (options.path == '/fl/health') {
          return _jsonResp({
            'status': 'ok',
            'current_round_id': 0,
            'version': 'FedMind-FL r0000',
            'connected_clients': 1,
            'intake_paused': false,
          });
        }
        if (options.path == '/fl/clients/register') {
          if (nextRegisterStatus == 401) {
            return _jsonResp({'detail': 'Invalid token'}, statusCode: 401);
          }
          if (nextRegisterStatus == 403) {
            return _jsonResp({'detail': 'Client revoked'}, statusCode: 403);
          }
          return _jsonResp({'status': 'registered', 'current_round_id': 0});
        }
        if (options.path == '/fl/rounds/current') {
          return _jsonResp({
            'round_id': 0,
            'model_version': 'fedmind-edge-r0000',
            'status': 'open',
            'updates_received': 0,
            'min_clients_per_round': 2,
          });
        }
        return _jsonResp({'detail': 'Not found'}, statusCode: 404);
      });

      final repo = HttpFederatedLearningRepository(
        enforceHttpsInRelease: false,
        devicePlatformService: FlDevicePlatformService.inMemory(
          onGetConstraints: () async => const FlDeviceConstraints(
            deviceName: 'Pixel 9 Test',
            platformSupported: true,
          ),
        ),
        dioFactory: (baseUrl, credential) {
          final dio = Dio(BaseOptions(baseUrl: baseUrl));
          if (credential != null && credential.startsWith('fmc_')) {
            dio.options.headers['X-Client-Token'] = credential;
          }
          dio.httpClientAdapter = adapter;
          return dio;
        },
      );

      const cfg = FlClientConfig(
        serverUrl: 'https://fl.fedmind.app',
        nodeId: 'clinic-01',
        clientToken: 'fmc_test_secret',
        usePreviewSimulation: false,
      );

      final res401 = await repo.checkServerConnection(cfg);
      expect(res401.reachable, isFalse);
      expect(res401.isUnauthorized, isTrue);
      expect(res401.isRevoked, isFalse);
      expect(
        capturedHeaders.any((h) => h['X-Client-Token'] == 'fmc_test_secret'),
        isTrue,
      );

      nextRegisterStatus = 403;
      final res403 = await repo.checkServerConnection(cfg);
      expect(res403.reachable, isFalse);
      expect(res403.isRevoked, isTrue);

      nextRegisterStatus = 200;
      final res200 = await repo.checkServerConnection(cfg);
      expect(res200.reachable, isTrue);
      expect(res200.authVerified, isTrue);
    });

    test('enforceHttpsInRelease rejects http:// URLs', () async {
      final repo = HttpFederatedLearningRepository(enforceHttpsInRelease: true);
      const cfg = FlClientConfig(
        serverUrl: 'http://10.0.2.2:8000',
        usePreviewSimulation: false,
      );

      final res = await repo.checkServerConnection(cfg);
      expect(res.reachable, isFalse);
      expect(res.message, contains('HTTPS'));

      await expectLater(
        () => repo.pullLatestGlobalModel(cfg),
        throwsA(isA<StateError>()),
      );
    });

    test('handles intake_paused, honors server hyperparameters, and polls aggregation_queued to activate new bundle', () async {
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: FlLocalDatasetStore.databaseVersion,
          onCreate: FlLocalDatasetStore.onCreate,
        ),
      );
      final tmpDir = await Directory.systemTemp.createTemp('fedmind_mock_fl_');
      addTearDown(() async {
        await db.close();
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final store = FlLocalDatasetStore(initialDatabase: db);
      for (int i = 0; i < 4; i++) {
        await store.saveFusedLatent(
          screeningId: 'M-$i',
          fusedLatents: _makeVec(384, 900 + i),
          groundTruthPhq8: 5.0 + i * 4.0,
          includeInFl: true,
          isSimulation: false,
        );
      }

      final r1Bytes = <String, Uint8List>{
        'fedmind_edge_client.onnx': Uint8List.fromList([1, 2, 3, 4]),
        'fedmind_edge_regressor.onnx': Uint8List.fromList([5, 6, 7, 8]),
        'xai_baseline_edge.json': Uint8List.fromList(utf8.encode('{"v_000":10.0}')),
        'train_norm_stats_edge.json': Uint8List.fromList(utf8.encode('{}')),
      };
      final r1Manifest = buildArtifactManifest(1, r1Bytes);

      bool intakePaused = true;
      int serverRound = 0;
      String serverRoundStatus = 'open';
      int currentRoundPollCount = 0;
      String updateMode = 'queued'; // 'waiting' | 'queued'
      Map<String, dynamic>? lastPostedUpdate;

      final adapter = _FakeHttpAdapter((options) async {
        if (options.path == '/fl/health') {
          return _jsonResp({
            'status': 'ok',
            'current_round_id': serverRound,
            'intake_paused': intakePaused,
            'connected_clients': 2,
          });
        }
        if (options.path == '/fl/rounds/current') {
          if (updateMode == 'queued' && serverRoundStatus == 'aggregating') {
            currentRoundPollCount++;
            if (currentRoundPollCount >= 2) {
              serverRound = 1;
              serverRoundStatus = 'open';
            }
          }
          return _jsonResp({
            'round_id': serverRound,
            'model_version': 'fedmind-edge-r000$serverRound',
            'status': serverRoundStatus,
            'updates_received': 1,
            'min_clients_per_round': 2,
            'hyperparameters': {
              'learning_rate': 0.0005,
              'local_epochs': 2,
              'batch_size': 2,
              'fedprox_mu': 0.01,
              'min_samples_per_update': 2,
            },
            'artifacts': serverRound == 1 ? r1Manifest : {},
          });
        }
        if (options.path == '/fl/rounds/0/weights') {
          return _jsonResp({
            'round_id': 0,
            'weights': encodeDummyWeights(),
            'baselines': {
              'audio_base': List<double>.filled(128, 0.0),
              'visual_base': List<double>.filled(128, 0.0),
              'text_base': List<double>.filled(128, 0.0),
            },
            'hyperparameters': {
              'learning_rate': 0.0005,
              'local_epochs': 2,
              'batch_size': 2,
              'fedprox_mu': 0.01,
            },
          });
        }
        if (options.path == '/fl/rounds/0/updates') {
          lastPostedUpdate = Map<String, dynamic>.from(options.data as Map);
          if (updateMode == 'waiting') {
            return _jsonResp({
              'status': 'accepted',
              'round_id': 0,
              'client_id': 'clinic-01',
              'num_samples': 4,
              'delta_l2_norm': 0.2,
              'updates_received_in_round': 1,
              'min_clients_per_round': 2,
              'auto_aggregated': false,
              'aggregation_queued': false,
              'new_round_id': null,
            });
          }
          serverRoundStatus = 'aggregating';
          return _jsonResp({
            'status': 'accepted',
            'round_id': 0,
            'client_id': 'clinic-01',
            'num_samples': 4,
            'delta_l2_norm': 0.2,
            'updates_received_in_round': 2,
            'min_clients_per_round': 2,
            'auto_aggregated': false,
            'aggregation_queued': true,
            'new_round_id': null,
          });
        }
        if (options.path.startsWith('/fl/rounds/1/artifacts/')) {
          final fname = options.path.split('/').last;
          return ResponseBody.fromBytes(r1Bytes[fname]!, 200);
        }
        return _jsonResp({'detail': 'Not found'}, statusCode: 404);
      });

      FlActiveModelBundle? activated;
      final storage = FlModelStorageService(
        baseDirectoryProvider: () async => tmpDir,
      );
      final repo = HttpFederatedLearningRepository(
        datasetStore: store,
        modelStorage: storage,
        enforceHttpsInRelease: false,
        asyncPollInterval: const Duration(milliseconds: 10),
        maxAsyncPollAttempts: 4,
        onGlobalModelUpdated: (b) async => activated = b,
        dioFactory: (baseUrl, _) =>
            Dio(BaseOptions(baseUrl: baseUrl))..httpClientAdapter = adapter,
      );

      const cfg = FlClientConfig(
        serverUrl: 'https://fl.fedmind.app',
        nodeId: 'clinic-01',
        clientToken: 'fmc_secret',
        usePreviewSimulation: false,
        localEpochs: 5, // Server overrides to 2
        learningRate: 0.01,
        differentialPrivacyEnabled: false,
      );

      // 1. intake_paused blocks execution before local training
      await expectLater(
        () => repo.executeClientRound(
          config: cfg,
          targetRound: 0,
          sampleCount: 4,
          baselineMae: 3.0,
          onProgress: (_) {},
        ),
        throwsA(isA<StateError>()),
      );

      // 2. waiting quorum keeps activatedGlobalRound null
      intakePaused = false;
      updateMode = 'waiting';
      final waitingRes = await repo.executeClientRound(
        config: cfg,
        targetRound: 0,
        sampleCount: 4,
        baselineMae: 3.0,
        onProgress: (_) {},
      );
      expect(waitingRes.status, equals('submitted_waiting'));
      expect(waitingRes.activatedGlobalRound, isNull);
      expect(waitingRes.localEpochs, equals(2)); // Honored server local_epochs=2
      expect(lastPostedUpdate?['local_epochs'], equals(2));
      expect(activated, isNull);

      // 3. aggregation_queued polls and downloads Round 1 SHA-256 verified bundle
      updateMode = 'queued';
      final queuedRes = await repo.executeClientRound(
        config: cfg,
        targetRound: 0,
        sampleCount: 4,
        baselineMae: 3.0,
        onProgress: (_) {},
      );
      expect(queuedRes.status, equals('aggregated_synced'));
      expect(queuedRes.activatedGlobalRound, equals(1));
      expect(queuedRes.roundNumber, equals(1));
      expect(activated, isNotNull);
      expect(activated!.roundId, equals(1));

      // 4. pullLatestGlobalModel no-ops when already at Round 1
      final pulledAgain = await repo.pullLatestGlobalModel(cfg);
      expect(pulledAgain?.roundId, equals(1));
    });

    test('checkServerConnection & fetchAvailableRound parse server hyperparameters', () async {
      final adapter = _FakeHttpAdapter((options) async {
        if (options.path == '/fl/health') {
          return _jsonResp({
            'status': 'ok',
            'current_round_id': 2,
            'connected_clients': 3,
          });
        }
        if (options.path == '/fl/clients/register') {
          return _jsonResp({'status': 'registered'});
        }
        if (options.path == '/fl/rounds/current') {
          return _jsonResp({
            'round_id': 2,
            'model_version': 'fedmind-edge-r0002',
            'status': 'open',
            'updates_received': 1,
            'min_clients_per_round': 2,
            'hyperparameters': {
              'learning_rate': 0.001,
              'local_epochs': 4,
              'batch_size': 16,
              'fedprox_mu': 0.02,
              'min_samples_per_update': 5,
            },
            'artifacts': {},
          });
        }
        return _jsonResp({'detail': 'Not found'}, statusCode: 404);
      });

      final repo = HttpFederatedLearningRepository(
        enforceHttpsInRelease: false,
        dioFactory: (baseUrl, _) =>
            Dio(BaseOptions(baseUrl: baseUrl))..httpClientAdapter = adapter,
      );
      const cfg = FlClientConfig(
        serverUrl: 'https://fl.fedmind.app',
        nodeId: 'clinic-01',
        clientToken: 'fmc_secret',
        usePreviewSimulation: false,
      );

      final conn = await repo.checkServerConnection(cfg);
      expect(conn.reachable, isTrue);
      expect(conn.serverLocalEpochs, equals(4));
      expect(conn.serverLearningRate, closeTo(0.001, 1e-9));
      expect(conn.serverBatchSize, equals(16));
      expect(conn.serverFedProxMu, closeTo(0.02, 1e-9));
      expect(conn.serverMinSamples, equals(5));

      final avail = await repo.fetchAvailableRound(cfg);
      expect(avail.serverLocalEpochs, equals(4));
      expect(avail.serverLearningRate, closeTo(0.001, 1e-9));
    });
  });

  group('Production Bugfix Regressions', () {
    test('LocalPreprocessingService preserves custom FL normStatsPath across prepareMultimodalTensors', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tmpDir = await Directory.systemTemp.createTemp('fedmind_norm_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final customNormFile = File('${tmpDir.path}/train_norm_stats_edge.json');
      customNormFile.writeAsStringSync(
        jsonEncode({
          'audio': {
            'mean': List<double>.filled(248, 10.0),
            'std': List<double>.filled(248, 2.0),
          },
          'visual': {
            'mean': List<double>.filled(75, 0.0),
            'std': List<double>.filled(75, 1.0),
          },
          'text': {
            'mean': List<double>.filled(768, 0.0),
            'std': List<double>.filled(768, 1.0),
          },
        }),
      );

      final prep = LocalPreprocessingService(
        defaultVariant: FedMindModelVariant.model3Edge,
      );
      await prep.initialize(
        FedMindModelVariant.model3Edge,
        customNormFile.path,
      );

      final tensors = await prep.prepareMultimodalTensors(
        audioInput: List<double>.filled(248, 12.0),
        visualInput: List<double>.filled(75, 0.0),
        textInput: List<double>.filled(768, 0.0),
        variant: FedMindModelVariant.model3Edge,
      );

      // (12.0 - 10.0) / 2.0 == 1.0; if overwritten by bundled assets, this would not be 1.0
      expect(tensors.audio[0], closeTo(1.0, 1e-5));
    });

    test('FlModelStorageService prunes old round directories beyond keepRecentRounds', () async {
      final tmpDir = await Directory.systemTemp.createTemp('fedmind_prune_');
      addTearDown(() async {
        if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      });

      final storage = FlModelStorageService(
        baseDirectoryProvider: () async => tmpDir,
        keepRecentRounds: 2,
      );

      for (final rid in [1, 2, 3, 4]) {
        final payload = <String, List<int>>{};
        final artifacts = <String, dynamic>{};
        for (final name in FlModelStorageService.requiredInferenceArtifacts) {
          final bytes = utf8.encode('round-$rid-$name');
          payload[name] = bytes;
          artifacts[name] = {
            'filename': name,
            'size_bytes': bytes.length,
            'sha256': FlModelStorageService.computeSha256Hex(
              Uint8List.fromList(bytes),
            ),
            'download_url': '/fl/rounds/$rid/artifacts/$name',
          };
        }
        final adapter = _FakeHttpAdapter((opts) async {
          final fname = opts.path.split('/').last;
          return ResponseBody.fromBytes(payload[fname]!, 200);
        });
        final dio = Dio(BaseOptions(baseUrl: 'https://fl.fedmind.app'))
          ..httpClientAdapter = adapter;

        await storage.downloadAndActivateRoundBundle(
          dio: dio,
          roundId: rid,
          modelVersion: 'fedmind-edge-r000$rid',
          artifactsMap: artifacts,
        );
      }

      final flModelsRoot = Directory('${tmpDir.path}/fl_models');
      final remainingRounds = flModelsRoot
          .listSync()
          .whereType<Directory>()
          .map((d) => d.uri.pathSegments.where((s) => s.isNotEmpty).last)
          .where((name) => name.startsWith('round_'))
          .toList()
        ..sort();

      expect(remainingRounds, equals(['round_0003', 'round_0004']));
    });
  });
}

ResponseBody _jsonResp(Map<String, dynamic> data, {int statusCode = 200}) {
  return ResponseBody.fromString(
    jsonEncode(data),
    statusCode,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

class _FakeHttpAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) handler;

  _FakeHttpAdapter(this.handler);

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);
}
