part of 'data_protection_screen.dart';

import 'package:flutter/material.dart';

/// Responsibility extracted from _DataProtectionScreenState (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin DataProtectionScreenActions {
  // ── State (abstract, provided by _DataProtectionScreenState) ─────────────
  late TextEditingController _maxBackupsController;
  late TextEditingController _retentionDaysController;

  bool get _backupBusy;
  set _backupBusy(bool v);

  bool get _syncBusy;
  set _syncBusy(bool v);

  bool get _appwriteBusy;
  set _appwriteBusy(bool v);

  bool get _scheduledEnabled;
  set _scheduledEnabled(bool v);

  bool get _googleDriveSyncEnabled;
  set _googleDriveSyncEnabled(bool v);

  bool get _googleDriveSyncDisableOnStart;
  set _googleDriveSyncDisableOnStart(bool v);

  bool get _googleDrivePushEnabled;
  set _googleDrivePushEnabled(bool v);

  TimeOfDay get _scheduledTime;
  set _scheduledTime(TimeOfDay v);

  List<int> get _intervalOptions;

  Map<ConflictResolution, String> get _conflictDescriptions;

  // ── Helpers ──────────────────────────────────────────────────────────────
  String? _formatOptionalDate(String? iso);

  String _formatDateTime(DateTime dt);

  String _intervalLabel(int minutes);

  Widget _buildCard(Widget child);

  Widget _buildStatusRow(String label, String value);

  Widget _buildErrorCard(String message);

  Widget _buildSummaryRow();

  Widget _buildAsyncSummaryTile({
    required String title,
    required AsyncValue<Map<String, dynamic>> statusAsync,
    String? primaryTimeKey,
    String? secondaryTimeKey,
    String? overrideSubtitle,
  });

  Widget _buildAppwriteSummaryTile();

  Widget _buildSummarySkeleton(String title);

  Widget _buildSectionTitle(String title, IconData icon);

  Widget _buildSyncSection(AsyncValue<Map<String, dynamic>> statusAsync);

  Widget _buildSyncContent(Map<String, dynamic> status);

  Widget _buildBackupSection();

  Widget _buildBackupContent(Map<String, dynamic> status);

  // ── Public operations ────────────────────────────────────────────────────
  Future<void> _loadBackupForm();

  Future<void> _saveBackupSettings();

  Future<void> _toggleAutoBackup(bool enabled);

  Future<void> _cleanupBackups();

  Future<void> _toggleScheduledBackup(bool enabled);

  Future<void> _selectTime();

  Future<void> _toggleGoogleDriveSyncEnabled(bool enabled);

  Future<void> _toggleGoogleDriveSyncDisableOnStart(bool enabled);

  Future<void> _toggleGoogleDrivePushEnabled(bool enabled);

  Future<void> _toggleSmartSync(bool enabled);

  Future<void> _changeSyncInterval(int minutes);

  Future<void> _changeConflictResolution(ConflictResolution strategy);

  Future<void> _manualSync();

  Future<void> _runComprehensiveBackup();

  Future<void> _runAppwriteSync({bool triggeredByBackup = false});

  Future<void> _checkAppwriteConnection();
}
