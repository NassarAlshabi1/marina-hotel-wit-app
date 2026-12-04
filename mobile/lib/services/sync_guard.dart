// lib/services/sync_guard.dart
// Simple synchronization guard to prevent concurrent sync operations.

/// A simple guard to prevent concurrent sync operations.
class SyncGuard {
  static String? _activeLabel;
  static int _tokenCounter = 0;

  /// Try to acquire the sync guard.
  /// Returns a token if acquired, null if already held by another operation.
  static int? tryAcquire({required String label}) {
    if (_activeLabel != null) {
      return null;
    }
    _activeLabel = label;
    _tokenCounter++;
    return _tokenCounter;
  }

  /// Release the sync guard with the given token.
  static void release(int? token) {
    if (token != null && _tokenCounter == token) {
      _activeLabel = null;
    }
  }

  /// Currently active sync label, or null if no sync is active.
  static String? get activeLabel => _activeLabel;

  /// Whether a sync operation is currently active.
  static bool get isActive => _activeLabel != null;
}
