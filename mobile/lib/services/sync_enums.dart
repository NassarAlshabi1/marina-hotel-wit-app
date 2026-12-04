// lib/services/sync_enums.dart
// Enums for sync operations.

/// Status of a sync operation.
enum SyncStatus {
  idle,
  syncing,
  success,
  failed,
  partial,
}

/// Result of a conflict resolution.
enum ConflictResolution {
  localWins,
  remoteWins,
  merged,
  manual,
}

/// Priority of a sync operation.
enum SyncPriority {
  low,
  normal,
  high,
  critical,
}

/// Scope of a pull operation.
enum SyncPullScope {
  full,
  delta,
  entity,
  checkpoint,
}

/// Utility class for SyncPullScope operations.
class SyncPullScopeUtils {
  /// Check if a pull scope is disabled by name.
  static bool isDisabled(String name) {
    // In the original implementation, this would check a disabled list
    // For now, return false (nothing disabled)
    return false;
  }
}
