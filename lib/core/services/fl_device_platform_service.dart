import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Status jaringan, pengisian daya, dan identitas perangkat untuk guardrail FL.
@immutable
class FlDeviceConstraints {
  final bool isWifi;
  final bool isCharging;
  final int batteryLevelPct;
  final String? deviceName;
  final bool platformSupported;

  const FlDeviceConstraints({
    this.isWifi = true,
    this.isCharging = false,
    this.batteryLevelPct = -1,
    this.deviceName,
    this.platformSupported = false,
  });

  factory FlDeviceConstraints.fromMap(Map<dynamic, dynamic> map) {
    return FlDeviceConstraints(
      isWifi: map['isWifi'] == true,
      isCharging: map['isCharging'] == true,
      batteryLevelPct: (map['batteryLevelPct'] as num?)?.toInt() ?? -1,
      deviceName: map['deviceName']?.toString(),
      platformSupported: map['platformSupported'] == true,
    );
  }
}

/// Jembatan platform (`com.fedmind.edge/fl_device_guard`) untuk penyimpanan token
/// per-klinik di Android Keystore (AES-256-GCM) dan pembacaan guardrail perangkat.
class FlDevicePlatformService {
  static const MethodChannel _channel =
      MethodChannel('com.fedmind.edge/fl_device_guard');

  final Future<void> Function(String token)? _saveTokenDelegate;
  final Future<String?> Function()? _readTokenDelegate;
  final Future<void> Function()? _deleteTokenDelegate;
  final Future<FlDeviceConstraints> Function()? _constraintsDelegate;

  const FlDevicePlatformService()
      : _saveTokenDelegate = null,
        _readTokenDelegate = null,
        _deleteTokenDelegate = null,
        _constraintsDelegate = null;

  /// Konstruktor in-memory untuk pengujian unit/widget tanpa platform channel.
  const FlDevicePlatformService.inMemory({
    Future<void> Function(String token)? onSaveToken,
    Future<String?> Function()? onReadToken,
    Future<void> Function()? onDeleteToken,
    Future<FlDeviceConstraints> Function()? onGetConstraints,
  })  : _saveTokenDelegate = onSaveToken,
        _readTokenDelegate = onReadToken,
        _deleteTokenDelegate = onDeleteToken,
        _constraintsDelegate = onGetConstraints;

  Future<void> saveClientToken(String token) async {
    final clean = token.trim();
    if (clean.isEmpty) {
      await deleteClientToken();
      return;
    }
    if (_saveTokenDelegate != null) {
      await _saveTokenDelegate(clean);
      return;
    }
    if (kIsWeb) return;
    try {
      await _channel.invokeMethod<bool>('saveClientToken', {'token': clean});
    } on MissingPluginException {
      // Aman di lingkungan `flutter test` atau platform desktop tanpa plugin.
    } on PlatformException catch (e) {
      if (kDebugMode) {
        debugPrint(
          '[FL-PLATFORM] Gagal menyimpan token ke Keystore: ${e.message}',
        );
      }
    }
  }

  Future<String?> readClientToken() async {
    if (_readTokenDelegate != null) {
      return _readTokenDelegate();
    }
    if (kIsWeb) return null;
    try {
      final token = await _channel.invokeMethod<String>('readClientToken');
      final clean = token?.trim();
      return (clean == null || clean.isEmpty) ? null : clean;
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      if (kDebugMode) {
        debugPrint(
          '[FL-PLATFORM] Gagal membaca token dari Keystore: ${e.message}',
        );
      }
      return null;
    }
  }

  Future<void> deleteClientToken() async {
    if (_deleteTokenDelegate != null) {
      await _deleteTokenDelegate();
      return;
    }
    if (kIsWeb) return;
    try {
      await _channel.invokeMethod<bool>('deleteClientToken');
    } on MissingPluginException {
      // Abaikan pada platform tanpa plugin.
    } on PlatformException catch (e) {
      if (kDebugMode) {
        debugPrint(
          '[FL-PLATFORM] Gagal menghapus token dari Keystore: ${e.message}',
        );
      }
    }
  }

  Future<FlDeviceConstraints> getDeviceConstraints() async {
    if (_constraintsDelegate != null) {
      return _constraintsDelegate();
    }
    if (kIsWeb) {
      return const FlDeviceConstraints(platformSupported: false);
    }
    try {
      final raw = await _channel
          .invokeMapMethod<dynamic, dynamic>('getDeviceConstraints');
      if (raw == null) {
        return const FlDeviceConstraints(platformSupported: false);
      }
      return FlDeviceConstraints.fromMap(raw);
    } on MissingPluginException {
      return const FlDeviceConstraints(platformSupported: false);
    } on PlatformException catch (e) {
      if (kDebugMode) {
        debugPrint(
          '[FL-PLATFORM] Gagal membaca guardrail perangkat: ${e.message}',
        );
      }
      return const FlDeviceConstraints(platformSupported: false);
    }
  }
}
