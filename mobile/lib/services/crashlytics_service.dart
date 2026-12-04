// lib/services/crashlytics_service.dart
// Minimal implementation for Crashlytics service.
// In production, this would integrate with Firebase Crashlytics.

/// Severity levels for Crashlytics reporting.
enum CrashlyticsSeverity {
  warning,
  error,
  fatal,
}

/// Minimal Crashlytics service for error reporting.
class CrashlyticsService {
  CrashlyticsService._();
  static final CrashlyticsService instance = CrashlyticsService._();

  /// Records a fatal sync error.
  Future<void> recordFatalSyncError({
    required String message,
    String? tag,
    Object? error,
    StackTrace? stackTrace,
  }) async {
    // In production, send to Firebase Crashlytics
    // For now, just log to console
    print('[CRASHLYTICS-FATAL] $tag: $message');
    if (error != null) print('  Error: $error');
    if (stackTrace != null) print('  Stack: $stackTrace');
  }

  /// Records a sync error (non-fatal).
  Future<void> recordSyncError({
    required String message,
    String? tag,
    Object? error,
    StackTrace? stackTrace,
    CrashlyticsSeverity severity = CrashlyticsSeverity.error,
  }) async {
    // In production, send to Firebase Crashlytics
    print('[CRASHLYTICS-${severity.name.toUpperCase()}] $tag: $message');
    if (error != null) print('  Error: $error');
    if (stackTrace != null) print('  Stack: $stackTrace');
  }

  /// Records a generic error.
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    String? reason,
    bool fatal = false,
  }) async {
    if (fatal) {
      await recordFatalSyncError(
        message: error.toString(),
        error: error,
        stackTrace: stackTrace,
      );
    } else {
      await recordSyncError(
        message: error.toString(),
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Sets a custom key-value pair for context.
  Future<void> setCustomKey(String key, Object value) async {
    // In production, set in Crashlytics
  }

  /// Sets the user ID for context.
  Future<void> setUserIdentifier(String identifier) async {
    // In production, set in Crashlytics
  }
}
