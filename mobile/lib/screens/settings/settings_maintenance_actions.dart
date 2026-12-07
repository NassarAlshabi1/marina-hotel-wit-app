part of 'settings_maintenance.dart';

import 'package:flutter/material.dart';

/// Responsibility extracted from _SettingsMaintenanceScreenState (class-metrics).
/// No `on` constraint because `mixin M on C` with `class C with M` is invalid in Dart;
/// required members are declared abstract here and provided by the class.
mixin SettingsMaintenanceScreenActions {
  // ── State (abstract, provided by _SettingsMaintenanceScreenState) ───────
  bool get _isLoadingInfo;
  set _isLoadingInfo(bool v);

  bool get _isWorking;
  set _isWorking(bool v);

  // ── Helpers ──────────────────────────────────────────────────────────────
  bool _canManage();

  bool _isAdmin();

  bool _requireManage();

  bool _requireAdmin();

  String _formatNumber(int n);

  void _showLoading(String message);

  void _hideLoading();

  void _showSnack(String message, {Color? color});

  void _showCleanupDialog(BuildContext context, WidgetRef ref);

  void _showDatabaseCheckDialog(BuildContext context, WidgetRef ref);

  void _showIntegrityResults(List<dynamic> checks);

  void _showVacuumDialog(BuildContext context, WidgetRef ref);

  void _showResetSyncDialog(BuildContext context, WidgetRef ref);

  void _showProcessPendingBalanceDialog(BuildContext context, WidgetRef ref);

  Future<List<Map<String, dynamic>>> _processPendingBalances();

  void _showProcessingResultDialog(
    List<Map<String, dynamic>> results,
  );

  void _showOutboxUploadDialog(BuildContext context);

  void _showRestartDialog(BuildContext context);

  void _showResetAppDialog(BuildContext context);

  void _showConfirmResetDialog(BuildContext context);

  // ── Builders ─────────────────────────────────────────────────────────────
  Widget _buildSystemInfoCard();

  Widget _buildRealSystemInfo(_SystemInfo info);

  Widget _infoRow(String label, String value, {String? unit});

  Widget _buildSectionTitle(String title, Color color);

  Widget _buildMaintenanceCard({
    required String title,
    required Color color,
    required List<Widget> actions,
    required Widget content,
  });

  Widget _buildWarningBanner();

  // ── Public operations ────────────────────────────────────────────────────
  Future<void> _loadSystemInfo();

  Future<_SystemInfo> _collectSystemInfo();

  Future<int> _getTotalDbSizeBytes();
}
