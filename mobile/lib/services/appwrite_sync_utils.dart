// lib/services/appwrite_sync_utils.dart
// Utility functions for Appwrite sync operations.

/// Utility class for Appwrite sync operations.
abstract class AppwriteSyncUtils {
  /// Normalizes device ID in payload.
  static Map<String, dynamic> normalizeDeviceIdInPayload(
    Map<String, dynamic> payload,
  ) {
    // In the original implementation, this would normalize device IDs
    // For now, return payload as-is
    return payload;
  }

  /// Filters payload for a specific collection.
  static Map<String, dynamic> filterPayloadForCollection(
    String collection,
    Map<String, dynamic> payload,
  ) {
    // In the original implementation, this would filter fields based on collection schema
    // For now, return payload as-is
    return payload;
  }

  /// Configuration keys for app settings.
  static const List<String> appSettingsConfigKeys = [
    'sync_enabled',
    'pull_interval_hours',
    'batch_size',
    'max_retries',
    'conflict_resolution_strategy',
  ];
}
