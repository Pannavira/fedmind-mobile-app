import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:fedmind_mobile_app/core/services/fl_local_dataset_store.dart';
import 'package:fedmind_mobile_app/core/services/fl_model_storage_service.dart';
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
}
