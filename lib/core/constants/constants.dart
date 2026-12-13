class ApiConstants {
  // Mode Standalone On-Device: Seluruh inferensi dan pemrosesan berjalan lokal di perangkat.
  // URL Aggregator Pusat hanya opsional untuk sinkronisasi agregasi bobot FL terfederasi (FedAvg).
  static const String baseUrl = String.fromEnvironment(
    'FEDMIND_FL_SERVER_URL',
    defaultValue: 'https://fl.fedmind.app',
  );

  static const Duration connectTimeout = Duration(seconds: 15);
  static const Duration receiveTimeout = Duration(seconds: 30);

  // Central Endpoints (Opsional Sinkronisasi FL)
  static const String health = '/health';
  static const String modelInfo = '/model/info';
  @Deprecated('Legacy remote screening API is disabled in standalone on-device mode.')
  static const String screenings = '/screenings';
  @Deprecated('Legacy remote screening API is disabled in standalone on-device mode.')
  static String screeningPredict(String id) => '/screenings/$id/predict';
  @Deprecated('Legacy remote screening API is disabled in standalone on-device mode.')
  static String screeningDetail(String id) => '/screenings/$id';
}

