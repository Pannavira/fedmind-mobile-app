import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';

import '../../data/models/screening_models.dart';
import '../../data/repositories/screening_repository.dart';
import 'fl_local_dataset_store.dart';

/// Seeder data uji klinis (khusus mode debug/pengujian) untuk menghasilkan 30 kasus
/// terverifikasi realistis berdasarkan interpolasi manifold fitur E-DAIC asli
/// (`p600_features.json` & `p716_features.json`), menjalankan inferensi ONNX nyata
/// di perangkat, lalu menyimpannya ke `fedmind_clinical.db` dan `fedmind_fl_samples.db`.
class FlDemoDatasetSeeder {
  static const String demoIdPrefix = 'SCR-FL-DEMO-';

  /// 30 skor ground-truth PHQ-8 terdistribusi merata pada seluruh spektrum klinis (1..23):
  /// 6 Minimal, 6 Mild, 6 Moderate, 6 Moderately Severe, 6 Severe.
  static const List<double> defaultPhq8Cohort = [
    1.0, 2.0, 2.0, 3.0, 3.0, 4.0,
    5.0, 6.0, 7.0, 7.0, 8.0, 9.0,
    10.0, 11.0, 11.0, 12.0, 13.0, 14.0,
    15.0, 16.0, 17.0, 17.0, 18.0, 19.0,
    20.0, 20.0, 21.0, 22.0, 22.0, 23.0,
  ];

  /// Membuat [count] kasus uji terverifikasi (default 30) lengkap dengan inferensi ONNX
  /// dan vektor laten 384D asli agar siap dilatih on-device dan diunggah ke server FL.
  static Future<int> seedVerifiedCohort({
    required ScreeningRepository repository,
    required FlLocalDatasetStore flDatasetStore,
    int count = 30,
    void Function(int completed, int total)? onProgress,
  }) async {
    final p600Raw =
        jsonDecode(await rootBundle.loadString('assets/samples/p600_features.json'))
            as Map<String, dynamic>;
    final p716Raw =
        jsonDecode(await rootBundle.loadString('assets/samples/p716_features.json'))
            as Map<String, dynamic>;

    final aLow = _toDoubleList(p600Raw['audio_features']);
    final vLow = _toDoubleList(p600Raw['visual_features']);
    final tLow = _toDoubleList(p600Raw['text_features']);

    final aHigh = _toDoubleList(p716Raw['audio_features']);
    final vHigh = _toDoubleList(p716Raw['visual_features']);
    final tHigh = _toDoubleList(p716Raw['text_features']);

    final rng = Random(202604);
    final safeCount = count.clamp(1, 50);
    final nowUtc = DateTime.now().toUtc();

    await repository.localInferenceService.initialize();

    int seeded = 0;
    for (int i = 0; i < safeCount; i++) {
      final targetPhq8 = defaultPhq8Cohort[i % defaultPhq8Cohort.length];
      final baseAlpha = ((targetPhq8 - 2.0) / 18.0).clamp(0.0, 1.0);

      // Variasi ringan antar-modalitas agar setiap pasien memiliki profil multimodal unik
      final alphaAudio = (baseAlpha + _gaussian(rng) * 0.10).clamp(0.0, 1.0);
      final alphaVisual = (baseAlpha + _gaussian(rng) * 0.12).clamp(0.0, 1.0);
      final alphaText = (baseAlpha + _gaussian(rng) * 0.08).clamp(0.0, 1.0);

      final audioFeat = _interpolateWithJitter(aLow, aHigh, alphaAudio, 0.04, rng);
      final visualFeat = _interpolateWithJitter(vLow, vHigh, alphaVisual, 0.04, rng);
      final textFeat = _interpolateWithJitter(tLow, tHigh, alphaText, 0.03, rng);

      final indexStr = (i + 1).toString().padLeft(2, '0');
      final screeningId = '$demoIdPrefix$indexStr';
      final participantId = 'FL-COHORT-$indexStr';
      final createdAt = nowUtc.subtract(Duration(minutes: (safeCount - i) * 7));

      final rawResult = await repository.executeLocalScreening(
        participantId: participantId,
        textFeatures: textFeat,
        audioFeatures: audioFeat,
        visualFeatures: visualFeat,
        sessionId: screeningId,
        counselorNote:
            'Kasus uji kohort FL terverifikasi (target PHQ-8: ${targetPhq8.toStringAsFixed(0)}/24).',
      );

      final predScore = rawResult.prediction?.phq8Score ?? targetPhq8;
      final delta = double.parse((predScore - targetPhq8).toStringAsFixed(2));
      final concordance = delta.abs() <= 2.5
          ? 'concordant'
          : (delta > 0 ? 'overestimated' : 'underestimated');

      final verification = ClinicalVerificationData(
        isVerified: true,
        concordanceStatus: concordance,
        groundTruthPhq8: targetPhq8,
        deviationDelta: delta,
        visualPlausible: true,
        audioPlausible: true,
        textPlausible: true,
        soapSubjective:
            'Wawancara klinis uji FL kohort #$indexStr (skor acuan PHQ-8: ${targetPhq8.toStringAsFixed(0)}).',
        soapObjective:
            'Prediksi awal on-device ${predScore.toStringAsFixed(2)} (selisih ${delta >= 0 ? '+' : ''}${delta.toStringAsFixed(2)}).',
        soapAssessment: _severityLabel(targetPhq8),
        soapPlan: 'Disertakan dalam pelatihan lokal Federated Learning.',
        verifiedBy: 'FL Cohort Seeder (Debug)',
        verifiedAt: createdAt.toIso8601String(),
        validatorName: 'Tim Validasi FL',
        validatorRole: 'Psikolog Klinis',
        includeInFlTraining: true,
      );

      final verifiedScreening = ScreeningResponse(
        screeningId: screeningId,
        participantId: participantId,
        status: rawResult.status,
        prediction: rawResult.prediction,
        patientModalityAttribution: rawResult.patientModalityAttribution,
        globalReference: rawResult.globalReference,
        qualityFlags: rawResult.qualityFlags,
        clinicalNarrative: rawResult.clinicalNarrative,
        model: rawResult.model,
        xai: rawResult.xai,
        disclaimer: rawResult.disclaimer,
        createdAt: createdAt.toIso8601String(),
        completedAt: createdAt.toIso8601String(),
        clinicalVerification: verification,
        sessionType: 'clinical',
        initialCounselorNote: 'Data uji kohort FL #$indexStr',
      );

      await repository.saveLocalScreeningRecord(screening: verifiedScreening);

      final aLat = repository.localInferenceService.lastAudioLatent;
      final vLat = repository.localInferenceService.lastVisualLatent;
      final tLat = repository.localInferenceService.lastTextLatent;
      if (aLat != null && vLat != null && tLat != null) {
        await flDatasetStore.saveLatents(
          screeningId: screeningId,
          audioLatent: aLat,
          visualLatent: vLat,
          textLatent: tLat,
          isSimulation: false,
        );
        await flDatasetStore.attachClinicalLabel(
          screeningId: screeningId,
          groundTruthPhq8: targetPhq8,
          includeInFl: true,
        );
      }

      seeded++;
      onProgress?.call(seeded, safeCount);
      await Future<void>.delayed(Duration.zero);
    }

    return seeded;
  }

  /// Menghapus hanya data uji (`SCR-FL-DEMO-*`) dari SQLite klinis dan FL lokal
  /// tanpa menyentuh catatan pasien riil.
  static Future<int> clearSeededCases({
    required ScreeningRepository repository,
    required FlLocalDatasetStore flDatasetStore,
  }) async {
    final history = await repository.getLocalScreeningHistory(limit: 200);
    int removed = 0;
    for (final item in history) {
      if (item.screeningId.startsWith(demoIdPrefix)) {
        await repository.deleteLocalScreening(item.screeningId);
        await flDatasetStore.deleteSample(item.screeningId);
        removed++;
      }
    }
    return removed;
  }

  static List<double> _toDoubleList(dynamic raw) {
    return (raw as List).map((e) => (e as num).toDouble()).toList();
  }

  static List<double> _interpolateWithJitter(
    List<double> low,
    List<double> high,
    double alpha,
    double relNoise,
    Random rng,
  ) {
    final n = min(low.length, high.length);
    final out = List<double>.filled(n, 0.0);
    for (int i = 0; i < n; i++) {
      final base = low[i] * (1.0 - alpha) + high[i] * alpha;
      final span = (high[i] - low[i]).abs();
      final noise = _gaussian(rng) * (span * relNoise + 1e-4);
      out[i] = base + noise;
    }
    return out;
  }

  static double _gaussian(Random rng) {
    final u1 = max(1e-12, rng.nextDouble());
    final u2 = rng.nextDouble();
    return sqrt(-2.0 * log(u1)) * cos(2.0 * pi * u2);
  }

  static String _severityLabel(double phq8) {
    if (phq8 < 5) return 'Minimal / Normal (PHQ-8 < 5)';
    if (phq8 < 10) return 'Gejala Ringan (PHQ-8 5–9)';
    if (phq8 < 15) return 'Depresi Sedang (PHQ-8 10–14)';
    if (phq8 < 20) return 'Depresi Sedang-Berat (PHQ-8 15–19)';
    return 'Depresi Berat (PHQ-8 ≥ 20)';
  }
}
