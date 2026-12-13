import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/clinical_security_service.dart';

/// Gerbang penguncian konsol klinisi (PIN 4–8 digit & kredensial/biometrik perangkat).
///
/// Ketika PIN belum diaktifkan, [child] dirender langsung tanpa hambatan.
/// Ketika PIN aktif, layar terkunci saat startup dan setelah berada di latar
/// melebihi [backgroundLockGrace].
class AppLockGate extends StatefulWidget {
  final ClinicalSecurityService securityService;
  final Widget child;
  final Duration backgroundLockGrace;

  const AppLockGate({
    super.key,
    required this.securityService,
    required this.child,
    this.backgroundLockGrace = const Duration(seconds: 15),
  });

  static AppLockGateState? maybeOf(BuildContext context) {
    return context.findAncestorStateOfType<AppLockGateState>();
  }

  @override
  State<AppLockGate> createState() => AppLockGateState();
}

class AppLockGateState extends State<AppLockGate> with WidgetsBindingObserver {
  static const Color _brandTeal = Color(0xFF18B2AC);
  static const Color _brandTealDark = Color(0xFF0D9488);
  static const Color _deepSlate = Color(0xFF0F172A);

  final TextEditingController _pinController = TextEditingController();
  bool _hasPin = false;
  bool _isLocked = false;
  bool _deviceSecure = false;
  bool _isVerifying = false;
  String? _errorText;
  DateTime? _pausedAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadSecurityState(lockIfPinConfigured: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pinController.dispose();
    super.dispose();
  }

  Future<void> _loadSecurityState({required bool lockIfPinConfigured}) async {
    bool hasPin = false;
    bool deviceSecure = false;
    try {
      hasPin = await widget.securityService.hasAppPin();
      deviceSecure = await widget.securityService.isDeviceSecure();
    } catch (_) {
      hasPin = false;
      deviceSecure = false;
    }
    if (!mounted) return;
    setState(() {
      _hasPin = hasPin;
      _deviceSecure = deviceSecure;
      if (hasPin && lockIfPinConfigured) {
        _isLocked = true;
      } else if (!hasPin) {
        _isLocked = false;
      }
    });
  }

  Future<void> refreshPinStatus() => _loadSecurityState(lockIfPinConfigured: false);

  void lockNow() {
    if (!_hasPin) return;
    _pinController.clear();
    setState(() {
      _isLocked = true;
      _errorText = null;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_hasPin) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _pausedAt ??= DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      final pausedAt = _pausedAt;
      _pausedAt = null;
      if (pausedAt != null &&
          DateTime.now().difference(pausedAt) >= widget.backgroundLockGrace) {
        lockNow();
      }
    }
  }

  Future<void> _submitPin() async {
    if (_isVerifying) return;
    final pin = _pinController.text.trim();
    if (pin.length < 4) {
      setState(() => _errorText = 'Masukkan PIN klinisi (4–8 digit).');
      return;
    }

    setState(() {
      _isVerifying = true;
      _errorText = null;
    });

    try {
      final result = await widget.securityService.verifyAppPin(pin);
      if (!mounted) return;
      if (result.ok) {
        _pinController.clear();
        setState(() {
          _isLocked = false;
          _isVerifying = false;
          _errorText = null;
        });
      } else {
        setState(() {
          _isVerifying = false;
          _errorText = result.lockedSeconds > 0
              ? 'Terlalu banyak percobaan salah. Coba lagi dalam ${result.lockedSeconds} detik.'
              : 'PIN salah. Sisa percobaan: ${result.remainingAttempts}.';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isVerifying = false;
        _errorText = 'Gagal memverifikasi PIN: $e';
      });
    }
  }

  Future<void> _unlockWithDeviceCredential() async {
    if (_isVerifying) return;
    setState(() {
      _isVerifying = true;
      _errorText = null;
    });
    try {
      final ok = await widget.securityService.authenticateDeviceCredential();
      if (!mounted) return;
      if (ok) {
        _pinController.clear();
        setState(() {
          _isLocked = false;
          _isVerifying = false;
          _errorText = null;
        });
      } else {
        setState(() {
          _isVerifying = false;
          _errorText = 'Verifikasi perangkat dibatalkan atau gagal.';
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isVerifying = false;
        _errorText = 'Autentikasi perangkat tidak tersedia.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_hasPin || !_isLocked) {
      return widget.child;
    }

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: _deepSlate,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 380),
                child: Container(
                  padding: const EdgeInsets.all(24),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(24),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x33000000),
                        blurRadius: 24,
                        offset: Offset(0, 12),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 56,
                          height: 56,
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(
                              colors: [_brandTeal, _brandTealDark],
                            ),
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: const Icon(
                            Icons.lock_outline_rounded,
                            color: Colors.white,
                            size: 28,
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      const Text(
                        'Konsol Klinisi Terkunci',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w800,
                          color: _deepSlate,
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        'Masukkan PIN Klinisi untuk membuka rekam skrining dan data pasien terenkripsi.',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Color(0xFF64748B),
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 20),
                      TextField(
                        key: const Key('appLockPinField'),
                        controller: _pinController,
                        obscureText: true,
                        keyboardType: TextInputType.number,
                        maxLength: 8,
                        inputFormatters: [
                          FilteringTextInputFormatter.digitsOnly,
                        ],
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 6,
                        ),
                        onSubmitted: (_) => _submitPin(),
                        decoration: InputDecoration(
                          counterText: '',
                          hintText: '••••••',
                          filled: true,
                          fillColor: const Color(0xFFF8FAFC),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(14),
                            borderSide: const BorderSide(
                              color: Color(0xFFE2E8F0),
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(14),
                            borderSide: const BorderSide(
                              color: _brandTealDark,
                              width: 1.5,
                            ),
                          ),
                        ),
                      ),
                      if (_errorText != null) ...[
                        const SizedBox(height: 10),
                        Text(
                          _errorText!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFFDC2626),
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                      const SizedBox(height: 16),
                      ElevatedButton.icon(
                        key: const Key('appLockSubmitBtn'),
                        onPressed: _isVerifying ? null : _submitPin,
                        icon: _isVerifying
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.lock_open_rounded, size: 18),
                        label: const Text('Buka Konsol'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: _brandTealDark,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                      ),
                      if (_deviceSecure) ...[
                        const SizedBox(height: 10),
                        OutlinedButton.icon(
                          onPressed:
                              _isVerifying ? null : _unlockWithDeviceCredential,
                          icon: const Icon(Icons.fingerprint_rounded, size: 19),
                          label: const Text('Buka dengan Biometrik / Kunci HP'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: _brandTealDark,
                            side: const BorderSide(color: Color(0xFF99F6E4)),
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
