import 'dart:convert';

import 'package:fedmind_mobile_app/core/services/clinical_security_service.dart';
import 'package:fedmind_mobile_app/data/datasources/screening_local_datasource.dart';
import 'package:fedmind_mobile_app/data/models/multimodal_inspection_models.dart';
import 'package:fedmind_mobile_app/data/models/screening_models.dart';
import 'package:fedmind_mobile_app/presentation/widgets/app_lock_gate.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('Clinical PHI at-rest encryption in ScreeningLocalDataSource', () {
    test('stores ENC1 ciphertext in SQLite, decrypts round-trip, and reads legacy plaintext', () async {
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: ScreeningLocalDataSource.databaseVersion,
          onCreate: ScreeningLocalDataSource.onCreate,
        ),
      );
      addTearDown(() async => db.close());

      final security = ClinicalSecurityService.inMemory(
        onEncryptPhi: (plain) async {
          if (plain.startsWith('ENC1:')) return plain;
          return 'ENC1:${base64Encode(utf8.encode(plain))}';
        },
        onDecryptPhi: (stored) async {
          if (!stored.startsWith('ENC1:')) return stored;
          return utf8.decode(base64Decode(stored.substring(5)));
        },
      );

      final ds = ScreeningLocalDataSource(
        initialDatabase: db,
        securityService: security,
      );

      const secretTranscript = 'Pasien mengeluhkan kelelahan kronis rahasia.';
      const secretSoap = 'SOAP rencana psikoterapi rahasia.';

      final screening = ScreeningResponse(
        screeningId: 'SCR-SEC-01',
        participantId: 'P-SEC-01',
        status: 'completed',
        prediction: PredictionResult(
          phq8Score: 14.0,
          riskProbabilityProxy: 0.78,
          binaryPrediction: 'depression_risk',
          riskCategory: 'moderate',
        ),
        clinicalNarrative: 'Ringkasan klinis terenkripsi.',
        clinicalVerification: const ClinicalVerificationData(
          isVerified: true,
          concordanceStatus: 'valid',
          groundTruthPhq8: 14.0,
          deviationDelta: 0.0,
          soapSubjective: secretSoap,
          verifiedAt: '2026-12-13T10:05:00Z',
        ),
        createdAt: '2026-12-13T10:00:00Z',
      );

      final inspection = const MultimodalInspectionData(
        participantId: 'P-SEC-01',
        videoPath: '/private/rec_sec_01.mp4',
        isFromRealVideo: true,
        videoDurationSec: 30.0,
        framesAnalyzed: 60,
        facesDetected: 58,
        faceDetectionRatePct: 96.7,
        avgFaceConfidence: 0.92,
        avgHeadPitchDeg: -1.5,
        avgHeadYawDeg: 0.8,
        facialAffectTitle: 'Afek datar',
        facialAffectDescription: 'Ekspresi minimal.',
        actionUnitScores: {'AU04': 0.5},
        visualFrames: [],
        audioSampleRate: 16000,
        totalAudioSamples: 480000,
        audioWaveformBars: [0.1, 0.2],
        pitchContourHz: [130.0],
        avgPitchHz: 130.0,
        pitchStdHz: 4.5,
        voicedRatioPct: 60.0,
        pauseRatioPct: 40.0,
        jitterPct: 1.0,
        shimmerPct: 1.8,
        vocalProsodyTitle: 'Prosodi tenang',
        vocalProsodyDescription: 'Variasi nada rendah.',
        fullTranscript: secretTranscript,
        transcriptSegments: [],
        detectedKeywords: ['kelelahan'],
        emotionalValence: -0.5,
        selfPronounCount: 1,
        linguisticTitle: 'Valensi negatif',
        linguisticDescription: 'Indikasi kelelahan.',
        sampleVisualVector: [0.1],
        sampleAudioVector: [0.2],
        sampleTextVector: [0.3],
      );

      await ds.insertOrUpdateScreening(
        screening: screening,
        inspectionData: inspection,
        videoPath: '/private/rec_sec_01.mp4',
      );

      // Raw SQLite row must NOT contain plaintext PHI
      final rawRows = await db.query(
        ScreeningLocalDataSource.tableName,
        where: 'screening_id = ?',
        whereArgs: ['SCR-SEC-01'],
      );
      expect(rawRows.length, equals(1));
      final rawResultCol = rawRows.first['full_result_json'] as String;
      final rawInspCol = rawRows.first['inspection_json'] as String;
      expect(rawResultCol.startsWith('ENC1:'), isTrue);
      expect(rawInspCol.startsWith('ENC1:'), isTrue);
      expect(rawResultCol.contains(secretSoap), isFalse);
      expect(rawInspCol.contains(secretTranscript), isFalse);

      // Decrypted retrieval returns original models intact
      final loaded = await ds.getScreeningDetail('SCR-SEC-01');
      expect(loaded?.clinicalVerification?.soapSubjective, equals(secretSoap));

      final loadedInsp = await ds.getInspectionData('SCR-SEC-01');
      expect(loadedInsp?.fullTranscript, equals(secretTranscript));
      expect(loadedInsp?.videoPath, equals('/private/rec_sec_01.mp4'));

      final history = await ds.getScreeningHistory();
      expect(history.length, equals(1));
      expect(history.first.isVerified, isTrue);
      expect(history.first.groundTruthPhq8, equals(14.0));

      // clearVideoPath updates encrypted inspection_json without leaking plaintext
      await ds.clearVideoPath('SCR-SEC-01');
      final rawAfterClear = await db.query(
        ScreeningLocalDataSource.tableName,
        columns: ['inspection_json', 'video_path'],
        where: 'screening_id = ?',
        whereArgs: ['SCR-SEC-01'],
      );
      final encAfterClear = rawAfterClear.first['inspection_json'] as String;
      expect(encAfterClear.startsWith('ENC1:'), isTrue);
      expect(encAfterClear.contains(secretTranscript), isFalse);
      expect(rawAfterClear.first['video_path'], isNull);

      final inspAfterClear = await ds.getInspectionData('SCR-SEC-01');
      expect(inspAfterClear?.videoPath, isNull);
      expect(inspAfterClear?.fullTranscript, equals(secretTranscript));

      // Legacy plaintext row remains readable for backward compatibility
      await db.insert(ScreeningLocalDataSource.tableName, {
        'screening_id': 'SCR-LEGACY-01',
        'participant_id': 'P-LEG',
        'created_at': '2026-12-01T00:00:00Z',
        'status': 'completed',
        'full_result_json': jsonEncode(
          ScreeningResponse(
            screeningId: 'SCR-LEGACY-01',
            participantId: 'P-LEG',
            status: 'completed',
            clinicalNarrative: 'Legacy plaintext record',
          ).toJson(),
        ),
      });
      final legacyLoaded = await ds.getScreeningDetail('SCR-LEGACY-01');
      expect(legacyLoaded?.clinicalNarrative, equals('Legacy plaintext record'));
    });
  });

  group('AppLockGate widget tests', () {
    testWidgets('renders child immediately when no PIN is configured', (tester) async {
      final svc = ClinicalSecurityService.inMemory(
        onHasAppPin: () async => false,
        onIsDeviceSecure: () async => false,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: AppLockGate(
            securityService: svc,
            child: const Scaffold(body: Text('Clinical Home Content')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Clinical Home Content'), findsOneWidget);
      expect(find.text('Konsol Klinisi Terkunci'), findsNothing);
    });

    testWidgets('locks screen when PIN is active, rejects wrong PIN, and unlocks on valid PIN', (tester) async {
      final svc = ClinicalSecurityService.inMemory(
        onHasAppPin: () async => true,
        onIsDeviceSecure: () async => false,
        onVerifyAppPin: (pin) async {
          if (pin == '246810') {
            return const PinVerifyResult(ok: true);
          }
          return const PinVerifyResult(ok: false, remainingAttempts: 4);
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: AppLockGate(
            securityService: svc,
            child: const Scaffold(body: Text('Unlocked Clinical Dashboard')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Konsol Klinisi Terkunci'), findsOneWidget);
      expect(find.text('Unlocked Clinical Dashboard'), findsNothing);

      // Wrong PIN shows error
      await tester.enterText(find.byKey(const Key('appLockPinField')), '111111');
      await tester.tap(find.byKey(const Key('appLockSubmitBtn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('PIN salah'), findsOneWidget);
      expect(find.text('Unlocked Clinical Dashboard'), findsNothing);

      // Correct PIN unlocks child
      await tester.enterText(find.byKey(const Key('appLockPinField')), '246810');
      await tester.tap(find.byKey(const Key('appLockSubmitBtn')));
      await tester.pumpAndSettle();
      expect(find.text('Unlocked Clinical Dashboard'), findsOneWidget);
      expect(find.text('Konsol Klinisi Terkunci'), findsNothing);
    });
  });
}
