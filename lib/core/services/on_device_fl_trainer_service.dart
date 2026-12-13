import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;

import 'fl_local_dataset_store.dart';

/// Urutan resmi 16 tensor trainable pada `fedmind_edge_regressor.onnx` (82.948 parameter FP32).
class FlRegressorTensorSpec {
  final String name;
  final List<int> shape;
  final int numel;

  const FlRegressorTensorSpec(this.name, this.shape, this.numel);
}

/// Hasil pelatihan lokal on-device untuk satu ronde Federated Learning.
class OnDeviceFlTrainingResult {
  final Map<String, Float32List> updatedWeights;
  final double initialMse;
  final double finalMse;
  final double initialMae;
  final double finalMae;
  final double deltaL2Norm;
  final double payloadSizeKb;
  final int samplesUsed;
  final int epochsCompleted;
  final bool dpApplied;

  const OnDeviceFlTrainingResult({
    required this.updatedWeights,
    required this.initialMse,
    required this.finalMse,
    required this.initialMae,
    required this.finalMae,
    required this.deltaL2Norm,
    required this.payloadSizeKb,
    required this.samplesUsed,
    required this.epochsCompleted,
    required this.dpApplied,
  });

  /// Encode ke format `raw_float32_base64` yang diterima endpoint `/fl/rounds/{id}/updates`.
  Map<String, String> toRawFloat32Base64Map() {
    final out = <String, String>{};
    for (final entry in updatedWeights.entries) {
      out[entry.key] = FlLocalDatasetStore.encodeFloat32List(entry.value);
    }
    return out;
  }
}

/// Callback progres per-epoch selama pelatihan lokal on-device.
typedef FlEpochProgressCallback = void Function(
  int epoch,
  int totalEpochs,
  double epochMse,
  double epochMae,
);

/// Trainer on-device murni Dart dengan paritas matematis 1:1 terhadap
/// `fedmind_edge_regressor.onnx` (gate_net + 3-layer MLP + 2 clinical safety floors).
///
/// Keunggulan arsitektur murni Dart:
/// - 0 konflik library native `.so` dengan `flutter_onnxruntime` (`onnxruntime-android:1.28.0`)
/// - 0 penambahan ukuran APK
/// - Berjalan identik di Android ARM64, iOS, desktop, dan `flutter test`
/// - Mendukung exact reverse-mode autodiff, AdamW, FedProx, dan DP clipping + noise.
class OnDeviceFlTrainerService {
  static const int latentDim = 128;
  static const int fusedDim = 384;
  static const double _lnEps = 1e-5;
  static const double _invSqrt2 = 0.7071067811865475;
  static const double _invSqrt2Pi = 0.3989422804014327;

  static const List<FlRegressorTensorSpec> tensorSpecs = [
    FlRegressorTensorSpec('regressor.gate_net.0.weight', [64, 384], 24576),
    FlRegressorTensorSpec('regressor.gate_net.0.bias', [64], 64),
    FlRegressorTensorSpec('regressor.gate_net.1.weight', [64], 64),
    FlRegressorTensorSpec('regressor.gate_net.1.bias', [64], 64),
    FlRegressorTensorSpec('regressor.gate_net.3.weight', [3, 64], 192),
    FlRegressorTensorSpec('regressor.gate_net.3.bias', [3], 3),
    FlRegressorTensorSpec('regressor.mlp.0.weight', [128, 384], 49152),
    FlRegressorTensorSpec('regressor.mlp.0.bias', [128], 128),
    FlRegressorTensorSpec('regressor.mlp.1.weight', [128], 128),
    FlRegressorTensorSpec('regressor.mlp.1.bias', [128], 128),
    FlRegressorTensorSpec('regressor.mlp.4.weight', [64, 128], 8192),
    FlRegressorTensorSpec('regressor.mlp.4.bias', [64], 64),
    FlRegressorTensorSpec('regressor.mlp.5.weight', [64], 64),
    FlRegressorTensorSpec('regressor.mlp.5.bias', [64], 64),
    FlRegressorTensorSpec('regressor.mlp.8.weight', [1, 64], 64),
    FlRegressorTensorSpec('regressor.mlp.8.bias', [1], 1),
  ];

  static const int totalTrainableParams = 82948;

  /// Decode respons `/fl/rounds/{id}/weights` (`raw_float32_base64`) ke peta Float32List.
  static Map<String, Float32List> decodeWeightsFromRawB64(
    Map<String, dynamic> encodedMap,
  ) {
    final decoded = <String, Float32List>{};
    for (final spec in tensorSpecs) {
      final b64 = encodedMap[spec.name]?.toString();
      if (b64 == null || b64.isEmpty) {
        throw FormatException('Missing trainable tensor: ${spec.name}');
      }
      decoded[spec.name] = FlLocalDatasetStore.decodeFloat32List(
        b64,
        expectedLength: spec.numel,
      );
    }
    return decoded;
  }

  /// Evaluasi forward pass 1 sampel (`fusedLatents` panjang 384) identik 1:1 dengan ONNX.
  double predictSingle({
    required Map<String, Float32List> weights,
    required Float32List fusedLatents,
    required Float32List audioBase,
    required Float32List visualBase,
    required Float32List textBase,
  }) {
    final cache = _forwardFull(
      weights: weights,
      fusedLatents: fusedLatents,
      audioBase: audioBase,
      visualBase: visualBase,
      textBase: textBase,
    );
    return cache.pred;
  }

  /// Hitung MSE dan MAE rata-rata pada daftar sampel lokal.
  ({double mse, double mae}) evaluate({
    required Map<String, Float32List> weights,
    required List<FlTrainingSample> samples,
    required Float32List audioBase,
    required Float32List visualBase,
    required Float32List textBase,
  }) {
    if (samples.isEmpty) return (mse: 0.0, mae: 0.0);
    double sumSq = 0.0;
    double sumAbs = 0.0;
    for (final s in samples) {
      final pred = predictSingle(
        weights: weights,
        fusedLatents: s.fusedLatents,
        audioBase: audioBase,
        visualBase: visualBase,
        textBase: textBase,
      );
      final err = pred - s.targetPhq8;
      sumSq += err * err;
      sumAbs += err.abs();
    }
    final n = samples.length.toDouble();
    return (mse: sumSq / n, mae: sumAbs / n);
  }

  /// Hitung gradien exact MSE loss (rata-rata seluruh sampel) terhadap 16 tensor trainable.
  Map<String, Float32List> computeBatchGradients({
    required Map<String, Float32List> weights,
    required List<FlTrainingSample> samples,
    required Float32List audioBase,
    required Float32List visualBase,
    required Float32List textBase,
  }) {
    final grads = _zeroTensors();
    if (samples.isEmpty) return grads;
    final invN = 1.0 / samples.length;

    for (final s in samples) {
      final fwd = _forwardFull(
        weights: weights,
        fusedLatents: s.fusedLatents,
        audioBase: audioBase,
        visualBase: visualBase,
        textBase: textBase,
      );
      // d/d(pred) [ (1/N) * (pred - y)^2 ] = (2/N) * (pred - y)
      final dPred = 2.0 * invN * (fwd.pred - s.targetPhq8);
      _backwardFull(
        weights: weights,
        fwd: fwd,
        dPred: dPred,
        grads: grads,
      );
    }
    return grads;
  }

  /// Jalankan pelatihan lokal on-device menggunakan AdamW + FedProx + opsional DP clipping/noise.
  Future<OnDeviceFlTrainingResult> trainLocal({
    required Map<String, Float32List> initialWeights,
    required List<FlTrainingSample> samples,
    required Float32List audioBase,
    required Float32List visualBase,
    required Float32List textBase,
    int localEpochs = 3,
    double learningRate = 5e-4,
    int batchSize = 8,
    double weightDecay = 0.01,
    double fedProxMu = 0.01,
    bool differentialPrivacyEnabled = false,
    double dpClipNorm = 1.0,
    double dpNoiseMultiplier = 0.5,
    int randomSeed = 42,
    Random? dpRng,
    FlEpochProgressCallback? onEpochProgress,
  }) async {
    if (samples.isEmpty) {
      throw ArgumentError('Tidak ada sampel terverifikasi untuk pelatihan lokal.');
    }

    // Salin bobot awal agar referensi w_global tidak berubah
    final globalWeights = _cloneTensors(initialWeights);
    final w = _cloneTensors(initialWeights);
    final m = _zeroTensors();
    final v = _zeroTensors();

    final initialMetrics = evaluate(
      weights: w,
      samples: samples,
      audioBase: audioBase,
      visualBase: visualBase,
      textBase: textBase,
    );

    final safeEpochs = localEpochs.clamp(1, 20);
    final safeBatchSize = batchSize.clamp(1, samples.length);
    final rng = Random(randomSeed);
    int adamStep = 0;
    const beta1 = 0.9;
    const beta2 = 0.999;
    const adamEps = 1e-8;

    double lastMse = initialMetrics.mse;
    double lastMae = initialMetrics.mae;

    for (int epoch = 1; epoch <= safeEpochs; epoch++) {
      final shuffled = List<FlTrainingSample>.from(samples)..shuffle(rng);

      for (int start = 0; start < shuffled.length; start += safeBatchSize) {
        final end = min(start + safeBatchSize, shuffled.length);
        final batch = shuffled.sublist(start, end);

        final grads = computeBatchGradients(
          weights: w,
          samples: batch,
          audioBase: audioBase,
          visualBase: visualBase,
          textBase: textBase,
        );

        adamStep++;
        final biasCorr1 = 1.0 - pow(beta1, adamStep).toDouble();
        final biasCorr2 = 1.0 - pow(beta2, adamStep).toDouble();

        for (final spec in tensorSpecs) {
          final param = w[spec.name]!;
          final baseParam = globalWeights[spec.name]!;
          final grad = grads[spec.name]!;
          final mArr = m[spec.name]!;
          final vArr = v[spec.name]!;
          final applyDecay = spec.name.endsWith('.weight');

          for (int i = 0; i < param.length; i++) {
            double g = grad[i];
            if (fedProxMu > 0.0) {
              g += fedProxMu * (param[i] - baseParam[i]);
            }
            if (!g.isFinite) g = 0.0;

            final mi = beta1 * mArr[i] + (1.0 - beta1) * g;
            final vi = beta2 * vArr[i] + (1.0 - beta2) * g * g;
            mArr[i] = mi;
            vArr[i] = vi;

            final mHat = mi / biasCorr1;
            final vHat = vi / biasCorr2;

            double updated = param[i];
            if (applyDecay && weightDecay > 0.0) {
              updated -= learningRate * weightDecay * updated;
            }
            updated -= learningRate * mHat / (sqrt(vHat) + adamEps);
            param[i] = updated;
          }
        }
      }

      final metrics = evaluate(
        weights: w,
        samples: samples,
        audioBase: audioBase,
        visualBase: visualBase,
        textBase: textBase,
      );
      lastMse = metrics.mse;
      lastMae = metrics.mae;
      onEpochProgress?.call(epoch, safeEpochs, lastMse, lastMae);

      // Beri ruang UI event loop di antara epoch
      await Future<void>.delayed(Duration.zero);
    }

    // Terapkan Differential Privacy (clipping delta ΔW + Gaussian noise kriptografis) bila aktif
    if (differentialPrivacyEnabled) {
      final effectiveDpRng = dpRng ?? Random.secure();
      _applyDifferentialPrivacy(
        globalWeights: globalWeights,
        localWeights: w,
        clipNorm: dpClipNorm.clamp(0.1, 20.0),
        noiseMultiplier: dpNoiseMultiplier.clamp(0.0, 5.0),
        rng: effectiveDpRng,
      );
      final dpMetrics = evaluate(
        weights: w,
        samples: samples,
        audioBase: audioBase,
        visualBase: visualBase,
        textBase: textBase,
      );
      lastMse = dpMetrics.mse;
      lastMae = dpMetrics.mae;
    }

    final deltaL2 = computeDeltaL2Norm(globalWeights, w);
    final payloadBytes = totalTrainableParams * 4;

    return OnDeviceFlTrainingResult(
      updatedWeights: w,
      initialMse: initialMetrics.mse,
      finalMse: lastMse,
      initialMae: initialMetrics.mae,
      finalMae: lastMae,
      deltaL2Norm: deltaL2,
      payloadSizeKb: double.parse((payloadBytes / 1024.0).toStringAsFixed(1)),
      samplesUsed: samples.length,
      epochsCompleted: safeEpochs,
      dpApplied: differentialPrivacyEnabled,
    );
  }

  /// Menjalankan [trainLocal] di worker [Isolate] terpisah agar UI thread tetap responsif.
  Future<OnDeviceFlTrainingResult> trainLocalInBackground({
    required Map<String, Float32List> initialWeights,
    required List<FlTrainingSample> samples,
    required Float32List audioBase,
    required Float32List visualBase,
    required Float32List textBase,
    int localEpochs = 3,
    double learningRate = 5e-4,
    int batchSize = 8,
    double weightDecay = 0.01,
    double fedProxMu = 0.01,
    bool differentialPrivacyEnabled = false,
    double dpClipNorm = 1.0,
    double dpNoiseMultiplier = 0.5,
    int? shuffleSeed,
    FlEpochProgressCallback? onEpochProgress,
  }) async {
    final effectiveShuffleSeed =
        shuffleSeed ?? Random.secure().nextInt(0x7fffffff);

    if (kIsWeb) {
      return trainLocal(
        initialWeights: initialWeights,
        samples: samples,
        audioBase: audioBase,
        visualBase: visualBase,
        textBase: textBase,
        localEpochs: localEpochs,
        learningRate: learningRate,
        batchSize: batchSize,
        weightDecay: weightDecay,
        fedProxMu: fedProxMu,
        differentialPrivacyEnabled: differentialPrivacyEnabled,
        dpClipNorm: dpClipNorm,
        dpNoiseMultiplier: dpNoiseMultiplier,
        randomSeed: effectiveShuffleSeed,
        onEpochProgress: onEpochProgress,
      );
    }

    final receivePort = ReceivePort();
    final completer = Completer<OnDeviceFlTrainingResult>();

    final sampleIds = samples.map((s) => s.screeningId).toList(growable: false);
    final sampleLatents =
        samples.map((s) => Float32List.fromList(s.fusedLatents)).toList(growable: false);
    final sampleTargets =
        samples.map((s) => s.targetPhq8).toList(growable: false);

    final payload = <String, dynamic>{
      'sendPort': receivePort.sendPort,
      'initialWeights': _cloneTensors(initialWeights),
      'sampleIds': sampleIds,
      'sampleLatents': sampleLatents,
      'sampleTargets': sampleTargets,
      'audioBase': Float32List.fromList(audioBase),
      'visualBase': Float32List.fromList(visualBase),
      'textBase': Float32List.fromList(textBase),
      'localEpochs': localEpochs,
      'learningRate': learningRate,
      'batchSize': batchSize,
      'weightDecay': weightDecay,
      'fedProxMu': fedProxMu,
      'differentialPrivacyEnabled': differentialPrivacyEnabled,
      'dpClipNorm': dpClipNorm,
      'dpNoiseMultiplier': dpNoiseMultiplier,
      'shuffleSeed': effectiveShuffleSeed,
    };

    late final StreamSubscription<dynamic> sub;
    sub = receivePort.listen((dynamic message) {
      if (message is Map<String, dynamic>) {
        final type = message['type'];
        if (type == 'progress') {
          onEpochProgress?.call(
            message['epoch'] as int,
            message['total'] as int,
            message['mse'] as double,
            message['mae'] as double,
          );
        } else if (type == 'done') {
          final rawWeights = message['weights'] as Map<dynamic, dynamic>;
          final weights = <String, Float32List>{
            for (final e in rawWeights.entries)
              e.key.toString(): e.value as Float32List,
          };
          if (!completer.isCompleted) {
            completer.complete(
              OnDeviceFlTrainingResult(
                updatedWeights: weights,
                initialMse: message['initialMse'] as double,
                finalMse: message['finalMse'] as double,
                initialMae: message['initialMae'] as double,
                finalMae: message['finalMae'] as double,
                deltaL2Norm: message['deltaL2Norm'] as double,
                payloadSizeKb: message['payloadSizeKb'] as double,
                samplesUsed: message['samplesUsed'] as int,
                epochsCompleted: message['epochsCompleted'] as int,
                dpApplied: message['dpApplied'] as bool,
              ),
            );
          }
        } else if (type == 'error') {
          if (!completer.isCompleted) {
            completer.completeError(
              StateError(message['message']?.toString() ?? 'Worker training error'),
            );
          }
        }
      }
    });

    try {
      await Isolate.spawn<Map<String, dynamic>>(
        _isolateTrainEntrypoint,
        payload,
        errorsAreFatal: true,
      );
      return await completer.future;
    } finally {
      await sub.cancel();
      receivePort.close();
    }
  }

  static Future<void> _isolateTrainEntrypoint(
    Map<String, dynamic> args,
  ) async {
    final sendPort = args['sendPort'] as SendPort;
    try {
      final rawInit = args['initialWeights'] as Map<dynamic, dynamic>;
      final initialWeights = <String, Float32List>{
        for (final e in rawInit.entries)
          e.key.toString(): e.value as Float32List,
      };
      final sampleIds = (args['sampleIds'] as List).cast<String>();
      final sampleLatents = (args['sampleLatents'] as List).cast<Float32List>();
      final sampleTargets = (args['sampleTargets'] as List).cast<double>();
      final samples = List<FlTrainingSample>.generate(
        sampleIds.length,
        (i) => FlTrainingSample(
          screeningId: sampleIds[i],
          fusedLatents: sampleLatents[i],
          targetPhq8: sampleTargets[i],
        ),
        growable: false,
      );

      final trainer = OnDeviceFlTrainerService();
      final result = await trainer.trainLocal(
        initialWeights: initialWeights,
        samples: samples,
        audioBase: args['audioBase'] as Float32List,
        visualBase: args['visualBase'] as Float32List,
        textBase: args['textBase'] as Float32List,
        localEpochs: args['localEpochs'] as int,
        learningRate: args['learningRate'] as double,
        batchSize: args['batchSize'] as int,
        weightDecay: args['weightDecay'] as double,
        fedProxMu: args['fedProxMu'] as double,
        differentialPrivacyEnabled: args['differentialPrivacyEnabled'] as bool,
        dpClipNorm: args['dpClipNorm'] as double,
        dpNoiseMultiplier: args['dpNoiseMultiplier'] as double,
        randomSeed: args['shuffleSeed'] as int,
        dpRng: Random.secure(),
        onEpochProgress: (epoch, total, mse, mae) {
          sendPort.send(<String, dynamic>{
            'type': 'progress',
            'epoch': epoch,
            'total': total,
            'mse': mse,
            'mae': mae,
          });
        },
      );

      sendPort.send(<String, dynamic>{
        'type': 'done',
        'weights': result.updatedWeights,
        'initialMse': result.initialMse,
        'finalMse': result.finalMse,
        'initialMae': result.initialMae,
        'finalMae': result.finalMae,
        'deltaL2Norm': result.deltaL2Norm,
        'payloadSizeKb': result.payloadSizeKb,
        'samplesUsed': result.samplesUsed,
        'epochsCompleted': result.epochsCompleted,
        'dpApplied': result.dpApplied,
      });
    } catch (e) {
      sendPort.send(<String, dynamic>{
        'type': 'error',
        'message': e.toString(),
      });
    }
  }

  static double computeDeltaL2Norm(
    Map<String, Float32List> baseWeights,
    Map<String, Float32List> updatedWeights,
  ) {
    double sqSum = 0.0;
    for (final spec in tensorSpecs) {
      final a = baseWeights[spec.name]!;
      final b = updatedWeights[spec.name]!;
      for (int i = 0; i < a.length; i++) {
        final d = b[i] - a[i];
        sqSum += d * d;
      }
    }
    return sqrt(sqSum);
  }

  /// Klip L2 pada ΔW = w_local - w_global ke [clipNorm], lalu tambah noise Gaussian
  /// berskala vektor (`sigma_coord = noiseMultiplier * clipNorm / sqrt(D)`) agar
  /// ekspektasi norma noise ||z||_2 ≈ noiseMultiplier * clipNorm tanpa merusak kalibrasi.
  static void _applyDifferentialPrivacy({
    required Map<String, Float32List> globalWeights,
    required Map<String, Float32List> localWeights,
    required double clipNorm,
    required double noiseMultiplier,
    required Random rng,
  }) {
    final currentNorm = computeDeltaL2Norm(globalWeights, localWeights);
    final scale = currentNorm > clipNorm && currentNorm > 0.0
        ? clipNorm / currentNorm
        : 1.0;

    final coordSigma = noiseMultiplier > 0.0
        ? (noiseMultiplier * clipNorm) / sqrt(totalTrainableParams.toDouble())
        : 0.0;

    for (final spec in tensorSpecs) {
      final base = globalWeights[spec.name]!;
      final local = localWeights[spec.name]!;
      for (int i = 0; i < local.length; i++) {
        final clippedDelta = (local[i] - base[i]) * scale;
        final noise = coordSigma > 0.0 ? _sampleGaussian(rng) * coordSigma : 0.0;
        local[i] = base[i] + clippedDelta + noise;
      }
    }
  }

  static double _sampleGaussian(Random rng) {
    final u1 = max(1e-12, rng.nextDouble());
    final u2 = rng.nextDouble();
    return sqrt(-2.0 * log(u1)) * cos(2.0 * pi * u2);
  }

  // ---------------------------------------------------------------------------
  // Exact Forward & Reverse-Mode Autodiff matching `fedmind_edge_regressor.onnx`
  // ---------------------------------------------------------------------------

  _FullForwardCache _forwardFull({
    required Map<String, Float32List> weights,
    required Float32List fusedLatents,
    required Float32List audioBase,
    required Float32List visualBase,
    required Float32List textBase,
  }) {
    // 6 kombinasi input koalisi internal regressor:
    // 0: (a, v, t)   -> sAll
    // 1: (a, vb, tb) -> sA
    // 2: (ab, v, tb) -> sV
    // 3: (ab, vb, t) -> sT
    // 4: (ab, v, t)  -> sVT
    // 5: (a, vb, t)  -> sAT
    final a = fusedLatents.sublist(0, latentDim);
    final v = fusedLatents.sublist(latentDim, latentDim * 2);
    final t = fusedLatents.sublist(latentDim * 2, fusedDim);

    final cAll = _forwardCore(weights, fusedLatents);
    final cA = _forwardCore(weights, _concat3(a, visualBase, textBase));
    final cV = _forwardCore(weights, _concat3(audioBase, v, textBase));
    final cT = _forwardCore(weights, _concat3(audioBase, visualBase, t));
    final cVT = _forwardCore(weights, _concat3(audioBase, v, t));
    final cAT = _forwardCore(weights, _concat3(a, visualBase, t));

    final sAll = cAll.out;
    final sA = cA.out;
    final sV = cV.out;
    final sT = cT.out;
    final sVT = cVT.out;
    final sAT = cAT.out;

    // Mask presence (konstanta identik dengan ONNX: 9.999999747378752e-6)
    final meanDiffT = _meanSqDiff(t, textBase);
    final meanDiffA = _meanSqDiff(a, audioBase);
    final meanDiffV = _meanSqDiff(v, visualBase);
    final hasText = meanDiffT > 1e-5 ? 1.0 : 0.0;
    final hasAv = (meanDiffA + meanDiffV) > 1e-5 ? 1.0 : 0.0;
    final hasBoth = hasText * hasAv;

    // Rule 1: High text severity floor
    final sigT = _sigmoid((sT - 11.0) * 1.5);
    final w1 = sigT * hasBoth;
    final maxVtAt = sVT >= sAT ? sVT : sAT;
    final bestT = sT >= maxVtAt ? sT : maxVtAt;
    final blend1 = 0.75 * bestT + 0.25 * sAll;
    final floor1 = sAll >= blend1 ? sAll : blend1;
    final y1 = (1.0 - w1) * sAll + w1 * floor1;

    // Rule 2: Concordant high A+V floor when text is low
    final sigA = _sigmoid((sA - 8.0) * 1.5);
    final sigV = _sigmoid((sV - 8.0) * 1.5);
    final sigTLow = _sigmoid((9.0 - sT) * 1.5);
    final w2 = sigA * sigV * sigTLow * hasBoth;
    final blend2 = 0.550000011920929 * (sA + sV);
    final floor2 = y1 >= blend2 ? y1 : blend2;
    final pred = (1.0 - w2) * y1 + w2 * floor2;

    return _FullForwardCache(
      cAll: cAll,
      cA: cA,
      cV: cV,
      cT: cT,
      cVT: cVT,
      cAT: cAT,
      hasBoth: hasBoth,
      sigT: sigT,
      w1: w1,
      maxVtAt: maxVtAt,
      bestT: bestT,
      blend1: blend1,
      floor1: floor1,
      y1: y1,
      sigA: sigA,
      sigV: sigV,
      sigTLow: sigTLow,
      w2: w2,
      blend2: blend2,
      floor2: floor2,
      pred: pred,
    );
  }

  void _backwardFull({
    required Map<String, Float32List> weights,
    required _FullForwardCache fwd,
    required double dPred,
    required Map<String, Float32List> grads,
  }) {
    final sAll = fwd.cAll.out;
    final sT = fwd.cT.out;
    final sVT = fwd.cVT.out;
    final sAT = fwd.cAT.out;

    // Backward Rule 2: pred = (1 - w2) * y1 + w2 * floor2
    double dY1 = dPred * (1.0 - fwd.w2);
    final dFloor2 = dPred * fwd.w2;
    final dW2 = dPred * (fwd.floor2 - fwd.y1);

    double dSA = 0.0;
    double dSV = 0.0;
    double dST = 0.0;
    double dSVT = 0.0;
    double dSAT = 0.0;
    double dSAll = 0.0;

    // floor2 = max(y1, 0.55 * (sA + sV))
    if (fwd.y1 >= fwd.blend2) {
      dY1 += dFloor2;
    } else {
      const c2 = 0.550000011920929;
      dSA += dFloor2 * c2;
      dSV += dFloor2 * c2;
    }

    // w2 = sigA * sigV * sigTLow * hasBoth
    if (fwd.hasBoth > 0.0) {
      final dSigA = dW2 * fwd.sigV * fwd.sigTLow * fwd.hasBoth;
      final dSigV = dW2 * fwd.sigA * fwd.sigTLow * fwd.hasBoth;
      final dSigTLow = dW2 * fwd.sigA * fwd.sigV * fwd.hasBoth;
      dSA += dSigA * fwd.sigA * (1.0 - fwd.sigA) * 1.5;
      dSV += dSigV * fwd.sigV * (1.0 - fwd.sigV) * 1.5;
      dST += dSigTLow * fwd.sigTLow * (1.0 - fwd.sigTLow) * (-1.5);
    }

    // Backward Rule 1: y1 = (1 - w1) * sAll + w1 * floor1
    dSAll += dY1 * (1.0 - fwd.w1);
    final dFloor1 = dY1 * fwd.w1;
    final dW1 = dY1 * (fwd.floor1 - sAll);

    // floor1 = max(sAll, 0.75 * bestT + 0.25 * sAll)
    if (sAll >= fwd.blend1) {
      dSAll += dFloor1;
    } else {
      dSAll += dFloor1 * 0.25;
      final dBestT = dFloor1 * 0.75;
      if (sT >= fwd.maxVtAt) {
        dST += dBestT;
      } else if (sVT >= sAT) {
        dSVT += dBestT;
      } else {
        dSAT += dBestT;
      }
    }

    // w1 = sigT * hasBoth
    if (fwd.hasBoth > 0.0) {
      final dSigT = dW1 * fwd.hasBoth;
      dST += dSigT * fwd.sigT * (1.0 - fwd.sigT) * 1.5;
    }

    // Backprop ke 6 panggilan f_core yang memiliki bobot bersama
    if (dSAll != 0.0) _backwardCore(weights, fwd.cAll, dSAll, grads);
    if (dSA != 0.0) _backwardCore(weights, fwd.cA, dSA, grads);
    if (dSV != 0.0) _backwardCore(weights, fwd.cV, dSV, grads);
    if (dST != 0.0) _backwardCore(weights, fwd.cT, dST, grads);
    if (dSVT != 0.0) _backwardCore(weights, fwd.cVT, dSVT, grads);
    if (dSAT != 0.0) _backwardCore(weights, fwd.cAT, dSAT, grads);
  }

  _CoreForwardCache _forwardCore(
    Map<String, Float32List> w,
    Float32List x,
  ) {
    // 1. gate_net: Linear(384->64) -> LN(64) -> GELU -> Linear(64->3) -> Sigmoid -> +0.5
    final g0 = _linearForward(
      x,
      w['regressor.gate_net.0.weight']!,
      w['regressor.gate_net.0.bias']!,
      64,
      fusedDim,
    );
    final gLn = _layerNormForward(
      g0,
      w['regressor.gate_net.1.weight']!,
      w['regressor.gate_net.1.bias']!,
    );
    final gAct = _geluForward(gLn.out);
    final g3 = _linearForward64(
      gAct,
      w['regressor.gate_net.3.weight']!,
      w['regressor.gate_net.3.bias']!,
      3,
      64,
    );
    final gSig = Float64List(3);
    final gateScale = Float64List(3);
    for (int i = 0; i < 3; i++) {
      gSig[i] = _sigmoid(g3[i]);
      gateScale[i] = gSig[i] + 0.5;
    }

    // 2. Modality gating: xGated = [x_a * gateScale[0], x_v * gateScale[1], x_t * gateScale[2]]
    final xGated = Float64List(fusedDim);
    for (int i = 0; i < latentDim; i++) {
      xGated[i] = x[i] * gateScale[0];
      xGated[latentDim + i] = x[latentDim + i] * gateScale[1];
      xGated[latentDim * 2 + i] = x[latentDim * 2 + i] * gateScale[2];
    }

    // 3. mlp: Linear(384->128) -> LN(128) -> GELU -> Linear(128->64) -> LN(64) -> GELU -> Linear(64->1)
    final m0 = _linearForward64(
      xGated,
      w['regressor.mlp.0.weight']!,
      w['regressor.mlp.0.bias']!,
      128,
      fusedDim,
    );
    final mLn1 = _layerNormForward(
      m0,
      w['regressor.mlp.1.weight']!,
      w['regressor.mlp.1.bias']!,
    );
    final mAct1 = _geluForward(mLn1.out);

    final m4 = _linearForward64(
      mAct1,
      w['regressor.mlp.4.weight']!,
      w['regressor.mlp.4.bias']!,
      64,
      128,
    );
    final mLn2 = _layerNormForward(
      m4,
      w['regressor.mlp.5.weight']!,
      w['regressor.mlp.5.bias']!,
    );
    final mAct2 = _geluForward(mLn2.out);

    final m8 = _linearForward64(
      mAct2,
      w['regressor.mlp.8.weight']!,
      w['regressor.mlp.8.bias']!,
      1,
      64,
    );

    return _CoreForwardCache(
      x: x,
      gLn: gLn,
      gAct: gAct,
      gSig: gSig,
      gateScale: gateScale,
      xGated: xGated,
      mLn1: mLn1,
      mAct1: mAct1,
      mLn2: mLn2,
      mAct2: mAct2,
      out: m8[0],
    );
  }

  void _backwardCore(
    Map<String, Float32List> w,
    _CoreForwardCache c,
    double dOut,
    Map<String, Float32List> grads,
  ) {
    // 1. Backward mlp.8: Linear(64->1)
    final dM8 = Float64List(1)..[0] = dOut;
    final dMAct2 = _linearBackward(
      input: c.mAct2,
      weight: w['regressor.mlp.8.weight']!,
      dOut: dM8,
      dWeight: grads['regressor.mlp.8.weight']!,
      dBias: grads['regressor.mlp.8.bias']!,
      outDim: 1,
      inDim: 64,
    );

    // 2. Backward GELU + LN(64) + mlp.4: Linear(128->64)
    final dMLn2Out = _geluBackward(c.mLn2.out, dMAct2);
    final dM4 = _layerNormBackward(
      ln: c.mLn2,
      gamma: w['regressor.mlp.5.weight']!,
      dOut: dMLn2Out,
      dGamma: grads['regressor.mlp.5.weight']!,
      dBeta: grads['regressor.mlp.5.bias']!,
    );
    final dMAct1 = _linearBackward(
      input: c.mAct1,
      weight: w['regressor.mlp.4.weight']!,
      dOut: dM4,
      dWeight: grads['regressor.mlp.4.weight']!,
      dBias: grads['regressor.mlp.4.bias']!,
      outDim: 64,
      inDim: 128,
    );

    // 3. Backward GELU + LN(128) + mlp.0: Linear(384->128)
    final dMLn1Out = _geluBackward(c.mLn1.out, dMAct1);
    final dM0 = _layerNormBackward(
      ln: c.mLn1,
      gamma: w['regressor.mlp.1.weight']!,
      dOut: dMLn1Out,
      dGamma: grads['regressor.mlp.1.weight']!,
      dBeta: grads['regressor.mlp.1.bias']!,
    );
    final dXGated = _linearBackward(
      input: c.xGated,
      weight: w['regressor.mlp.0.weight']!,
      dOut: dM0,
      dWeight: grads['regressor.mlp.0.weight']!,
      dBias: grads['regressor.mlp.0.bias']!,
      outDim: 128,
      inDim: fusedDim,
    );

    // 4. Backward modality gating -> dGateScale[0..2] -> dG3[0..2]
    final dG3 = Float64List(3);
    for (int mIdx = 0; mIdx < 3; mIdx++) {
      double dot = 0.0;
      final base = mIdx * latentDim;
      for (int i = 0; i < latentDim; i++) {
        dot += dXGated[base + i] * c.x[base + i];
      }
      final s = c.gSig[mIdx];
      dG3[mIdx] = dot * s * (1.0 - s);
    }

    // 5. Backward gate_net.3: Linear(64->3)
    final dGAct = _linearBackward(
      input: c.gAct,
      weight: w['regressor.gate_net.3.weight']!,
      dOut: dG3,
      dWeight: grads['regressor.gate_net.3.weight']!,
      dBias: grads['regressor.gate_net.3.bias']!,
      outDim: 3,
      inDim: 64,
    );

    // 6. Backward GELU + LN(64) + gate_net.0: Linear(384->64)
    final dGLnOut = _geluBackward(c.gLn.out, dGAct);
    final dG0 = _layerNormBackward(
      ln: c.gLn,
      gamma: w['regressor.gate_net.1.weight']!,
      dOut: dGLnOut,
      dGamma: grads['regressor.gate_net.1.weight']!,
      dBeta: grads['regressor.gate_net.1.bias']!,
    );
    final x64 = Float64List(fusedDim);
    for (int i = 0; i < fusedDim; i++) {
      x64[i] = c.x[i];
    }
    _linearBackward(
      input: x64,
      weight: w['regressor.gate_net.0.weight']!,
      dOut: dG0,
      dWeight: grads['regressor.gate_net.0.weight']!,
      dBias: grads['regressor.gate_net.0.bias']!,
      outDim: 64,
      inDim: fusedDim,
    );
  }

  // ---------------------------------------------------------------------------
  // Primitive Tensor Ops (Float64 internal accumulation for numerical parity)
  // ---------------------------------------------------------------------------

  static Float64List _linearForward(
    Float32List x,
    Float32List weight,
    Float32List bias,
    int outDim,
    int inDim,
  ) {
    final out = Float64List(outDim);
    for (int o = 0; o < outDim; o++) {
      double sum = bias[o];
      final rowOff = o * inDim;
      for (int i = 0; i < inDim; i++) {
        sum += weight[rowOff + i] * x[i];
      }
      out[o] = sum;
    }
    return out;
  }

  static Float64List _linearForward64(
    Float64List x,
    Float32List weight,
    Float32List bias,
    int outDim,
    int inDim,
  ) {
    final out = Float64List(outDim);
    for (int o = 0; o < outDim; o++) {
      double sum = bias[o];
      final rowOff = o * inDim;
      for (int i = 0; i < inDim; i++) {
        sum += weight[rowOff + i] * x[i];
      }
      out[o] = sum;
    }
    return out;
  }

  static Float64List _linearBackward({
    required Float64List input,
    required Float32List weight,
    required Float64List dOut,
    required Float32List dWeight,
    required Float32List dBias,
    required int outDim,
    required int inDim,
  }) {
    final dIn = Float64List(inDim);
    for (int o = 0; o < outDim; o++) {
      final dy = dOut[o];
      dBias[o] = (dBias[o] + dy);
      final rowOff = o * inDim;
      for (int i = 0; i < inDim; i++) {
        dWeight[rowOff + i] = (dWeight[rowOff + i] + dy * input[i]);
        dIn[i] += dy * weight[rowOff + i];
      }
    }
    return dIn;
  }

  static _LayerNormCache _layerNormForward(
    Float64List x,
    Float32List gamma,
    Float32List beta,
  ) {
    final n = x.length;
    double mean = 0.0;
    for (int i = 0; i < n; i++) {
      mean += x[i];
    }
    mean /= n;

    double variance = 0.0;
    for (int i = 0; i < n; i++) {
      final d = x[i] - mean;
      variance += d * d;
    }
    variance /= n;

    final invStd = 1.0 / sqrt(variance + _lnEps);
    final xHat = Float64List(n);
    final out = Float64List(n);
    for (int i = 0; i < n; i++) {
      final h = (x[i] - mean) * invStd;
      xHat[i] = h;
      out[i] = h * gamma[i] + beta[i];
    }
    return _LayerNormCache(xHat: xHat, out: out, invStd: invStd);
  }

  static Float64List _layerNormBackward({
    required _LayerNormCache ln,
    required Float32List gamma,
    required Float64List dOut,
    required Float32List dGamma,
    required Float32List dBeta,
  }) {
    final n = dOut.length;
    final dxHat = Float64List(n);
    double sumDxHat = 0.0;
    double sumDxHatXHat = 0.0;

    for (int i = 0; i < n; i++) {
      final dy = dOut[i];
      dGamma[i] = (dGamma[i] + dy * ln.xHat[i]);
      dBeta[i] = (dBeta[i] + dy);
      final dh = dy * gamma[i];
      dxHat[i] = dh;
      sumDxHat += dh;
      sumDxHatXHat += dh * ln.xHat[i];
    }

    final meanDxHat = sumDxHat / n;
    final meanDxHatXHat = sumDxHatXHat / n;
    final dX = Float64List(n);
    for (int i = 0; i < n; i++) {
      dX[i] = ln.invStd * (dxHat[i] - meanDxHat - ln.xHat[i] * meanDxHatXHat);
    }
    return dX;
  }

  static Float64List _geluForward(Float64List x) {
    final out = Float64List(x.length);
    for (int i = 0; i < x.length; i++) {
      final xi = x[i];
      out[i] = 0.5 * xi * (1.0 + _erf(xi * _invSqrt2));
    }
    return out;
  }

  static Float64List _geluBackward(Float64List x, Float64List dOut) {
    final dX = Float64List(x.length);
    for (int i = 0; i < x.length; i++) {
      final xi = x[i];
      final cdf = 0.5 * (1.0 + _erf(xi * _invSqrt2));
      final pdf = _invSqrt2Pi * exp(-0.5 * xi * xi);
      dX[i] = dOut[i] * (cdf + xi * pdf);
    }
    return dX;
  }

  /// Aproksimasi erf(x) Abramowitz & Stegun 7.1.26 (galat maks < 1.5e-7).
  static double _erf(double x) {
    final sign = x < 0 ? -1.0 : 1.0;
    final ax = x.abs();
    const p = 0.3275911;
    const a1 = 0.254829592;
    const a2 = -0.284496736;
    const a3 = 1.421413741;
    const a4 = -1.453152027;
    const a5 = 1.061405429;
    final t = 1.0 / (1.0 + p * ax);
    final y = 1.0 -
        (((((a5 * t + a4) * t) + a3) * t + a2) * t + a1) * t * exp(-ax * ax);
    return sign * y;
  }

  static double _sigmoid(double x) {
    if (x >= 0) {
      final z = exp(-x);
      return 1.0 / (1.0 + z);
    } else {
      final z = exp(x);
      return z / (1.0 + z);
    }
  }

  static double _meanSqDiff(Float32List a, Float32List b) {
    double sum = 0.0;
    for (int i = 0; i < a.length; i++) {
      final d = a[i] - b[i];
      sum += d * d;
    }
    return sum / a.length;
  }

  static Float32List _concat3(Float32List a, Float32List b, Float32List c) {
    final out = Float32List(fusedDim);
    out.setRange(0, latentDim, a);
    out.setRange(latentDim, latentDim * 2, b);
    out.setRange(latentDim * 2, fusedDim, c);
    return out;
  }

  static Map<String, Float32List> _cloneTensors(Map<String, Float32List> src) {
    return {
      for (final spec in tensorSpecs)
        spec.name: Float32List.fromList(src[spec.name]!),
    };
  }

  static Map<String, Float32List> _zeroTensors() {
    return {
      for (final spec in tensorSpecs) spec.name: Float32List(spec.numel),
    };
  }

  /// Helper opsional untuk membuat base64 JSON kecil (debugging/testing).
  static String summarizeWeights(Map<String, Float32List> w) {
    return jsonEncode({
      for (final spec in tensorSpecs)
        spec.name: {
          'numel': w[spec.name]?.length ?? 0,
          'first': w[spec.name]?.isNotEmpty == true ? w[spec.name]![0] : 0.0,
        },
    });
  }
}

class _LayerNormCache {
  final Float64List xHat;
  final Float64List out;
  final double invStd;

  const _LayerNormCache({
    required this.xHat,
    required this.out,
    required this.invStd,
  });
}

class _CoreForwardCache {
  final Float32List x;
  final _LayerNormCache gLn;
  final Float64List gAct;
  final Float64List gSig;
  final Float64List gateScale;
  final Float64List xGated;
  final _LayerNormCache mLn1;
  final Float64List mAct1;
  final _LayerNormCache mLn2;
  final Float64List mAct2;
  final double out;

  const _CoreForwardCache({
    required this.x,
    required this.gLn,
    required this.gAct,
    required this.gSig,
    required this.gateScale,
    required this.xGated,
    required this.mLn1,
    required this.mAct1,
    required this.mLn2,
    required this.mAct2,
    required this.out,
  });
}

class _FullForwardCache {
  final _CoreForwardCache cAll;
  final _CoreForwardCache cA;
  final _CoreForwardCache cV;
  final _CoreForwardCache cT;
  final _CoreForwardCache cVT;
  final _CoreForwardCache cAT;
  final double hasBoth;
  final double sigT;
  final double w1;
  final double maxVtAt;
  final double bestT;
  final double blend1;
  final double floor1;
  final double y1;
  final double sigA;
  final double sigV;
  final double sigTLow;
  final double w2;
  final double blend2;
  final double floor2;
  final double pred;

  const _FullForwardCache({
    required this.cAll,
    required this.cA,
    required this.cV,
    required this.cT,
    required this.cVT,
    required this.cAT,
    required this.hasBoth,
    required this.sigT,
    required this.w1,
    required this.maxVtAt,
    required this.bestT,
    required this.blend1,
    required this.floor1,
    required this.y1,
    required this.sigA,
    required this.sigV,
    required this.sigTLow,
    required this.w2,
    required this.blend2,
    required this.floor2,
    required this.pred,
  });
}
