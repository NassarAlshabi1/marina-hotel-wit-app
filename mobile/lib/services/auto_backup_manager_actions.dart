part of 'auto_backup_manager.dart';

/// Responsibility extracted from AutoBackupManager (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin AutoBackupManagerBackupActions {
  // ── Dependencies (abstract, provided by AutoBackupManager) ──────────────
  GoogleDriveBackupService? get _backupService;
  AppwriteService? get _appwriteService;
  AppDatabase? get _database;
  BackupMode get _currentMode;
  String? get _deviceId;
  String? get _lastRenewedHotelDay;
  set _lastRenewedHotelDay(String? v);

  // ── Helpers ──────────────────────────────────────────────────────────────
  void _applyLowMemoryPolicy();

  Future<void> _loadBackupMode();

  Future<void> _initializeDeviceId();

  Future<void> _notifySmartSync();

  Future<int> _getMaxBackupCount();

  Future<void> _setLastAutoBackupTime(DateTime time);

  Future<DateTime?> _getLastAutoBackupTime();

  Future<int> _getRetentionDays();

  String _formatDateTime(DateTime dateTime);

  // ── Backup operations ────────────────────────────────────────────────────
  Future<void> _performAutoBackup({
    required String reason,
    int changesCount = 1,
  });

  Future<void> _cleanupOldBackups();

  Future<void> _schedulePeriodicCleanup();

  Future<Map<String, dynamic>> getDeltaSyncStatus();

  // ── Delta sync / booking renewal ────────────────────────────────────────
  Future<void> _startDeltaSyncTimer();

  Future<Map<String, dynamic>> performDeltaSync();

  Future<void> _autoRenewActiveBookings();

  // ── Batch operations ────────────────────────────────────────────────────
  void batchStart();

  Future<void> batchEnd();

  Future<R> runInBatch<R>(Future<R> Function() action);

  Future<void> onDataChange(
    String tableName,
    String operation, {
    Map<String, dynamic>? recordData,
    int batchCount = 1,
  });
}
