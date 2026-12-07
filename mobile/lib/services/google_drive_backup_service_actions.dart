part of 'google_drive_backup_service.dart';

/// Responsibility extracted from GoogleDriveBackupService (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin GoogleDriveBackupServiceDatabaseActions {
  // ── Dependencies (abstract, provided by GoogleDriveBackupService) ────────
  AppDatabase get _database;

  // ── Helpers ──────────────────────────────────────────────────────────────
  void _log(String message);

  Future<T> _runWithAuth<T>(
    Future<T> Function() action, {
    int maxAttempts,
  });

  Future<http.Client> _ensureDriveClient();

  // ── Database export/import ───────────────────────────────────────────────
  Future<Map<String, dynamic>> exportDatabaseToJson();

  Future<List<T>> _loadTableBatched<T>(
    dynamic table, {
    int batchSize = 500,
  });

  Future<void> restoreFromBackup(
    Map<String, dynamic> backupData, {
    bool clearExisting,
  });
}
