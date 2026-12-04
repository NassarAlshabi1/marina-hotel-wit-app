// lib/services/sync_constants.dart
// Constants for sync operations.

/// Constants for sync configuration and limits.
abstract class SyncConstants {
  /// Debounce window for outbox processing.
  static const Duration outboxDebounceWindow = Duration(milliseconds: 500);

  /// Default auto-sync interval.
  static const Duration defaultAutoSyncInterval = Duration(minutes: 15);

  /// Whether app settings sync is enabled.
  static const bool appSettingsSyncEnabled = true;

  /// Maximum error message length for logging.
  static const int maxErrorMessageLength = 1000;

  /// Maximum metrics payload length.
  static const int maxMetricsPayloadLength = 8192;

  /// Chunk size for booking nights apply operation.
  static const int bookingNightsApplyChunkSize = 50;

  /// Default batch size for push operations.
  static const int defaultPushBatchSize = 20;

  /// Maximum batch size for push operations.
  static const int maxPushBatchSize = 100;

  /// Minimum batch size for push operations.
  static const int minPushBatchSize = 5;

  /// Default pull page size.
  static const int defaultPullPageSize = 100;

  /// Maximum pull page size.
  static const int maxPullPageSize = 500;

  /// Timeout for sync operations.
  static const Duration syncTimeout = Duration(minutes: 5);

  /// Retry delay for failed operations.
  static const Duration retryDelay = Duration(seconds: 30);

  /// Maximum retry attempts.
  static const int maxRetryAttempts = 3;
}
