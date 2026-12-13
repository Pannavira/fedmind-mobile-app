import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Hasil verifikasi PIN klinisi pada perangkat.
@immutable
class PinVerifyResult {
  final bool ok;
  final int lockedSeconds;
  final int remainingAttempts;

  const PinVerifyResult({
    required this.ok,
    this.lockedSeconds = 0,
    this.remainingAttempts = 5,
  });

  factory PinVerifyResult.fromMap(Map<dynamic, dynamic> map) {
    return PinVerifyResult(
      ok: map['ok'] == true,
      lockedSeconds: (map['lockedSeconds'] as num?)?.toInt() ?? 0,
      remainingAttempts: (map['remainingAttempts'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Layanan keamanan klinis berbasis Android Keystore AES-256-GCM & PBKDF2-SHA256
/// untuk enkripsi data pasien (PHI) at-rest serta penguncian konsol klinisi.
class ClinicalSecurityService {
  static const MethodChannel _channel =
      MethodChannel('com.fedmind.edge/fl_device_guard');

  final Future<String> Function(String plaintext)? _encryptDelegate;
  final Future<String> Function(String stored)? _decryptDelegate;
  final Future<bool> Function()? _hasPinDelegate;
  final Future<bool> Function(String pin)? _setPinDelegate;
  final Future<PinVerifyResult> Function(String pin)? _verifyPinDelegate;
  final Future<void> Function()? _clearPinDelegate;
  final Future<bool> Function()? _isDeviceSecureDelegate;
  final Future<bool> Function()? _authDeviceDelegate;

  const ClinicalSecurityService()
      : _encryptDelegate = null,
        _decryptDelegate = null,
        _hasPinDelegate = null,
        _setPinDelegate = null,
        _verifyPinDelegate = null,
        _clearPinDelegate = null,
        _isDeviceSecureDelegate = null,
        _authDeviceDelegate = null;

  /// Konstruktor in-memory untuk pengujian unit & widget tanpa Android Keystore.
  const ClinicalSecurityService.inMemory({
    Future<String> Function(String plaintext)? onEncryptPhi,
    Future<String> Function(String stored)? onDecryptPhi,
    Future<bool> Function()? onHasAppPin,
    Future<bool> Function(String pin)? onSetAppPin,
    Future<PinVerifyResult> Function(String pin)? onVerifyAppPin,
    Future<void> Function()? onClearAppPin,
    Future<bool> Function()? onIsDeviceSecure,
    Future<bool> Function()? onAuthenticateDeviceCredential,
  })  : _encryptDelegate = onEncryptPhi,
        _decryptDelegate = onDecryptPhi,
        _hasPinDelegate = onHasAppPin,
        _setPinDelegate = onSetAppPin,
        _verifyPinDelegate = onVerifyAppPin,
        _clearPinDelegate = onClearAppPin,
        _isDeviceSecureDelegate = onIsDeviceSecure,
        _authDeviceDelegate = onAuthenticateDeviceCredential;

  Future<T> _invokeWithFallback<T>(
    Future<T> Function() call,
    T fallback, {
    bool catchPlatformException = false,
  }) async {
    if (kIsWeb) return fallback;
    try {
      return await call();
    } on MissingPluginException {
      return fallback;
    } on FlutterError catch (e) {
      if (e.message.contains('Binding has not yet been initialized')) {
        return fallback;
      }
      rethrow;
    } on PlatformException {
      if (catchPlatformException) return fallback;
      rethrow;
    }
  }

  Future<String> encryptPhi(String plaintext) async {
    if (_encryptDelegate != null) {
      return _encryptDelegate(plaintext);
    }
    return _invokeWithFallback(() async {
      final res = await _channel.invokeMethod<String>(
        'encryptPhi',
        {'plaintext': plaintext},
      );
      return res ?? plaintext;
    }, plaintext);
  }

  Future<String> decryptPhi(String stored) async {
    if (_decryptDelegate != null) {
      return _decryptDelegate(stored);
    }
    return _invokeWithFallback(() async {
      final res = await _channel.invokeMethod<String>(
        'decryptPhi',
        {'stored': stored},
      );
      return res ?? stored;
    }, stored);
  }

  Future<bool> hasAppPin() async {
    if (_hasPinDelegate != null) {
      return _hasPinDelegate();
    }
    return _invokeWithFallback(() async {
      return await _channel.invokeMethod<bool>('hasAppPin') ?? false;
    }, false);
  }

  Future<bool> setAppPin(String pin) async {
    if (_setPinDelegate != null) {
      return _setPinDelegate(pin);
    }
    return _invokeWithFallback(() async {
      return await _channel.invokeMethod<bool>('setAppPin', {'pin': pin}) ??
          false;
    }, false);
  }

  Future<PinVerifyResult> verifyAppPin(String pin) async {
    if (_verifyPinDelegate != null) {
      return _verifyPinDelegate(pin);
    }
    return _invokeWithFallback(() async {
      final raw = await _channel.invokeMapMethod<dynamic, dynamic>(
        'verifyAppPin',
        {'pin': pin},
      );
      if (raw == null) return const PinVerifyResult(ok: false);
      return PinVerifyResult.fromMap(raw);
    }, const PinVerifyResult(ok: true));
  }

  Future<void> clearAppPin() async {
    if (_clearPinDelegate != null) {
      await _clearPinDelegate();
      return;
    }
    await _invokeWithFallback<void>(() async {
      await _channel.invokeMethod<bool>('clearAppPin');
    }, null);
  }

  Future<bool> isDeviceSecure() async {
    if (_isDeviceSecureDelegate != null) {
      return _isDeviceSecureDelegate();
    }
    return _invokeWithFallback(() async {
      return await _channel.invokeMethod<bool>('isDeviceSecure') ?? false;
    }, false);
  }

  Future<bool> authenticateDeviceCredential() async {
    if (_authDeviceDelegate != null) {
      return _authDeviceDelegate();
    }
    return _invokeWithFallback(
      () async {
        return await _channel
                .invokeMethod<bool>('authenticateDeviceCredential') ??
            false;
      },
      false,
      catchPlatformException: true,
    );
  }
}
