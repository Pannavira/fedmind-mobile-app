import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/foundation.dart' show kDebugMode, kReleaseMode;
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../core/services/fl_demo_dataset_seeder.dart';
import '../../../data/models/federated_learning_models.dart';
import '../../providers/federated_learning_provider.dart';
import '../../providers/screening_provider.dart';

/// Layar utama konsol Federated Learning pada sisi klien Android.
///
/// Menyiapkan alur konfigurasi server aggregator, pemantauan kesiapan kasus
/// klinis terverifikasi, kontrol privasi & guardrail perangkat, eksekusi
/// pelatihan lokal on-device, serta riwayat konvergensi antar-ronde.
class FederatedLearningHubScreen extends StatefulWidget {
  const FederatedLearningHubScreen({super.key});

  @override
  State<FederatedLearningHubScreen> createState() =>
      _FederatedLearningHubScreenState();
}

class _FederatedLearningHubScreenState
    extends State<FederatedLearningHubScreen> {
  static const Color _brandTeal = Color(0xFF18B2AC);
  static const Color _brandTealDark = Color(0xFF0D9488);
  static const Color _softMintBg = Color(0xFFE6F7F6);
  static const Color _textPrimary = Color(0xFF1E293B);
  static const Color _textSecondary = Color(0xFF64748B);
  static const Color _textMuted = Color(0xFF94A3B8);
  static const Color _cardBorder = Color(0xFFE2E8F0);

  FederatedLearningProvider? _fallbackProvider;
  late final TextEditingController _serverUrlCtrl;
  late final TextEditingController _nodeIdCtrl;
  late final TextEditingController _clinicLabelCtrl;
  late final TextEditingController _clientTokenCtrl;
  bool _controllersInitialized = false;
  bool _obscureToken = true;
  bool _clearStoredTokenRequested = false;
  bool _isSeedingDemo = false;
  int _seedCompleted = 0;
  int _seedTotal = 30;

  @override
  void initState() {
    super.initState();
    _serverUrlCtrl = TextEditingController();
    _nodeIdCtrl = TextEditingController();
    _clinicLabelCtrl = TextEditingController();
    _clientTokenCtrl = TextEditingController();
  }

  void _syncControllersFromConfig(FlClientConfig cfg) {
    _serverUrlCtrl.text = cfg.serverUrl;
    _nodeIdCtrl.text = cfg.nodeId;
    _clinicLabelCtrl.text = cfg.clinicLabel;
    if (cfg.hasClientToken && _clientTokenCtrl.text.isEmpty) {
      _clientTokenCtrl.text = cfg.clientToken!;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final flProvider = _resolveProvider(listen: false);
    if (!_controllersInitialized) {
      _syncControllersFromConfig(flProvider.config);
      _controllersInitialized = true;
      flProvider.initialize().then((_) {
        if (!mounted) return;
        final refreshed = flProvider.config;
        if (_serverUrlCtrl.text.isEmpty ||
            _serverUrlCtrl.text == const FlClientConfig().serverUrl) {
          _serverUrlCtrl.text = refreshed.serverUrl;
        }
        if (_nodeIdCtrl.text.isEmpty ||
            _nodeIdCtrl.text == 'CLINIC-NODE-01') {
          _nodeIdCtrl.text = refreshed.nodeId;
        }
        if (_clinicLabelCtrl.text.isEmpty ||
            _clinicLabelCtrl.text == const FlClientConfig().clinicLabel) {
          _clinicLabelCtrl.text = refreshed.clinicLabel;
        }
        if (_clientTokenCtrl.text.isEmpty && refreshed.hasClientToken) {
          _clientTokenCtrl.text = refreshed.clientToken!;
        }
        setState(() {});
      });
    }

    // Sinkronkan jumlah kasus terverifikasi dari ScreeningProvider bila tersedia
    try {
      final screeningProvider = context.read<ScreeningProvider>();
      flProvider.syncDatasetFromHistory(
        screeningProvider.historyItems,
        notify: false,
      );
    } on ProviderNotFoundException {
      // Tetap aman saat dibuka secara terisolasi.
    }
  }

  @override
  void dispose() {
    _serverUrlCtrl.dispose();
    _nodeIdCtrl.dispose();
    _clinicLabelCtrl.dispose();
    _clientTokenCtrl.dispose();
    _fallbackProvider?.dispose();
    super.dispose();
  }

  FederatedLearningProvider _resolveProvider({required bool listen}) {
    final existing = FederatedLearningProvider.maybeOf(context, listen: listen);
    if (existing != null) return existing;
    _fallbackProvider ??= FederatedLearningProvider();
    return _fallbackProvider!;
  }

  String _formatDateTime(DateTime dt) {
    return DateFormat('dd MMM yyyy, HH:mm').format(dt.toLocal());
  }

  Color _connectionBadgeColor(FlConnectionStatus status) {
    switch (status) {
      case FlConnectionStatus.connected:
        return const Color(0xFF10B981);
      case FlConnectionStatus.simulatedReady:
        return const Color(0xFF38BDF8);
      case FlConnectionStatus.connecting:
        return const Color(0xFFF59E0B);
      case FlConnectionStatus.authRequired:
        return const Color(0xFFF59E0B);
      case FlConnectionStatus.revoked:
      case FlConnectionStatus.unreachable:
        return const Color(0xFFEF4444);
      case FlConnectionStatus.disconnected:
        return const Color(0xFF94A3B8);
    }
  }

  Future<void> _handleSaveAndTestConnection(
    FederatedLearningProvider flProvider,
  ) async {
    final tokenText = _clientTokenCtrl.text.trim();
    await flProvider.updateServerIdentity(
      serverUrl: _serverUrlCtrl.text,
      nodeId: _nodeIdCtrl.text,
      clinicLabel: _clinicLabelCtrl.text,
      clientToken: tokenText.isNotEmpty ? tokenText : null,
      clearClientToken: _clearStoredTokenRequested && tokenText.isEmpty,
    );
    _clearStoredTokenRequested = false;
    final ok = await flProvider.testServerConnection();
    if (!mounted) return;
    final msg = flProvider.lastConnectionMessage ??
        (ok ? 'Koneksi server FL berhasil.' : 'Gagal menghubungi server FL.');
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: ok ? _brandTealDark : const Color(0xFFDC2626),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Future<void> _handlePullGlobalModel(
    FederatedLearningProvider flProvider,
  ) async {
    final ok = await flProvider.pullGlobalModelUpdate();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? flProvider.progress.statusMessage
              : (flProvider.errorMessage ?? 'Gagal menarik model global.'),
        ),
        backgroundColor: ok ? _brandTealDark : const Color(0xFFDC2626),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Future<void> _handleRunTraining(
    FederatedLearningProvider flProvider, {
    int? previewSampleOverride,
  }) async {
    final ok = await flProvider.runLocalTrainingAndSync(
      overrideSampleCount: previewSampleOverride,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? flProvider.progress.statusMessage
              : (flProvider.errorMessage ?? 'Pelatihan lokal tidak dapat dijalankan.'),
        ),
        backgroundColor: ok ? _brandTealDark : const Color(0xFFDC2626),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final existing = FederatedLearningProvider.maybeOf(context, listen: false);
    if (existing != null) {
      return _buildBody(context, context.watch<FederatedLearningProvider>());
    }

    _fallbackProvider ??= FederatedLearningProvider();
    return ChangeNotifierProvider<FederatedLearningProvider>.value(
      value: _fallbackProvider!,
      child: Builder(
        builder: (innerCtx) => _buildBody(
          innerCtx,
          innerCtx.watch<FederatedLearningProvider>(),
        ),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    FederatedLearningProvider flProvider,
  ) {
    final config = flProvider.config;
    final modelInfo = flProvider.modelInfo;
    final dataset = flProvider.datasetSummary;
    final progress = flProvider.progress;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: const Color(0xFFF8FAFC),
        body: RefreshIndicator(
          color: _brandTeal,
          onRefresh: () async {
            try {
              final screening = context.read<ScreeningProvider>();
              await screening.fetchHistory(limit: 50);
              flProvider.syncDatasetFromHistory(screening.historyItems);
            } on ProviderNotFoundException {
              // Abaikan jika dibuka tanpa ScreeningProvider
            }
            await flProvider.checkForGlobalRound();
          },
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              SliverToBoxAdapter(
                child: _buildHeader(
                  context,
                  flProvider: flProvider,
                  modelInfo: modelInfo,
                  dataset: dataset,
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 36),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (flProvider.errorMessage != null) ...[
                        _buildErrorBanner(
                          flProvider.errorMessage!,
                          onDismiss: flProvider.clearError,
                        ),
                        const SizedBox(height: 16),
                      ],
                      if (!config.usePreviewSimulation &&
                          modelInfo.intakePaused) ...[
                        _buildStatusNoticeBanner(
                          icon: Icons.pause_circle_outline_rounded,
                          bgColor: const Color(0xFFFFFBEB),
                          borderColor: const Color(0xFFFDE68A),
                          fgColor: const Color(0xFF92400E),
                          message:
                              'Penerimaan pembaruan FL sedang dijeda oleh operator server (intake_paused). Anda masih dapat menarik model global yang sudah diterbitkan.',
                        ),
                        const SizedBox(height: 14),
                      ],
                      if (!config.usePreviewSimulation &&
                          (flProvider.connectionStatus ==
                                  FlConnectionStatus.authRequired ||
                              flProvider.connectionStatus ==
                                  FlConnectionStatus.revoked)) ...[
                        _buildStatusNoticeBanner(
                          icon: flProvider.connectionStatus ==
                                  FlConnectionStatus.revoked
                              ? Icons.block_rounded
                              : Icons.vpn_key_outlined,
                          bgColor: const Color(0xFFFEF2F2),
                          borderColor: const Color(0xFFFECACA),
                          fgColor: const Color(0xFF991B1B),
                          message: flProvider.connectionStatus ==
                                  FlConnectionStatus.revoked
                              ? 'Perangkat ini telah dicabut oleh administrator server FL. Terbitkan token baru di Konsol Operator.'
                              : 'Server FL memerlukan Token Perangkat Klinik (fmc_...). Masukkan token dari Konsol Operator lalu tekan Simpan & Uji Koneksi.',
                        ),
                        const SizedBox(height: 14),
                      ],

                      // SECTION 1: Koneksi Server & Identitas Node
                      _buildSectionTitle('Koneksi Aggregator & Identitas Node'),
                      const SizedBox(height: 8),
                      _buildServerConnectionCard(
                        flProvider: flProvider,
                        config: config,
                        modelInfo: modelInfo,
                      ),
                      const SizedBox(height: 22),

                      // SECTION 2: Kesiapan Dataset & Siklus Pelatihan Lokal
                      _buildSectionTitle(
                        'Kesiapan Dataset Lokal & Pelatihan On-Device',
                      ),
                      const SizedBox(height: 8),
                      _buildTrainingCycleCard(
                        flProvider: flProvider,
                        config: config,
                        dataset: dataset,
                        progress: progress,
                      ),
                      const SizedBox(height: 22),

                      // SECTION 3: Kebijakan Partisipasi & Privasi
                      _buildSectionTitle('Kebijakan Partisipasi & Privasi'),
                      const SizedBox(height: 8),
                      _buildPolicyAndPrivacyCard(
                        flProvider: flProvider,
                        config: config,
                      ),
                      const SizedBox(height: 22),

                      // SECTION 4: Riwayat Ronde & Kurva Konvergensi
                      _buildSectionTitle('Riwayat Ronde & Konvergensi MAE'),
                      const SizedBox(height: 8),
                      _buildRoundHistoryCard(flProvider),

                      if (kDebugMode) ...[
                        const SizedBox(height: 22),
                        _buildSectionTitle('Alat Uji Kohort FL (Debug Only)'),
                        const SizedBox(height: 8),
                        _buildDebugSeederCard(flProvider),
                      ],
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

  Widget _buildHeader(
    BuildContext context, {
    required FederatedLearningProvider flProvider,
    required FlGlobalModelInfo modelInfo,
    required FlLocalDatasetSummary dataset,
  }) {
    final statusColor = _connectionBadgeColor(flProvider.connectionStatus);

    return Container(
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
          padding: const EdgeInsets.fromLTRB(16, 12, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  IconButton(
                    icon: const Icon(
                      Icons.arrow_back_ios_new_rounded,
                      color: Colors.white,
                      size: 20,
                    ),
                    onPressed: () => Navigator.of(context).pop(),
                    tooltip: 'Kembali',
                  ),
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.all(9),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(
                      Icons.device_hub_rounded,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Konsol Federated Learning',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 19,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.3,
                          ),
                        ),
                        SizedBox(height: 2),
                        Text(
                          'Pelatihan Lokal On-Device & Agregasi FedAvg',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 11,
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
                              color: statusColor,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 7),
                          Text(
                            flProvider.connectionStatus.label,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 11,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        'Ronde Aktif #${modelInfo.activeRound} • ${modelInfo.modelVersion}',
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
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Row(
                  children: [
                    _buildHeaderMetric(
                      label: 'Ronde Diikuti',
                      value: '${flProvider.roundHistory.length}',
                    ),
                    const SizedBox(width: 10),
                    _buildHeaderMetric(
                      label: 'Kasus Siap Latih',
                      value: '${dataset.eligibleForFlCount}',
                    ),
                    const SizedBox(width: 10),
                    _buildHeaderMetric(
                      label: 'Status Siklus',
                      value: flProvider.progress.stage == FlSyncStage.idle
                          ? 'Siaga'
                          : (flProvider.progress.stage == FlSyncStage.synced
                              ? 'Sinkron'
                              : (flProvider.isBusy ? 'Aktif' : 'Cek')),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeaderMetric({required String label, required String value}) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white.withValues(alpha: 0.18)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorBanner(String message, {required VoidCallback onDismiss}) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFFEF2F2),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFFECACA)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            Icons.error_outline_rounded,
            color: Color(0xFFDC2626),
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                fontSize: 12,
                color: Color(0xFF991B1B),
                fontWeight: FontWeight.w600,
                height: 1.4,
              ),
            ),
          ),
          InkWell(
            onTap: onDismiss,
            borderRadius: BorderRadius.circular(8),
            child: const Padding(
              padding: EdgeInsets.all(2),
              child: Icon(
                Icons.close_rounded,
                size: 18,
                color: Color(0xFF991B1B),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusNoticeBanner({
    required IconData icon,
    required Color bgColor,
    required Color borderColor,
    required Color fgColor,
    required String message,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: fgColor, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12,
                color: fgColor,
                fontWeight: FontWeight.w600,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildServerConnectionCard({
    required FederatedLearningProvider flProvider,
    required FlClientConfig config,
    required FlGlobalModelInfo modelInfo,
  }) {
    return _buildCard(
      children: [
        // Banner Mode Preview Klien (hanya tersedia di build non-rilis / debug)
        if (!kReleaseMode) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: config.usePreviewSimulation
                  ? const Color(0xFFF0F9FF)
                  : const Color(0xFFF0FDFA),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: config.usePreviewSimulation
                    ? const Color(0xFFBAE6FD)
                    : const Color(0xFF99F6E4),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  config.usePreviewSimulation
                      ? Icons.science_outlined
                      : Icons.cloud_sync_outlined,
                  color: config.usePreviewSimulation
                      ? const Color(0xFF0284C7)
                      : _brandTealDark,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        config.usePreviewSimulation
                            ? 'Mode Preview Klien (Simulasi Lokal)'
                            : 'Mode Server Aggregator Langsung (HTTP)',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: _textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        config.usePreviewSimulation
                            ? 'Aktifkan untuk menguji alur UI & simulasi ronde tanpa server.'
                            : 'Menghubungi endpoint /fl/health & /fl/clients/register pada URL aggregator.',
                        style: const TextStyle(
                          fontSize: 11,
                          color: _textSecondary,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: config.usePreviewSimulation,
                  activeThumbColor: _brandTealDark,
                  onChanged: flProvider.isBusy
                      ? null
                      : (val) => flProvider.setUsePreviewSimulation(val),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],

        const Text(
          'URL Aggregator Server FL',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: _textPrimary,
          ),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _serverUrlCtrl,
          enabled: !flProvider.isBusy,
          keyboardType: TextInputType.url,
          style: const TextStyle(fontSize: 13, color: _textPrimary),
          decoration: InputDecoration(
            hintText: kReleaseMode
                ? 'https://fl.fedmind.app'
                : 'https://fl.fedmind.app atau http://10.0.2.2:8000',
            hintStyle: const TextStyle(fontSize: 12, color: _textMuted),
            prefixIcon: const Icon(
              Icons.dns_outlined,
              size: 18,
              color: _brandTealDark,
            ),
            filled: true,
            fillColor: const Color(0xFFF8FAFC),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 12,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _cardBorder),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _cardBorder),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _brandTealDark, width: 1.4),
            ),
          ),
        ),
        const SizedBox(height: 12),

        const Text(
          'ID Node Klinik / Perangkat',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: _textPrimary,
          ),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _nodeIdCtrl,
          enabled: !flProvider.isBusy,
          style: const TextStyle(fontSize: 13, color: _textPrimary),
          decoration: InputDecoration(
            hintText: 'clinic-jakarta-01',
            hintStyle: const TextStyle(fontSize: 12, color: _textMuted),
            prefixIcon: const Icon(
              Icons.badge_outlined,
              size: 18,
              color: _brandTealDark,
            ),
            filled: true,
            fillColor: const Color(0xFFF8FAFC),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 12,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _cardBorder),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _cardBorder),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _brandTealDark, width: 1.4),
            ),
          ),
        ),
        const SizedBox(height: 12),

        const Text(
          'Label Klinik',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: _textPrimary,
          ),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _clinicLabelCtrl,
          enabled: !flProvider.isBusy,
          style: const TextStyle(fontSize: 13, color: _textPrimary),
          decoration: InputDecoration(
            hintText: 'Klinik Psikologi Edge Node',
            hintStyle: const TextStyle(fontSize: 12, color: _textMuted),
            prefixIcon: const Icon(
              Icons.local_hospital_outlined,
              size: 18,
              color: _brandTealDark,
            ),
            filled: true,
            fillColor: const Color(0xFFF8FAFC),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 12,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _cardBorder),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _cardBorder),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _brandTealDark, width: 1.4),
            ),
          ),
        ),
        const SizedBox(height: 12),

        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Expanded(
              child: Text(
                'Token Perangkat Klinik (Keystore)',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: _textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: config.hasClientToken
                    ? const Color(0xFFECFDF5)
                    : const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                config.hasClientToken ? 'Tersimpan Aman' : 'Belum Diisi',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: config.hasClientToken
                      ? const Color(0xFF059669)
                      : _textSecondary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _clientTokenCtrl,
          enabled: !flProvider.isBusy,
          obscureText: _obscureToken,
          autocorrect: false,
          enableSuggestions: false,
          style: const TextStyle(fontSize: 13, color: _textPrimary),
          decoration: InputDecoration(
            hintText: 'fmc_... (dari Konsol Operator Server FL)',
            hintStyle: const TextStyle(fontSize: 12, color: _textMuted),
            prefixIcon: const Icon(
              Icons.vpn_key_outlined,
              size: 18,
              color: _brandTealDark,
            ),
            suffixIcon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: Icon(
                    _obscureToken
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    size: 18,
                    color: _textSecondary,
                  ),
                  onPressed: () {
                    setState(() => _obscureToken = !_obscureToken);
                  },
                  tooltip: _obscureToken ? 'Tampilkan Token' : 'Sembunyikan Token',
                ),
                if (_clientTokenCtrl.text.isNotEmpty || config.hasClientToken)
                  IconButton(
                    icon: const Icon(
                      Icons.clear_rounded,
                      size: 18,
                      color: Color(0xFFDC2626),
                    ),
                    onPressed: flProvider.isBusy
                        ? null
                        : () {
                            setState(() {
                              _clientTokenCtrl.clear();
                              _clearStoredTokenRequested = true;
                            });
                          },
                    tooltip: 'Hapus Token',
                  ),
              ],
            ),
            filled: true,
            fillColor: const Color(0xFFF8FAFC),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 12,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _cardBorder),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _cardBorder),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: _brandTealDark, width: 1.4),
            ),
          ),
        ),
        const SizedBox(height: 14),

        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            onPressed: flProvider.isBusy
                ? null
                : () => _handleSaveAndTestConnection(flProvider),
            icon: flProvider.progress.stage == FlSyncStage.checkingConnection
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: _brandTealDark,
                    ),
                  )
                : const Icon(Icons.wifi_tethering_rounded, size: 18),
            label: Text(
              flProvider.progress.stage == FlSyncStage.checkingConnection
                  ? 'Menguji Koneksi...'
                  : 'Simpan & Uji Koneksi Server FL',
            ),
            style: OutlinedButton.styleFrom(
              foregroundColor: _brandTealDark,
              side: const BorderSide(color: Color(0xFF99F6E4), width: 1.3),
              backgroundColor: const Color(0xFFF0FDFA),
              padding: const EdgeInsets.symmetric(vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
          ),
        ),
        const Divider(height: 24, color: Color(0xFFF1F5F9)),

        _buildInfoRow(
          label: 'Sumber Checkpoint Aktif',
          value: modelInfo.checkpointSource,
        ),
        const SizedBox(height: 8),
        _buildInfoRow(
          label: 'Strategi Agregasi',
          value: modelInfo.aggregationStrategy,
        ),
        const SizedBox(height: 8),
        _buildInfoRow(
          label: 'Ronde Server Tersedia',
          value: modelInfo.availableServerRound != null
              ? 'Ronde #${modelInfo.availableServerRound} (${modelInfo.activeParticipants} node)'
              : 'Belum diperiksa',
        ),
        const SizedBox(height: 8),
        _buildInfoRow(
          label: 'Sinkronisasi Terakhir',
          value: modelInfo.lastSyncedAt != null
              ? _formatDateTime(modelInfo.lastSyncedAt!)
              : 'Belum pernah sinkron',
        ),
        if (flProvider.lastLatencyMs != null) ...[
          const SizedBox(height: 8),
          _buildInfoRow(
            label: 'Latensi Terakhir',
            value: '${flProvider.lastLatencyMs} ms',
          ),
        ],
      ],
    );
  }

  Widget _buildTrainingCycleCard({
    required FederatedLearningProvider flProvider,
    required FlClientConfig config,
    required FlLocalDatasetSummary dataset,
    required FlTrainingProgress progress,
  }) {
    final readyCount = dataset.eligibleForFlCount;
    final minRequired = config.minVerifiedSamples;
    final hasEnough = readyCount >= minRequired;

    return _buildCard(
      children: [
        // Banner jaminan privasi
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: const Color(0xFFECFDF5),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFFA7F3D0)),
          ),
          child: const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.verified_user_outlined,
                color: Color(0xFF059669),
                size: 19,
              ),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Zero Raw Data Upload: Hanya pembaruan bobot (ΔW) yang dikirim ke aggregator. Video, audio, transkrip, dan identitas pasien tetap di perangkat.',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Color(0xFF065F46),
                    fontWeight: FontWeight.w600,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),

        // Kesiapan Sampel Lokal
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Expanded(
              child: Text(
                'Kesiapan Kasus Terverifikasi',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: _textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '$readyCount / $minRequired min',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: hasEnough
                    ? const Color(0xFF059669)
                    : const Color(0xFFD97706),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: LinearProgressIndicator(
            value: flProvider.readinessFraction,
            minHeight: 8,
            backgroundColor: const Color(0xFFE2E8F0),
            valueColor: AlwaysStoppedAnimation<Color>(
              hasEnough ? const Color(0xFF10B981) : const Color(0xFFF59E0B),
            ),
          ),
        ),
        const SizedBox(height: 12),

        // Breakdown chips
        Row(
          children: [
            _buildMiniStat(
              label: 'Siap Latih',
              value: '${dataset.eligibleForFlCount}',
              color: const Color(0xFF059669),
            ),
            const SizedBox(width: 8),
            _buildMiniStat(
              label: 'Dikecualikan',
              value: '${dataset.excludedArtifactOrOptOutCount}',
              color: const Color(0xFFD97706),
            ),
            const SizedBox(width: 8),
            _buildMiniStat(
              label: 'Simulasi',
              value: '${dataset.simulationSessionsExcluded}',
              color: _textSecondary,
            ),
          ],
        ),
        const SizedBox(height: 16),

        // Indikator tahapan 3 langkah FL
        _buildPipelineStepper(progress.stage),
        const SizedBox(height: 14),

        // Status live progress bar
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: const Color(0xFFF8FAFC),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: _cardBorder),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      progress.stage.label,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: _textPrimary,
                      ),
                    ),
                  ),
                  if (progress.currentMae != null) ...[
                    const SizedBox(width: 8),
                    Text(
                      'MAE Lokal: ${progress.currentMae!.toStringAsFixed(2)}',
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: _brandTealDark,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Text(
                progress.statusMessage,
                style: const TextStyle(
                  fontSize: 11.5,
                  color: _textSecondary,
                  height: 1.35,
                ),
              ),
              if (flProvider.isBusy ||
                  progress.stage == FlSyncStage.synced) ...[
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: progress.progress.clamp(0.0, 1.0),
                    minHeight: 6,
                    backgroundColor: const Color(0xFFE2E8F0),
                    valueColor: const AlwaysStoppedAnimation<Color>(_brandTeal),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Tombol aksi utama
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: flProvider.isBusy
                    ? null
                    : () => flProvider.checkForGlobalRound(),
                icon: const Icon(Icons.refresh_rounded, size: 17),
                label: const Text('Cek Ronde'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: _textPrimary,
                  side: const BorderSide(color: Color(0xFFCBD5E1)),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              flex: 2,
              child: ElevatedButton.icon(
                onPressed: flProvider.canStartTrainingRound
                    ? () => _handleRunTraining(flProvider)
                    : null,
                icon: flProvider.isBusy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.model_training_rounded, size: 18),
                label: Text(
                  flProvider.isBusy
                      ? 'Memproses Ronde...'
                      : 'Latih & Sinkronkan FL',
                ),
                style: ElevatedButton.styleFrom(
                  backgroundColor: _brandTealDark,
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: const Color(0xFFCBD5E1),
                  disabledForegroundColor: const Color(0xFF64748B),
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
            ),
          ],
        ),

        // Tombol Tarik Model Global terbaru saat server menerbitkan ronde baru
        if (!config.usePreviewSimulation &&
            (flProvider.modelInfo.hasNewerRoundAvailable ||
                flProvider.modelInfo.serverRoundStatus == 'aggregating')) ...[
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: flProvider.isBusy
                  ? null
                  : () => _handlePullGlobalModel(flProvider),
              icon: const Icon(Icons.cloud_download_outlined, size: 18),
              label: Text(
                flProvider.modelInfo.hasNewerRoundAvailable
                    ? 'Tarik Model Global Terbaru (Ronde #${flProvider.modelInfo.availableServerRound})'
                    : 'Periksa & Tarik Hasil Agregasi Server',
              ),
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFF0284C7),
                side: const BorderSide(color: Color(0xFFBAE6FD), width: 1.3),
                backgroundColor: const Color(0xFFF0F9FF),
                padding: const EdgeInsets.symmetric(vertical: 11),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
        ],

        // Bantuan uji UI dry-run saat sampel riil belum memenuhi syarat di Mode Preview
        if (!kReleaseMode &&
            config.usePreviewSimulation &&
            !hasEnough &&
            !flProvider.isBusy) ...[
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: TextButton.icon(
              onPressed: config.participationEnabled
                  ? () => _handleRunTraining(
                        flProvider,
                        previewSampleOverride: config.minVerifiedSamples,
                      )
                  : null,
              icon: const Icon(Icons.play_circle_outline_rounded, size: 17),
              label: Text(
                'Jalankan Simulasi Dry-Run (${config.minVerifiedSamples} sampel sintetis)',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
              style: TextButton.styleFrom(
                foregroundColor: const Color(0xFF0284C7),
                backgroundColor: const Color(0xFFF0F9FF),
                padding: const EdgeInsets.symmetric(vertical: 10),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildPipelineStepper(FlSyncStage stage) {
    final step1Done = stage == FlSyncStage.trainingLocal ||
        stage == FlSyncStage.uploadingUpdate ||
        stage == FlSyncStage.synced;
    final step2Done =
        stage == FlSyncStage.uploadingUpdate || stage == FlSyncStage.synced;
    final step3Done = stage == FlSyncStage.synced;

    return Row(
      children: [
        _buildStageChip(
          index: '1',
          label: 'Unduh Global',
          active: stage == FlSyncStage.downloadingGlobalModel,
          done: step1Done,
        ),
        _buildStageConnector(done: step1Done),
        _buildStageChip(
          index: '2',
          label: 'Latih Lokal',
          active: stage == FlSyncStage.trainingLocal,
          done: step2Done,
        ),
        _buildStageConnector(done: step2Done),
        _buildStageChip(
          index: '3',
          label: 'Unggah ΔW',
          active: stage == FlSyncStage.uploadingUpdate,
          done: step3Done,
        ),
      ],
    );
  }

  Widget _buildStageChip({
    required String index,
    required String label,
    required bool active,
    required bool done,
  }) {
    final Color bgColor;
    final Color fgColor;
    if (done) {
      bgColor = const Color(0xFFECFDF5);
      fgColor = const Color(0xFF059669);
    } else if (active) {
      bgColor = _softMintBg;
      fgColor = _brandTealDark;
    } else {
      bgColor = const Color(0xFFF1F5F9);
      fgColor = _textSecondary;
    }

    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: active
                ? _brandTeal
                : (done ? const Color(0xFFA7F3D0) : _cardBorder),
          ),
        ),
        child: Column(
          children: [
            Icon(
              done
                  ? Icons.check_circle_rounded
                  : (active
                      ? Icons.sync_rounded
                      : Icons.radio_button_unchecked_rounded),
              size: 16,
              color: fgColor,
            ),
            const SizedBox(height: 4),
            Text(
              '$index. $label',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: fgColor,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStageConnector({required bool done}) {
    return Container(
      width: 12,
      height: 2,
      color: done ? const Color(0xFF10B981) : const Color(0xFFE2E8F0),
    );
  }

  Widget _buildPolicyAndPrivacyCard({
    required FederatedLearningProvider flProvider,
    required FlClientConfig config,
  }) {
    return _buildCard(
      children: [
        _buildSwitchRow(
          icon: Icons.hub_outlined,
          title: 'Partisipasi Federated Learning',
          subtitle:
              'Izinkan perangkat ikut pelatihan kolaboratif dari kasus terverifikasi.',
          value: config.participationEnabled,
          onChanged: flProvider.isBusy
              ? null
              : flProvider.setParticipationEnabled,
        ),
        const Divider(height: 20, color: Color(0xFFF1F5F9)),
        _buildSwitchRow(
          icon: Icons.wifi_rounded,
          title: 'Hanya Sinkronisasi via Wi-Fi',
          subtitle: 'Cegah unggahan delta bobot menggunakan paket data seluler.',
          value: config.wifiOnly,
          onChanged: flProvider.isBusy ? null : flProvider.setWifiOnly,
        ),
        const Divider(height: 20, color: Color(0xFFF1F5F9)),
        _buildSwitchRow(
          icon: Icons.battery_charging_full_rounded,
          title: 'Hanya Latih saat Mengisi Daya',
          subtitle:
              'Menjaga daya baterai ponsel saat menjalankan epoch pelatihan lokal.',
          value: config.chargingOnly,
          onChanged: flProvider.isBusy ? null : flProvider.setChargingOnly,
        ),
        const Divider(height: 20, color: Color(0xFFF1F5F9)),
        _buildSwitchRow(
          icon: Icons.shield_outlined,
          title: 'Differential Privacy (Clip ΔW + Noise)',
          subtitle:
              'Terapkan L2 delta clipping (C=${config.dpClipNorm.toStringAsFixed(1)}) & noise Gaussian kriptografis (Random.secure) sebelum unggah ΔW.',
          value: config.differentialPrivacyEnabled,
          onChanged: flProvider.isBusy
              ? null
              : flProvider.setDifferentialPrivacyEnabled,
        ),
        const Divider(height: 24, color: Color(0xFFF1F5F9)),

        // Local Epochs Selector (server-governed when connected in production mode)
        Builder(
          builder: (context) {
            final serverEpochs = flProvider.modelInfo.serverLocalEpochs;
            final isServerControlled =
                !config.usePreviewSimulation && serverEpochs != null;
            final effectiveEpochs =
                isServerControlled ? serverEpochs : config.localEpochs;
            final hpParts = <String>[
              'Dikelola Server: $effectiveEpochs epoch',
              if (flProvider.modelInfo.serverLearningRate != null)
                'LR ${flProvider.modelInfo.serverLearningRate!.toStringAsFixed(4)}',
              if (flProvider.modelInfo.serverBatchSize != null)
                'Batch ${flProvider.modelInfo.serverBatchSize}',
              if (flProvider.modelInfo.serverFedProxMu != null)
                'μ ${flProvider.modelInfo.serverFedProxMu}',
            ];

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Jumlah Epoch Lokal',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: _textPrimary,
                            ),
                          ),
                          Text(
                            isServerControlled
                                ? 'Dikendalikan kebijakan server (nilai lokal dipakai hanya sebagai fallback/preview)'
                                : 'Iterasi SGD lokal per ronde FedAvg',
                            style: const TextStyle(
                              fontSize: 11,
                              color: _textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Wrap(
                      spacing: 6,
                      children: [1, 3, 5].map((e) {
                        final selected = effectiveEpochs == e;
                        return ChoiceChip(
                          label: Text('$e'),
                          selected: selected,
                          selectedColor: _softMintBg,
                          labelStyle: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: selected ? _brandTealDark : _textSecondary,
                          ),
                          side: BorderSide(
                            color: selected ? _brandTealDark : _cardBorder,
                          ),
                          onSelected: (flProvider.isBusy || isServerControlled)
                              ? null
                              : (_) => flProvider.setLocalEpochs(e),
                        );
                      }).toList(),
                    ),
                  ],
                ),
                if (isServerControlled) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF0FDFA),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFF99F6E4)),
                    ),
                    child: Text(
                      hpParts.join(' • '),
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: _brandTealDark,
                      ),
                    ),
                  ),
                ],
              ],
            );
          },
        ),
        const SizedBox(height: 14),

        // Min Verified Samples Selector
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Minimum Kasus Terverifikasi',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: _textPrimary,
                    ),
                  ),
                  Text(
                    'Ambang minimal sampel sebelum ikut ronde',
                    style: TextStyle(fontSize: 11, color: _textSecondary),
                  ),
                ],
              ),
            ),
            Wrap(
              spacing: 6,
              children: [1, 3, 5].map((n) {
                final selected = config.minVerifiedSamples == n;
                return ChoiceChip(
                  label: Text('$n'),
                  selected: selected,
                  selectedColor: _softMintBg,
                  labelStyle: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: selected ? _brandTealDark : _textSecondary,
                  ),
                  side: BorderSide(
                    color: selected ? _brandTealDark : _cardBorder,
                  ),
                  onSelected: flProvider.isBusy
                      ? null
                      : (_) => flProvider.setMinVerifiedSamples(n),
                );
              }).toList(),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildRoundHistoryCard(FederatedLearningProvider flProvider) {
    final rounds = flProvider.roundHistory;

    if (rounds.isEmpty) {
      return _buildCard(
        children: [
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: const BoxDecoration(
                      color: _softMintBg,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.timeline_rounded,
                      color: _brandTealDark,
                      size: 26,
                    ),
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Belum Ada Riwayat Ronde FL',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: _textPrimary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Jalankan pelatihan lokal atau simulasi dry-run untuk melihat tren konvergensi MAE dan riwayat sinkronisasi bobot.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: _textSecondary,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    final chronological = rounds.reversed.toList();
    final spots = <FlSpot>[
      FlSpot(0, chronological.first.maeBefore),
      for (int i = 0; i < chronological.length; i++)
        FlSpot((i + 1).toDouble(), chronological[i].maeAfter),
    ];

    final allY = spots.map((s) => s.y).toList();
    final minY = (allY.reduce((a, b) => a < b ? a : b) - 0.3)
        .clamp(0.0, 24.0);
    final maxY = (allY.reduce((a, b) => a > b ? a : b) + 0.3)
        .clamp(minY + 0.5, 24.0);

    return _buildCard(
      children: [
        const Text(
          'Kurva Konvergensi MAE Lokal (PHQ-8)',
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
            color: _textPrimary,
          ),
        ),
        const SizedBox(height: 4),
        const Text(
          'Penurunan error prediksi lokal setelah setiap ronde pembaruan bobot.',
          style: TextStyle(fontSize: 11, color: _textSecondary),
        ),
        const SizedBox(height: 14),
        SizedBox(
          height: 155,
          child: LineChart(
            LineChartData(
              minY: minY,
              maxY: maxY,
              gridData: FlGridData(
                show: true,
                drawVerticalLine: false,
                horizontalInterval: ((maxY - minY) / 3).clamp(0.2, 5.0),
                getDrawingHorizontalLine: (_) => const FlLine(
                  color: Color(0xFFF1F5F9),
                  strokeWidth: 1,
                ),
              ),
              borderData: FlBorderData(show: false),
              titlesData: FlTitlesData(
                topTitles: const AxisTitles(
                  sideTitles: SideTitles(showTitles: false),
                ),
                rightTitles: const AxisTitles(
                  sideTitles: SideTitles(showTitles: false),
                ),
                leftTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    reservedSize: 34,
                    getTitlesWidget: (val, _) => Text(
                      val.toStringAsFixed(1),
                      style: const TextStyle(
                        fontSize: 10,
                        color: _textMuted,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                bottomTitles: AxisTitles(
                  sideTitles: SideTitles(
                    showTitles: true,
                    interval: 1,
                    getTitlesWidget: (val, _) {
                      final idx = val.toInt();
                      if (idx == 0) {
                        return const Text(
                          'Base',
                          style: TextStyle(fontSize: 10, color: _textMuted),
                        );
                      }
                      if (idx > 0 && idx <= chronological.length) {
                        return Text(
                          'R${chronological[idx - 1].roundNumber}',
                          style: const TextStyle(
                            fontSize: 10,
                            color: _textMuted,
                            fontWeight: FontWeight.w600,
                          ),
                        );
                      }
                      return const SizedBox.shrink();
                    },
                  ),
                ),
              ),
              lineBarsData: [
                LineChartBarData(
                  spots: spots,
                  isCurved: true,
                  color: _brandTealDark,
                  barWidth: 2.8,
                  dotData: const FlDotData(show: true),
                  belowBarData: BarAreaData(
                    show: true,
                    color: _brandTeal.withValues(alpha: 0.14),
                  ),
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 24, color: Color(0xFFF1F5F9)),
        ...rounds.map(_buildRoundTile),
      ],
    );
  }

  Widget _buildRoundTile(FlRoundHistoryItem item) {
    final improvement = item.maeImprovement;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _cardBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: _softMintBg,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  'Ronde #${item.roundNumber}',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: _brandTealDark,
                  ),
                ),
              ),
              if (item.isSimulated)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFE0F2FE),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    'Preview',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF0369A1),
                    ),
                  ),
                ),
              if (item.dpApplied)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFECFDF5),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    'DP-SGD',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF059669),
                    ),
                  ),
                ),
              Text(
                _formatDateTime(item.completedAt),
                style: const TextStyle(fontSize: 10.5, color: _textMuted),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  '${item.samplesUsed} kasus • ${item.localEpochs} epoch • ΔW ${item.deltaPayloadKb.toStringAsFixed(0)} KB',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: _textSecondary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                'MAE ${item.maeBefore.toStringAsFixed(2)} → ${item.maeAfter.toStringAsFixed(2)}',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color: improvement >= 0
                      ? const Color(0xFF059669)
                      : const Color(0xFFD97706),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSwitchRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    return Row(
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
                style: const TextStyle(
                  fontSize: 11,
                  color: _textSecondary,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
        Switch(
          value: value,
          activeThumbColor: _brandTealDark,
          onChanged: onChanged,
        ),
      ],
    );
  }

  Widget _buildMiniStat({
    required String label,
    required String value,
    required Color color,
  }) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
        decoration: BoxDecoration(
          color: const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: _cardBorder),
        ),
        child: Column(
          children: [
            Text(
              value,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w800,
                color: color,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 10.5,
                color: _textSecondary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInfoRow({required String label, required String value}) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Flexible(
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 11.5,
              color: _textSecondary,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: const TextStyle(
              fontSize: 11.5,
              color: _textPrimary,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _handleSeed30DemoCases(
    FederatedLearningProvider flProvider,
  ) async {
    if (_isSeedingDemo || flProvider.isBusy) return;
    ScreeningProvider? screeningProvider;
    try {
      screeningProvider = context.read<ScreeningProvider>();
    } on ProviderNotFoundException {
      screeningProvider = null;
    }
    final flStore = screeningProvider?.flDatasetStore;
    if (screeningProvider == null || flStore == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Penyimpanan FL lokal belum tersedia pada konteks ini.'),
          backgroundColor: Color(0xFFDC2626),
        ),
      );
      return;
    }

    setState(() {
      _isSeedingDemo = true;
      _seedCompleted = 0;
      _seedTotal = 30;
    });

    try {
      final count = await FlDemoDatasetSeeder.seedVerifiedCohort(
        repository: screeningProvider.repository,
        flDatasetStore: flStore,
        count: 30,
        onProgress: (done, total) {
          if (!mounted) return;
          setState(() {
            _seedCompleted = done;
            _seedTotal = total;
          });
        },
      );
      await screeningProvider.fetchHistory(limit: 100);
      flProvider.syncDatasetFromHistory(screeningProvider.historyItems);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '$count kasus kohort FL terverifikasi (PHQ-8 1–23) berhasil dibuat & siap dilatih!',
          ),
          backgroundColor: _brandTealDark,
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Gagal membuat data uji FL: $e'),
          backgroundColor: const Color(0xFFDC2626),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _isSeedingDemo = false);
      }
    }
  }

  Future<void> _handleClearDemoCases(
    FederatedLearningProvider flProvider,
  ) async {
    if (_isSeedingDemo || flProvider.isBusy) return;
    ScreeningProvider? screeningProvider;
    try {
      screeningProvider = context.read<ScreeningProvider>();
    } on ProviderNotFoundException {
      screeningProvider = null;
    }
    final flStore = screeningProvider?.flDatasetStore;
    if (screeningProvider == null || flStore == null) return;

    setState(() => _isSeedingDemo = true);
    try {
      final removed = await FlDemoDatasetSeeder.clearSeededCases(
        repository: screeningProvider.repository,
        flDatasetStore: flStore,
      );
      await screeningProvider.fetchHistory(limit: 100);
      flProvider.syncDatasetFromHistory(screeningProvider.historyItems);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('$removed kasus uji FL (SCR-FL-DEMO-*) telah dihapus.'),
          backgroundColor: _brandTealDark,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _isSeedingDemo = false);
      }
    }
  }

  Widget _buildDebugSeederCard(FederatedLearningProvider flProvider) {
    return _buildCard(
      children: [
        const Text(
          'Hasilkan 30 kasus uji kohort terverifikasi (spektrum PHQ-8 1–23) melalui inferensi ONNX nyata dari sampel referensi E-DAIC untuk menguji pelatihan lokal & unggah bobot FedAvg.',
          style: TextStyle(
            fontSize: 12,
            color: _textSecondary,
            height: 1.45,
          ),
        ),
        if (_isSeedingDemo) ...[
          const SizedBox(height: 12),
          LinearProgressIndicator(
            value: _seedTotal > 0 ? _seedCompleted / _seedTotal : null,
            color: _brandTeal,
            backgroundColor: const Color(0xFFE2E8F0),
            minHeight: 7,
            borderRadius: BorderRadius.circular(8),
          ),
          const SizedBox(height: 6),
          Text(
            'Menjalankan inferensi ONNX & menyimpan laten 384D ($_seedCompleted/$_seedTotal)...',
            style: const TextStyle(
              fontSize: 11.5,
              color: _brandTealDark,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: ElevatedButton.icon(
                onPressed: (_isSeedingDemo || flProvider.isBusy)
                    ? null
                    : () => _handleSeed30DemoCases(flProvider),
                style: ElevatedButton.styleFrom(
                  backgroundColor: _brandTealDark,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: const Icon(Icons.dataset_rounded, size: 18),
                label: const Text(
                  'Seed 30 Kasus Uji FL',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                ),
              ),
            ),
            const SizedBox(width: 10),
            OutlinedButton.icon(
              onPressed: (_isSeedingDemo || flProvider.isBusy)
                  ? null
                  : () => _handleClearDemoCases(flProvider),
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFFDC2626),
                side: const BorderSide(color: Color(0xFFFCA5A5)),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
              label: const Text(
                'Hapus',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ],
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
}
