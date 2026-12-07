part of 'smart_sync_manager.dart';

/// Responsibility extracted from SmartSyncManager (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin SmartSyncManagerCoreActions {
  // ── Dependencies (abstract, provided by SmartSyncManager) ───────────────
  GoogleDriveBackupService? get _backupService;
  Timer? get _syncCheckTimer;
  Timer? get _periodicSyncTimer;
  set _periodicSyncTimer(Timer? v);
  bool get _isSyncing;
  set _isSyncing(bool v);
  bool get _isEnabled;
  set _isEnabled(bool v);
  bool get _isLoggedIn;
  set _isLoggedIn(bool v);
  String? get _deviceId;
  set _deviceId(String? v);

  // ── Helpers ──────────────────────────────────────────────────────────────
  void _log(String message);

  Future<void> _initializeDeviceId();

  Future<void> _loadSettings();

  Future<void> _startSyncMonitoring();

  Future<void> _performOptimizedSyncCheck();

  void _stopSyncMonitoring();

  Future<void> _performSyncCheck();

  Future<void> _performSyncCheckLegacy();

  Future<void> _handleNewBackupFound(DriveBackupFile newBackup);

  Future<void> _performDataSync(
    Map<String, dynamic> backupData,
    DriveBackupFile sourceBackup,
    ConflictResolution conflictResolution,
  );

  Future<List<DataConflict>> _detectDataConflicts(
    Map<String, dynamic> localData,
    Map<String, dynamic> remoteData,
  );

  Future<void> _resolveConflictsNewerWins(
    List<DataConflict> conflicts,
    Map<String, dynamic> backupData,
  );

  Future<void> _checkForNewNotesAndNotify(Map<String, dynamic> backupData);

  Future<void> _mergeBackupData(Map<String, dynamic> backupData);

  Future<void> _removeRecordFromBackupData(
    Map<String, dynamic> backupData,
    String tableName,
    String recordId,
  );

  Future<void> _performFullSync();

  Future<void> _notifySuccessfulSync(DriveBackupFile backup);

  Future<void> _notifySyncError();

  Future<void> _updateLastSyncTime();

  Future<DateTime?> _getLastRemoteTimestamp();

  Future<void> _setLastRemoteTimestamp(DateTime timestamp);

  Future<bool> hasLocalChanges();

  Future<bool> pushLocalChanges();

  Future<bool> pullRemoteChanges();

  Future<bool> pushLocalChangesLegacy();

  Future<bool> pullRemoteChangesLegacy();
}
