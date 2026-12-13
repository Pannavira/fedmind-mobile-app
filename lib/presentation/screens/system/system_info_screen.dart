import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../core/constants/app_metadata.dart';
import '../../../core/services/clinical_security_service.dart';
import '../../../core/services/local_preprocessing_service.dart';
import '../../../data/models/federated_learning_models.dart';
import '../../providers/federated_learning_provider.dart';
import '../../providers/screening_provider.dart';
import '../../widgets/app_lock_gate.dart';
import '../../widgets/clinical_disclaimer_dialog.dart';
import '../../widgets/runtime_requirements_section.dart';
import '../federated/federated_learning_hub_screen.dart';

class SystemInfoScreen extends StatelessWidget {
  const SystemInfoScreen({super.key});

  static const Color _brandTeal = Color(0xFF18B2AC);
  static const Color _brandTealDark = Color(0xFF0D9488);
  static const Color _softMintBg = Color(0xFFE6F7F6);
  static const Color _textPrimary = Color(0xFF1E293B);
  static const Color _textSecondary = Color(0xFF64748B);
  static const Color _textMuted = Color(0xFF94A3B8);
  static const Color _cardBorder = Color(0xFFE2E8F0);

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<ScreeningProvider>();
    final flProvider = FederatedLearningProvider.maybeOf(context);
    final flModelInfo = flProvider?.modelInfo ?? const FlGlobalModelInfo();
    final flDataset = flProvider?.datasetSummary ?? const FlLocalDatasetSummary();
    final flConnection =
        flProvider?.connectionStatus ?? FlConnectionStatus.simulatedReady;
    final flMinSamples = flProvider?.config.minVerifiedSamples ?? 3;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: const Color(0xFFF8FAFC),
        body: RefreshIndicator(
          color: _brandTeal,
          onRefresh: () async {
            await provider.checkServerHealth();
            await provider.fetchHistory(limit: 50);
          },
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              // Header Teal Gradient
              SliverToBoxAdapter(
                child: Container(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      colors: [_brandTeal, _brandTealDark],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                  ),
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(24, 20, 24, 26),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.18),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: const Icon(
                                  Icons.hub_rounded,
                                  color: Colors.white,
                                  size: 24,
                                ),
                              ),
                              const SizedBox(width: 14),
                              const Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Node & Sistem',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 22,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: -0.3,
                                      ),
                                    ),
                                    SizedBox(height: 2),
                                    Text(
                                      'Telemetri Federated Learning & CDSS',
                                      style: TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          // Chip Status Node
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.16),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(
                                    color: provider.isServerOnline
                                        ? const Color(0xFF6EE7B7)
                                        : const Color(0xFFFDE68A),
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Flexible(
                                  child: Text(
                                    provider.isServerOnline
                                        ? 'Edge Node Aktif • Komputasi On-Device Siap'
                                        : 'Menyiapkan Edge Runtime On-Device...',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

              // Content Body
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 110),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // SECTION 0: Konsol Federated Learning Klien
                      _buildSectionTitle('Federated Learning Klien (On-Device)'),
                      const SizedBox(height: 8),
                      _buildCard(
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: _softMintBg,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: const Icon(
                                  Icons.device_hub_rounded,
                                  color: _brandTealDark,
                                  size: 22,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'Ronde Global #${flModelInfo.activeRound} • ${flModelInfo.modelVersion}',
                                      style: const TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w800,
                                        color: _textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      '${flConnection.label} • ${flDataset.eligibleForFlCount}/$flMinSamples kasus siap latih',
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        color: _textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          const Text(
                            'Kelola koneksi aggregator server FL, kebijakan privasi DP-SGD, kesiapan sampel terverifikasi, dan riwayat sinkronisasi bobot.',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: _textSecondary,
                              height: 1.4,
                            ),
                          ),
                          const SizedBox(height: 14),
                          SizedBox(
                            width: double.infinity,
                            child: ElevatedButton.icon(
                              onPressed: () {
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        const FederatedLearningHubScreen(),
                                  ),
                                );
                              },
                              icon: const Icon(
                                Icons.model_training_rounded,
                                size: 18,
                              ),
                              label: const Text(
                                'Buka Konsol Federated Learning',
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: _brandTealDark,
                                foregroundColor: Colors.white,
                                elevation: 0,
                                padding:
                                    const EdgeInsets.symmetric(vertical: 12),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 24),

                      // SECTION 1: Status Node FL & Spesifikasi
                      _buildSectionTitle('Arsitektur Federated Learning (Model 3 Edge)'),
                      const SizedBox(height: 8),
                      _buildCard(
                        children: [
                          _buildDetailRow(
                            icon: Icons.hub_rounded,
                            title: provider.selectedModelVariant.selectorTitle,
                            subtitle: provider.selectedModelVariant.settingsSummary,
                            highlightColor: _brandTealDark,
                          ),
                          const Divider(height: 24, color: Color(0xFFF1F5F9)),
                          _buildDetailRow(
                            icon: Icons.memory_rounded,
                            title: 'Model Checkpoint',
                            subtitle:
                                '${provider.selectedModelVariant.checkpointLabel} \u2022 ${provider.selectedModelVariant.checkpointFileName}',
                          ),
                          const Divider(height: 20, color: Color(0xFFF1F5F9)),
                          _buildDetailRow(
                            icon: Icons.functions_rounded,
                            title: 'Baseline Shapley E[f(X)]',
                            subtitle:
                                '${provider.repository.localInferenceService.v000Baseline.toStringAsFixed(2)} poin PHQ-8 (Threshold \u2265 ${provider.repository.localInferenceService.binaryThreshold.toStringAsFixed(1)})',
                          ),
                          const Divider(height: 20, color: Color(0xFFF1F5F9)),
                          _buildDetailRow(
                            icon: Icons.layers_outlined,
                            title: 'Dimensi Vektor Fitur',
                            subtitle:
                                'Visual: 75D FACS \u2022 Audio: 248D COVAREP \u2022 Teks: 768D Multilingual-E5 INT4 (${provider.selectedModelVariant.latentDim}D Laten \u00D7 3)',
                          ),
                          const Divider(height: 20, color: Color(0xFFF1F5F9)),
                          _buildDetailRow(
                            icon: Icons.security_rounded,
                            title: 'Privasi & Keamanan',
                            subtitle: 'Zero Cloud Media Upload • Inferensi 100% on-device di memori ponsel',
                            highlightColor: const Color(0xFF059669),
                          ),
                          const Divider(height: 20, color: Color(0xFFF1F5F9)),
                          const RuntimeRequirementsSection(),
                        ],
                      ),
                      const SizedBox(height: 24),

                      // SECTION 2: Diagnostik Runtime On-Device
                      _buildSectionTitle('Diagnostik Runtime On-Device'),
                      const SizedBox(height: 8),
                      _buildCard(
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: provider.isModelLoaded
                                      ? const Color(0xFFECFDF5)
                                      : const Color(0xFFFFFBEB),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Icon(
                                  provider.isModelLoaded
                                      ? Icons.verified_rounded
                                      : Icons.hourglass_bottom_rounded,
                                  color: provider.isModelLoaded
                                      ? const Color(0xFF059669)
                                      : const Color(0xFFD97706),
                                  size: 22,
                                ),
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      provider.isModelLoaded
                                          ? 'Engine ONNX Siap (On-Device)'
                                          : 'Menginisialisasi Engine ONNX...',
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700,
                                        color: _textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      provider.isModelLoaded
                                          ? 'Inferensi Model 3 & Multilingual-E5 berjalan lokal di perangkat (${provider.serverDevice})'
                                          : 'Ketuk tombol di bawah untuk memuat ulang sesi ONNX lokal',
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        color: _textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 16),
                          SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              onPressed: provider.isCheckingHealth
                                  ? null
                                  : () async {
                                      await provider.checkServerHealth();
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              provider.isModelLoaded
                                                  ? 'Runtime ONNX Model 3 siap digunakan.'
                                                  : (provider.errorMessage ??
                                                      'Gagal memuat runtime ONNX lokal.'),
                                            ),
                                            duration: const Duration(
                                              seconds: 2,
                                            ),
                                          ),
                                        );
                                      }
                                    },
                              icon: provider.isCheckingHealth
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: _brandTealDark,
                                      ),
                                    )
                                  : const Icon(Icons.memory_rounded, size: 18),
                              label: Text(
                                provider.isCheckingHealth
                                    ? 'Memeriksa...'
                                    : 'Verifikasi Engine ONNX On-Device',
                              ),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: _brandTealDark,
                                side: const BorderSide(
                                  color: Color(0xFFCBD5E1),
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 24),

                      // SECTION 3: Pedoman CDSS & Etika Klinis
                      _buildSectionTitle(
                        'Etika & Protokol Keputusan Klinis (CDSS)',
                      ),
                      const SizedBox(height: 8),
                      _buildCard(
                        children: [
                          const Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.info_outline_rounded,
                                color: _brandTealDark,
                                size: 20,
                              ),
                              SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'FedMind dirancang sebagai Clinical Decision Support System (CDSS) pendamping konselor. Hasil model bukan vonis medis definitif dan wajib diverifikasi oleh tenaga kesehatan (Human-in-the-Loop).',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: _textSecondary,
                                    height: 1.45,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 16),
                          const Text(
                            'Kategori Skor PHQ-8 Model 3 (Kalibrasi Cut-Off \u2265 9.4):',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: _textPrimary,
                            ),
                          ),
                          const SizedBox(height: 10),
                          _buildPhqScaleRow(
                            '0 \u2013 7.9',
                            'Risiko Rendah / Minimal',
                            const Color(0xFF10B981),
                          ),
                          _buildPhqScaleRow(
                            '8.0 \u2013 9.3',
                            'Borderline / Pemantauan Subklinis',
                            const Color(0xFFF59E0B),
                          ),
                          _buildPhqScaleRow(
                            '9.4 \u2013 14.9',
                            'Depresi Sedang (Positif Ambang \u2265 9.4)',
                            const Color(0xFFF97316),
                          ),
                          _buildPhqScaleRow(
                            '15.0 \u2013 24.0',
                            'Depresi Berat (Prioritas Tinggi)',
                            const Color(0xFFEF4444),
                          ),
                          const SizedBox(height: 16),
                          SizedBox(
                            width: double.infinity,
                            child: ElevatedButton.icon(
                              onPressed: () =>
                                  ClinicalDisclaimerDialog.show(context),
                              icon: const Icon(
                                Icons.gpp_good_outlined,
                                size: 18,
                              ),
                              label: const Text('Buka Lembar Protokol Lengkap'),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: _brandTeal,
                                foregroundColor: Colors.white,
                                elevation: 0,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 24),

                      // SECTION 4: Ringkasan Penyimpanan Lokal
                      _buildSectionTitle('Penyimpanan Database Lokal (SQLite)'),
                      const SizedBox(height: 8),
                      _buildCard(
                        children: [
                          Row(
                            children: [
                              _buildStatBlock(
                                'Total Sesi',
                                '${provider.historyItems.length}',
                                _textPrimary,
                              ),
                              _buildStatBlock(
                                'Terverifikasi',
                                '${provider.verifiedCasesCount}',
                                const Color(0xFF059669),
                              ),
                              _buildStatBlock(
                                'Perlu Review',
                                '${provider.pendingVerificationCount}',
                                const Color(0xFFD97706),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          const Text(
                            'Semua rekaman hasil skrining dan catatan SOAP tersimpan aman dalam database lokal SQLite di memori aplikasi.',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: _textMuted,
                              height: 1.4,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 24),

                      // SECTION 4.5: Keamanan Data & Kunci Klinisi
                      _buildSectionTitle('Keamanan Data & Kunci Klinisi'),
                      const SizedBox(height: 8),
                      const _ClinicalSecurityCard(),
                      const SizedBox(height: 24),

                      // SECTION 5: Tentang Aplikasi
                      Center(
                        child: Column(
                          children: [
                            Text(
                              'FED-MIND CLINICAL WORKSTATION',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 0.6,
                                color: _textMuted.withValues(alpha: 0.8),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Versi ${AppMetadata.appVersion} • ${AppMetadata.modelReleaseLabel}',
                              style: const TextStyle(
                                fontSize: 11,
                                color: _textMuted,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSectionTitle(String title) {
    return Text(
      title,
      style: const TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w800,
        color: _textPrimary,
        letterSpacing: -0.2,
      ),
    );
  }

  Widget _buildCard({required List<Widget> children}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: _cardBorder),
        boxShadow: const [
          BoxShadow(
            color: Color(0x060F172A),
            blurRadius: 14,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }

  Widget _buildDetailRow({
    required IconData icon,
    required String title,
    required String subtitle,
    Color? highlightColor,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: _softMintBg,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(icon, color: _brandTealDark, size: 18),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: _textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 11.5,
                  color: highlightColor ?? _textSecondary,
                  fontWeight: highlightColor != null
                      ? FontWeight.w600
                      : FontWeight.w400,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPhqScaleRow(String range, String label, Color color) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 52,
            child: Text(
              range,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ),
          Expanded(
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: _textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatBlock(String label, String value, Color color) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          children: [
            Text(
              value,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: color,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              style: const TextStyle(
                fontSize: 11,
                color: _textSecondary,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ClinicalSecurityCard extends StatefulWidget {
  const _ClinicalSecurityCard();

  @override
  State<_ClinicalSecurityCard> createState() => _ClinicalSecurityCardState();
}

class _ClinicalSecurityCardState extends State<_ClinicalSecurityCard> {
  static const Color _brandTealDark = Color(0xFF0D9488);
  static const Color _softMintBg = Color(0xFFE6F7F6);
  static const Color _textPrimary = Color(0xFF1E293B);
  static const Color _textSecondary = Color(0xFF64748B);
  static const Color _cardBorder = Color(0xFFE2E8F0);

  bool _hasPin = false;
  bool _loading = true;

  ClinicalSecurityService _resolveService() {
    try {
      return Provider.of<ClinicalSecurityService>(context, listen: false);
    } on ProviderNotFoundException {
      return const ClinicalSecurityService();
    }
  }

  @override
  void initState() {
    super.initState();
    _refreshStatus();
  }

  Future<void> _refreshStatus() async {
    bool hasPin = false;
    try {
      hasPin = await _resolveService().hasAppPin();
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _hasPin = hasPin;
      _loading = false;
    });
  }

  Future<void> _showSetOrChangePinDialog() async {
    final currentPinCtrl = TextEditingController();
    final newPinCtrl = TextEditingController();
    final confirmPinCtrl = TextEditingController();
    String? errorMsg;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              title: Text(
                _hasPin ? 'Ubah PIN Klinisi' : 'Aktifkan PIN Klinisi',
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_hasPin) ...[
                    TextField(
                      controller: currentPinCtrl,
                      obscureText: true,
                      keyboardType: TextInputType.number,
                      maxLength: 8,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      decoration: const InputDecoration(
                        labelText: 'PIN Saat Ini',
                        counterText: '',
                      ),
                    ),
                    const SizedBox(height: 10),
                  ],
                  TextField(
                    controller: newPinCtrl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 8,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: 'PIN Baru (4–8 digit, disarankan 6 digit)',
                      counterText: '',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: confirmPinCtrl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 8,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: 'Konfirmasi PIN Baru',
                      counterText: '',
                    ),
                  ),
                  if (errorMsg != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      errorMsg!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFFDC2626),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('Batal'),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _brandTealDark,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: () async {
                    final svc = _resolveService();
                    if (_hasPin) {
                      final verify = await svc.verifyAppPin(
                        currentPinCtrl.text.trim(),
                      );
                      if (!verify.ok) {
                        setDialogState(() {
                          errorMsg = verify.lockedSeconds > 0
                              ? 'Terkunci ${verify.lockedSeconds} detik.'
                              : 'PIN saat ini salah (sisa ${verify.remainingAttempts}x).';
                        });
                        return;
                      }
                    }
                    final nextPin = newPinCtrl.text.trim();
                    final confirm = confirmPinCtrl.text.trim();
                    if (nextPin.length < 4 || nextPin.length > 8) {
                      setDialogState(
                        () => errorMsg = 'PIN harus terdiri dari 4–8 digit angka.',
                      );
                      return;
                    }
                    if (nextPin != confirm) {
                      setDialogState(
                        () => errorMsg = 'Konfirmasi PIN tidak cocok.',
                      );
                      return;
                    }
                    final ok = await svc.setAppPin(nextPin);
                    if (!ctx.mounted) return;
                    if (!ok) {
                      setDialogState(
                        () => errorMsg = 'Keystore perangkat tidak tersedia.',
                      );
                      return;
                    }
                    Navigator.of(ctx).pop(true);
                  },
                  child: const Text('Simpan PIN'),
                ),
              ],
            );
          },
        );
      },
    );

    currentPinCtrl.dispose();
    newPinCtrl.dispose();
    confirmPinCtrl.dispose();

    if (saved == true && mounted) {
      await _refreshStatus();
      if (!mounted) return;
      await AppLockGate.maybeOf(context)?.refreshPinStatus();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('PIN Klinisi berhasil disimpan di Android Keystore.'),
          backgroundColor: _brandTealDark,
        ),
      );
    }
  }

  Future<void> _showDisablePinDialog() async {
    final pinCtrl = TextEditingController();
    String? errorMsg;

    final cleared = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              title: const Text(
                'Nonaktifkan PIN Klinisi',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    'Masukkan PIN saat ini untuk menonaktifkan kunci konsol.',
                    style: TextStyle(fontSize: 12.5, color: _textSecondary),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: pinCtrl,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 8,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: const InputDecoration(
                      labelText: 'PIN Saat Ini',
                      counterText: '',
                    ),
                  ),
                  if (errorMsg != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      errorMsg!,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFFDC2626),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('Batal'),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFDC2626),
                    foregroundColor: Colors.white,
                  ),
                  onPressed: () async {
                    final svc = _resolveService();
                    final verify = await svc.verifyAppPin(pinCtrl.text.trim());
                    if (!verify.ok) {
                      setDialogState(() {
                        errorMsg = verify.lockedSeconds > 0
                            ? 'Terkunci ${verify.lockedSeconds} detik.'
                            : 'PIN salah (sisa ${verify.remainingAttempts}x).';
                      });
                      return;
                    }
                    await svc.clearAppPin();
                    if (ctx.mounted) Navigator.of(ctx).pop(true);
                  },
                  child: const Text('Nonaktifkan'),
                ),
              ],
            );
          },
        );
      },
    );

    pinCtrl.dispose();

    if (cleared == true && mounted) {
      await _refreshStatus();
      if (!mounted) return;
      await AppLockGate.maybeOf(context)?.refreshPinStatus();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('PIN Klinisi dinonaktifkan.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: _cardBorder),
        boxShadow: const [
          BoxShadow(
            color: Color(0x060F172A),
            blurRadius: 14,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: _softMintBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(
                  Icons.enhanced_encryption_rounded,
                  color: _brandTealDark,
                  size: 18,
                ),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Enkripsi PHI Lokal: AES-256-GCM Keystore',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: _textPrimary,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Hasil skrining, transkrip, & catatan SOAP di SQLite dienkripsi dengan kunci perangkat keras.',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: _textSecondary,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const Divider(height: 22, color: Color(0xFFF1F5F9)),
          Row(
            children: [
              Icon(
                _hasPin ? Icons.lock_rounded : Icons.lock_open_rounded,
                size: 18,
                color: _hasPin ? const Color(0xFF059669) : _textSecondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _loading
                      ? 'Memeriksa status kunci...'
                      : (_hasPin
                          ? 'PIN Klinisi Aktif (Otomatis kunci saat idle)'
                          : 'Kunci PIN Klinisi Belum Diaktifkan'),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: _hasPin ? const Color(0xFF059669) : _textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ElevatedButton.icon(
                onPressed: _loading ? null : _showSetOrChangePinDialog,
                icon: Icon(
                  _hasPin ? Icons.password_rounded : Icons.lock_outline_rounded,
                  size: 16,
                ),
                label: Text(_hasPin ? 'Ubah PIN Klinisi' : 'Aktifkan PIN Klinisi'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: _brandTealDark,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
              if (_hasPin) ...[
                OutlinedButton.icon(
                  onPressed: () => AppLockGate.maybeOf(context)?.lockNow(),
                  icon: const Icon(Icons.phonelink_lock_rounded, size: 16),
                  label: const Text('Kunci Konsol Sekarang'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: _brandTealDark,
                    side: const BorderSide(color: Color(0xFF99F6E4)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: _showDisablePinDialog,
                  icon: const Icon(Icons.no_encryption_outlined, size: 16),
                  label: const Text('Nonaktifkan PIN'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFDC2626),
                    side: const BorderSide(color: Color(0xFFFCA5A5)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}
