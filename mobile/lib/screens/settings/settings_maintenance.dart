// ignore_for_file: use_build_context_synchronously
import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' as sqflite;

import '../../components/app_scaffold.dart';
import '../../providers/auth_provider.dart';
import '../../providers/repository_providers.dart';
import '../../providers/service_providers.dart';
import '../../services/booking_derived_fields_service.dart';
import '../../services/cloudflare_sync_manager.dart';
import '../../services/database_health_checker.dart';
import '../../services/local_db.dart'
    show DatabaseManager, SyncAuditDao, SyncLogData;
import '../../services/sqlite_backup_restore.dart';
import '../../services/sync_integrity_checker.dart';
import '../../services/sync_orchestrator.dart' show DataIntegrityCheck;
import '../../utils/debug_log.dart';
import '../../utils/env.dart';
import '../../widgets/settings/settings_section_header.dart';
// ✅ (2026-09-10) إعادة تنظيم UI: شاشات تشخيصية كانت يتيمة (بلا مدخل
// تنقل) — استعادة الوصول إليها من قسم مطوي أدناه، بلا تغيير وظائف.
// ✅ (2026-09-17) أُزيلت شاشات Drive/Appwrite الميتة (مقارنة مخطط
// Appwrite/مراقبة محرك Drive/إعدادات المزامنة الذكية) — نظام Drive محذوف.
import 'data_protection_screen.dart';
import 'database_fixer_screen.dart';
import 'restore_fix_screen.dart';
import 'server_id_fixer_screen.dart';
import 'sync_conflicts_screen.dart';
import 'sync_debug_logs_screen.dart';
import 'sync_history_screen.dart';
import 'sync_performance_settings_screen.dart';

// ═══════════════════════════════════════════════════════════════
//  نموذج البيانات الحقيقية
// ═══════════════════════════════════════════════════════════════

class _SystemInfo {
  const _SystemInfo({
    required this.appVersion,
    required this.deviceModel,
    required this.osVersion,
    required this.dbConnected,
    required this.dbSchemaVersion,
    required this.dbSizeBytes,
    required this.totalRecords,
    required this.outboxCount,
    required this.logStats,
    required this.apiEndpoint,
    this.lastSyncTime,
  });
  final String appVersion;
  final String deviceModel;
  final String osVersion;
  final bool dbConnected;
  final int dbSchemaVersion;
  final int dbSizeBytes;
  final int totalRecords;
  final String? lastSyncTime;
  final int outboxCount;
  final Map<String, int> logStats;
  final String apiEndpoint;
}

class _DatabaseInspectionResult {
  const _DatabaseInspectionResult({
    required this.sqliteHealthy,
    required this.sqliteMessage,
    required this.foreignKeyViolations,
    required this.logicalReport,
    required this.tableChecks,
  });

  final bool sqliteHealthy;
  final String sqliteMessage;
  final int foreignKeyViolations;
  final IntegrityReport logicalReport;
  final List<DataIntegrityCheck> tableChecks;

  bool get isHealthy =>
      sqliteHealthy &&
      foreignKeyViolations == 0 &&
      !logicalReport.hasIssues &&
      tableChecks.length == 6;
}

// ═══════════════════════════════════════════════════════════════
//  الشاشة الرئيسية
// ═══════════════════════════════════════════════════════════════

class SettingsMaintenanceScreen extends ConsumerStatefulWidget {
  const SettingsMaintenanceScreen({super.key});

  @override
  ConsumerState<SettingsMaintenanceScreen> createState() =>
      _SettingsMaintenanceScreenState();
}

class _SettingsMaintenanceScreenState
    extends ConsumerState<SettingsMaintenanceScreen> {
  _SystemInfo? _info;
  bool _isLoadingInfo = true;
  bool _isWorking = false;

  /// ✅ (منزولة من فرع الأداء — نهج الدرجتين):
  /// أدوات الصيانة للأدوار الإدارية (admin/manager/supervisor)،
  /// وإعادة تعيين التطبيق للمدير وحده.
  bool _canManageMaintenance = false;
  bool _isAdminMaintenance = false;

  @override
  void initState() {
    super.initState();
    _canManageMaintenance =
        ref.read(authProvider).currentUser?.canManageRecords ?? false;
    _isAdminMaintenance = ref.read(authProvider).currentUser?.isAdmin ?? false;
    if (_canManageMaintenance) {
      unawaited(_loadSystemInfo());
    }
  }

  // ─── تحميل البيانات الحقيقية ───────────────────────────

  Future<void> _loadSystemInfo() async {
    setState(() => _isLoadingInfo = true);
    try {
      final info = await _collectSystemInfo();
      if (mounted) {
        setState(() => _info = info);
      }
    } catch (e) {
      dlog(() => '⚠️ Failed to load system info: $e');
    } finally {
      if (mounted) {
        setState(() => _isLoadingInfo = false);
      }
    }
  }

  Future<_SystemInfo> _collectSystemInfo() async {
    final db = ref.read(databaseProvider);

    // حجم ملف قاعدة البيانات
    final dbDir = await sqflite.getDatabasesPath();
    int dbSizeBytes = 0;
    for (final ext in ['', '-wal', '-shm']) {
      final file = File(p.join(dbDir, 'marina_hotel.db$ext'));
      if (file.existsSync()) {
        dbSizeBytes += await file.length();
      }
    }

    // إجمالي السجلات (الجداول الرئيسية فقط)
    int totalRecords = 0;
    const mainTables = [
      'rooms',
      'bookings',
      'booking_notes',
      'employees',
      'expenses',
      'cash_transactions',
      'payments',
      'debts',
      'booking_nights',
      'hotel_day_ledger',
      'shift_notes',
    ];
    for (final table in mainTables) {
      try {
        final result = await db
            .customSelect(
              'SELECT COUNT(*) AS c FROM $table WHERE deleted_at IS NULL',
            )
            .getSingle();
        final v = result.data['c'];
        totalRecords += (v is int)
            ? v
            : (v is num)
            ? v.toInt()
            : 0;
      } catch (_) {}
    }

    // آخر مزامنة ناجحة من سجل Cloudflare الفعلي.
    String? lastSyncTime;
    try {
      final logs = await SyncAuditDao(db).fetchRecentLogs(50);
      SyncLogData? lastSuccess;
      for (final log in logs) {
        if (log.status == 'success') {
          lastSuccess = log;
          break;
        }
      }
      if (lastSuccess != null) {
        final timestamp = _parseSyncTimestamp(
          lastSuccess.completedAt ?? lastSuccess.createdAt,
        );
        final diff = timestamp == null
            ? null
            : DateTime.now().difference(timestamp);
        if (diff != null) {
          if (diff.inMinutes < 1) {
            lastSyncTime = 'الآن';
          } else if (diff.inMinutes < 60) {
            lastSyncTime = 'منذ ${diff.inMinutes} دقيقة';
          } else if (diff.inHours < 24) {
            lastSyncTime = 'منذ ${diff.inHours} ساعة';
          } else {
            lastSyncTime = 'منذ ${diff.inDays} يوم';
          }
        }
      }
    } catch (_) {}

    // Outbox: نعرض فقط العمليات غير المسلّمة إلى Cloudflare، لا السجل
    // التاريخي للعمليات المكتملة حتى لا تبدو الشاشة وكأن لديها عمليات معلقة.
    int outboxCount = 0;
    try {
      outboxCount = await ref
          .read(outboxDaoProvider)
          .countUndeliveredToPrimary();
    } catch (_) {}

    // Logs
    final logStats = ref.read(diagnosticsLoggerProvider).getStats();

    // Device info + App version
    String deviceModel = 'غير معروف';
    String osVersion = '';
    String appVersion = '1.2.0+3';
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      appVersion = '${packageInfo.version}+${packageInfo.buildNumber}';
    } catch (_) {}
    try {
      final deviceInfo = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final android = await deviceInfo.androidInfo;
        deviceModel = android.model;
        osVersion = 'Android ${android.version.release}';
      } else if (Platform.isIOS) {
        final ios = await deviceInfo.iosInfo;
        deviceModel = ios.name;
        osVersion = 'iOS ${ios.systemVersion}';
      }
    } catch (_) {}

    return _SystemInfo(
      appVersion: appVersion,
      deviceModel: deviceModel,
      osVersion: osVersion,
      dbConnected: DatabaseManager.isInitialized,
      dbSchemaVersion: db.schemaVersion,
      dbSizeBytes: dbSizeBytes,
      totalRecords: totalRecords,
      lastSyncTime: lastSyncTime,
      outboxCount: outboxCount,
      logStats: logStats,
      apiEndpoint: Env.baseApiUrl,
    );
  }

  DateTime? _parseSyncTimestamp(String value) {
    final parsed = DateTime.tryParse(value);
    if (parsed != null) {
      return parsed;
    }
    final epoch = int.tryParse(value);
    if (epoch == null) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(
      epoch < 100000000000 ? epoch * 1000 : epoch,
    );
  }

  // ─── بناء الواجهة ─────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final user = ref.watch(authProvider).currentUser;
    _canManageMaintenance = user?.canManageRecords ?? false;
    _isAdminMaintenance = user?.isAdmin ?? false;
    if (!_canManageMaintenance) {
      return _buildPermissionDenied();
    }

    return AppScaffold(
      title: 'صيانة النظام',
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // ─── بطاقة معلومات النظام (بيانات حقيقية) ───
          _buildSystemInfoCard(),

          const SizedBox(height: 20),

          // ─── أدوات الصيانة ───
          _buildSectionTitle('أدوات الصيانة', Colors.blue),
          const SizedBox(height: 8),

          _buildMaintenanceCard(
            title: 'تنظيف البيانات المؤقتة',
            subtitle: 'حذف الملفات المؤقتة وتحسين الأداء',
            icon: Icons.cleaning_services,
            color: Colors.blue,
            onTap: () => _showCleanupDialog(context, ref),
          ),

          _buildMaintenanceCard(
            title: 'فحص قاعدة البيانات',
            subtitle: 'فحص SQLite والمراجع والجداول دون تعديل البيانات',
            icon: Icons.storage,
            color: Colors.green,
            onTap: () => _showDatabaseCheckDialog(context),
          ),

          _buildMaintenanceCard(
            title: 'ضغط قاعدة البيانات (VACUUM)',
            subtitle: 'تحرير المساحة غير المستخدمة وتحسين الأداء',
            icon: Icons.compress,
            color: Colors.amber.shade700,
            onTap: () => _showVacuumDialog(context, ref),
          ),

          _buildMaintenanceCard(
            title: 'إعادة تعيين المزامنة',
            subtitle: 'إعادة ضبط خدمة المزامنة مع الخادم',
            icon: Icons.sync_problem,
            color: Colors.orange,
            onTap: () => _showResetSyncDialog(context, ref),
          ),

          const SizedBox(height: 20),

          // ─── أدوات متقدمة ───
          _buildSectionTitle('أدوات متقدمة', Colors.red),
          const SizedBox(height: 8),

          _buildMaintenanceCard(
            title: 'معالجة الرصيد التراكمي',
            subtitle: 'تحويل المدفوعات التراكمية المعلقة إلى مدفوعات فعلية',
            icon: Icons.account_balance_wallet,
            color: Colors.teal,
            onTap: () => _showProcessPendingBalanceDialog(context, ref),
          ),

          _buildMaintenanceCard(
            title: 'إعادة محاولة Outbox الفاشل',
            subtitle: 'تعيد العمليات الفاشلة إلى الانتظار دون حذف أي بيانات',
            icon: Icons.outbox,
            color: Colors.deepPurple,
            onTap: () => _showOutboxResetDialog(context, ref),
          ),

          _buildMaintenanceCard(
            title: 'إعادة تشغيل مزامنة Cloudflare',
            subtitle: 'إعادة تشغيل مراقب المزامنة وفحص اتصاله',
            icon: Icons.restart_alt,
            color: Colors.red,
            onTap: () => _showRestartDialog(context),
          ),

          _buildMaintenanceCard(
            title: 'إعادة تعيين التطبيق',
            subtitle: 'حذف جميع البيانات المحلية وإعادة التهيئة',
            icon: Icons.delete_forever,
            color: Colors.red.shade900,
            onTap: () => _showResetAppDialog(context),
          ),

          const SizedBox(height: 24),

          // ✅ (2026-09-10) استعادة الوصول لأدوات تشخيصية موجودة فعلاً لكنها
          // كانت شاشات يتيمة بلا أي مدخل تنقل (نفس الوظائف حرفياً —
          // navigation فقط، لا منطق جديد).
          // ✅ (2026-09-17) طلب المستخدم: لا أقسام مخفية — العنوان ثابت
          // والمحتوى ظاهر دائماً.
          SettingsSectionHeader(
            title: 'أدوات تشخيصية متقدمة',
            icon: Icons.biotech,
            count: _buildDiagnosticTools().length,
            subtitle: 'تعارضات وسجل المزامنة · إصلاح قاعدة البيانات · أداء',
          ),
          ..._buildDiagnosticTools(),

          const SizedBox(height: 24),

          // ─── تحذير ───
          _buildWarningBanner(),
        ],
      ),
    );
  }

  Widget _buildPermissionDenied() {
    return Scaffold(
      appBar: AppBar(title: const Text('صيانة النظام')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.lock_outline, size: 48, color: Colors.red),
              const SizedBox(height: 12),
              const Text(
                'أدوات الصيانة متاحة للمدير والمشرف فقط',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Text(
                'تُعرض أدوات الصيانة للأدوار الإدارية (مدير/مدير نظام/مشرف)،\nوإعادة تعيين التطبيق للمدير وحده.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.grey.shade600),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// ✅ (2026-09-10) مداخل شاشات التشخيص — كل شاشة موجودة مسبقاً
  /// وتعمل بنفس المنطق؛ هذا القسم يضيف لها مسار وصول فقط.
  List<Widget> _buildDiagnosticTools() {
    Widget tile(
      String title,
      String subtitle,
      IconData icon,
      Color color,
      Widget screen,
    ) {
      return _buildMaintenanceCard(
        title: title,
        subtitle: subtitle,
        icon: icon,
        color: color,
        onTap: () => Navigator.push<void>(
          context,
          MaterialPageRoute<void>(builder: (_) => screen),
        ),
      );
    }

    return [
      tile(
        'تعارضات المزامنة',
        'عرض وحل تعارضات البيانات بين الأجهزة',
        Icons.merge_type,
        Colors.deepOrange,
        const SyncConflictsScreen(),
      ),
      tile(
        'سجل المزامنة',
        'تاريخ عمليات الرفع والسحب مع الفلترة',
        Icons.history,
        Colors.blue,
        const SyncHistoryScreen(),
      ),
      tile(
        'سجلات المزامنة والدمج',
        'سجلات تفصيلية لعمليات المزامنة مع النسخ',
        Icons.bug_report,
        Colors.blueGrey,
        const SyncDebugLogsScreen(),
      ),
      tile(
        'إصلاح قاعدة البيانات',
        'فحص شامل وإصلاح مشاكل قاعدة البيانات المحلية',
        Icons.build_circle,
        Colors.green,
        const DatabaseFixerScreen(),
      ),
      tile(
        'إصلاح Server IDs للغرف',
        'مواءمة معرفات الغرف مع الخادم',
        Icons.format_list_numbered,
        Colors.teal,
        const ServerIdFixerScreen(),
      ),
      tile(
        'الإصلاح التلقائي للنسخة الاحتياطية',
        'تشغيل الإصلاح اليدوي وتصدير سجل الإصلاح',
        Icons.healing,
        Colors.indigo,
        const RestoreFixScreen(),
      ),
      tile(
        'تحسين أداء المزامنة',
        'ملفات الأداء الجاهزة والفترة التكيفية والبطارية',
        Icons.battery_saver,
        Colors.green,
        const SyncPerformanceSettingsScreen(),
      ),
      tile(
        'إدارة النسخ والمزامنة',
        'لوحة مجمعة لحالة النسخ الاحتياطي والمزامنة السحابية',
        Icons.admin_panel_settings,
        Colors.deepPurple,
        const DataProtectionScreen(),
      ),
    ];
  }

  // ─── بطاقة معلومات النظام ─────────────────────────────

  Widget _buildSystemInfoCard() {
    return Card(
      elevation: 2,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.info_outline, color: Colors.blue, size: 22),
                const SizedBox(width: 8),
                const Text(
                  'معلومات النظام',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                if (!_isLoadingInfo)
                  IconButton(
                    icon: const Icon(Icons.refresh, size: 18),
                    tooltip: 'تحديث',
                    // ✅ P1 fix: تعطيل زر التحديث أثناء العملية
                    onPressed: _isWorking ? null : _loadSystemInfo,
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (_isLoadingInfo)
              const Center(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: CircularProgressIndicator(),
                ),
              )
            else if (_info != null)
              _buildRealSystemInfo(_info!)
            else
              const Text(
                'تعذر تحميل المعلومات',
                style: TextStyle(color: Colors.grey),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildRealSystemInfo(_SystemInfo info) {
    final dbSizeMb = (info.dbSizeBytes / (1024 * 1024)).toStringAsFixed(1);
    final formattedRecords = _formatNumber(info.totalRecords);
    final errorCount = info.logStats['error'] ?? 0;
    final criticalCount = info.logStats['critical'] ?? 0;

    return Column(
      children: [
        _infoRow(Icons.verified, 'إصدار التطبيق', info.appVersion),
        _infoRow(
          Icons.devices,
          'الجهاز',
          '${info.deviceModel} · ${info.osVersion}',
        ),
        _infoRow(
          Icons.storage,
          'قاعدة البيانات',
          info.dbConnected
              ? 'متصلة (إصدار ${info.dbSchemaVersion})'
              : 'غير متصلة',
          valueColor: info.dbConnected ? Colors.green : Colors.red,
        ),
        _infoRow(Icons.sd_storage, 'حجم قاعدة البيانات', '$dbSizeMb MB'),
        _infoRow(Icons.table_chart, 'إجمالي السجلات', formattedRecords),
        _infoRow(Icons.sync, 'آخر مزامنة', info.lastSyncTime ?? 'لم تتم بعد'),
        _infoRow(
          Icons.outbox,
          'Outbox معلّق',
          '${info.outboxCount}',
          valueColor: info.outboxCount > 0 ? Colors.orange : Colors.green,
        ),
        if (errorCount > 0 || criticalCount > 0)
          _infoRow(
            Icons.bug_report,
            'أخطاء مُسجّلة',
            '$errorCount أخطاء · $criticalCount حرجة',
            valueColor: Colors.red,
          ),
      ],
    );
  }

  Widget _infoRow(
    IconData icon,
    String label,
    String value, {
    Color? valueColor,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Icon(icon, size: 18, color: Colors.grey.shade600),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                color: Colors.grey.shade700,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: valueColor ?? Colors.black87,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  // ─── عناصر واجهة المستخدم المشتركة ─────────────────────

  Widget _buildSectionTitle(String title, Color color) {
    return Text(
      title,
      style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: color),
    );
  }

  Widget _buildMaintenanceCard({
    required String title,
    required String subtitle,
    required IconData icon,
    required Color color,
    required VoidCallback onTap,
  }) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 1,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: color.withValues(alpha: 0.15),
          child: Icon(icon, color: color, size: 20),
        ),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text(subtitle, style: const TextStyle(fontSize: 12)),
        trailing: const Icon(Icons.arrow_forward_ios, size: 14),
        onTap: _isWorking || !_canManageMaintenance ? null : onTap,
      ),
    );
  }

  Widget _buildWarningBanner() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.red.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.red.withValues(alpha: 0.2)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.warning_amber, color: Colors.red, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'استخدام أدوات الصيانة المتقدمة قد يؤثر على البيانات. '
              'تأكد من إنشاء نسخة احتياطية قبل المتابعة.',
              style: TextStyle(fontSize: 12, color: Colors.red.shade700),
            ),
          ),
        ],
      ),
    );
  }

  String _formatNumber(int n) {
    return n.toString().replaceAllMapped(
      RegExp(r'(\d)(?=(\d{3})+(?!\d))'),
      (m) => '${m[1]},',
    );
  }

  // ─── مساعد: مؤشر تقدم ─────────────────────────────────

  void _showLoading(String message) {
    setState(() => _isWorking = true);
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          content: Row(
            children: [
              const CircularProgressIndicator(strokeWidth: 2),
              const SizedBox(width: 16),
              Expanded(
                child: Text(message, style: const TextStyle(fontSize: 14)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _hideLoading() {
    if (mounted) {
      setState(() => _isWorking = false);
      final nav = Navigator.of(context, rootNavigator: true);
      if (nav.canPop()) {
        nav.pop();
      }
    }
  }

  void _showSnack(String message, {Color? color}) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message), backgroundColor: color));
    }
  }

  // ═══════════════════════════════════════════════════════════
  //  حوارات الصيانة
  // ═══════════════════════════════════════════════════════════

  // ─── تنظيف البيانات المؤقتة ───────────────────────────

  void _showCleanupDialog(BuildContext context, WidgetRef ref) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('تنظيف البيانات المؤقتة'),
          content: const Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cleaning_services, size: 40, color: Colors.blue),
              SizedBox(height: 12),
              Text('سيتم حذف الملفات المؤقتة والبيانات غير الضرورية.'),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                _showLoading('جاري التنظيف...');
                try {
                  await ref
                      .read(backupStatusProvider.notifier)
                      .cleanupTempFiles();
                  _hideLoading();
                  _showSnack(
                    'تم تنظيف الملفات المؤقتة دون مسح سجلات التشخيص',
                    color: Colors.green,
                  );
                  unawaited(_loadSystemInfo());
                } catch (e) {
                  _hideLoading();
                  _showSnack('خطأ: $e', color: Colors.red);
                }
              },
              child: const Text('تنظيف'),
            ),
          ],
        ),
      ),
    );
  }

  // ─── فحص قاعدة البيانات ──────────────────────────────

  void _showDatabaseCheckDialog(BuildContext context) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('فحص قاعدة البيانات'),
          content: const Text(
            'سيتم تشغيل PRAGMA integrity_check وفحص المراجع '
            'والمراجعات المنطقية دون تعديل البيانات.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                _showLoading('جاري فحص قاعدة البيانات...');
                try {
                  final db = ref.read(databaseProvider);
                  final sqliteResult = await DatabaseHealthChecker.instance
                      .checkIntegrity();
                  if (sqliteResult == null) {
                    throw StateError('تعذر تنفيذ PRAGMA integrity_check');
                  }
                  final foreignKeyViolations = await db
                      .customSelect('PRAGMA foreign_key_check')
                      .get();
                  final logicalReport = await SyncIntegrityChecker.instance
                      .verify(db);
                  final tableChecks = await ref
                      .read(syncOrchestratorProvider)
                      .verifyDataIntegrity();
                  _hideLoading();
                  if (mounted) {
                    _showIntegrityResults(
                      _DatabaseInspectionResult(
                        sqliteHealthy: sqliteResult == 'ok',
                        sqliteMessage: sqliteResult,
                        foreignKeyViolations: foreignKeyViolations.length,
                        logicalReport: logicalReport,
                        tableChecks: tableChecks,
                      ),
                    );
                  }
                } catch (e) {
                  _hideLoading();
                  _showSnack('خطأ في الفحص: $e', color: Colors.red);
                }
              },
              child: const Text('بدء الفحص'),
            ),
          ],
        ),
      ),
    );
  }

  void _showIntegrityResults(_DatabaseInspectionResult result) {
    final checks = result.tableChecks;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Row(
            children: [
              Icon(
                result.isHealthy ? Icons.verified : Icons.error,
                color: result.isHealthy ? Colors.green : Colors.red,
              ),
              const SizedBox(width: 8),
              const Text('نتائج الفحص'),
            ],
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  result.isHealthy
                      ? 'القاعدة سليمة: SQLite والمراجع والجداول سليمة'
                      : 'تم اكتشاف مشكلة في سلامة القاعدة',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: result.isHealthy ? Colors.green : Colors.red,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'SQLite: ${result.sqliteMessage} · '
                  'مخالفات FK: ${result.foreignKeyViolations} · '
                  'مشاكل منطقية: ${result.logicalReport.issueCount} · '
                  'جداول: ${checks.length}/6',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: checks.length,
                    itemBuilder: (_, i) {
                      final check = checks[i];
                      return ListTile(
                        dense: true,
                        leading: const Icon(Icons.table_chart, size: 18),
                        title: Text(check.tableName),
                        subtitle: Text('${check.recordCount} سجل'),
                        trailing: Text(
                          // ✅ P1 fix: حماية من RangeError إذا كان checksum أقصر من 8 أحرف
                          check.checksum.length >= 8
                              ? check.checksum.substring(0, 8)
                              : check.checksum,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إغلاق'),
            ),
          ],
        ),
      ),
    );
  }

  // ─── VACUUM ─────────────────────────────────────────────

  void _showVacuumDialog(BuildContext context, WidgetRef ref) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('ضغط قاعدة البيانات'),
          content: const Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.compress, size: 40, color: Colors.amber),
              SizedBox(height: 12),
              Text(
                'سيتم تنفيذ VACUUM لتحرير المساحة غير المستخدمة.\n'
                'يتطلب مساحة مؤقتة، ولا يمكن تشغيله عند وجود تغييرات لم تُرفع.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                try {
                  final pending = await ref
                      .read(outboxDaoProvider)
                      .countUndeliveredToPrimary();
                  if (pending > 0) {
                    _showSnack(
                      'لا يمكن ضغط قاعدة البيانات: توجد $pending تغييرات لم تُرفع إلى Cloudflare.',
                      color: Colors.orange,
                    );
                    return;
                  }

                  _showLoading('جاري ضغط قاعدة البيانات (VACUUM)...');
                  try {
                    final db = ref.read(databaseProvider);
                    final sizeBefore = await _getTotalDbSizeBytes();
                    await db.customStatement('VACUUM');
                    final sizeAfter = await _getTotalDbSizeBytes();
                    final saved = sizeBefore - sizeAfter;
                    _hideLoading();
                    _showSnack(
                      'تم الضغط بنجاح — تم تحرير ${(saved / 1024).toStringAsFixed(0)} KB',
                      color: Colors.green,
                    );
                    unawaited(_loadSystemInfo());
                  } catch (e) {
                    _hideLoading();
                    _showSnack('خطأ في الضغط: $e', color: Colors.red);
                  }
                } catch (e) {
                  _showSnack('تعذر التحقق من Outbox: $e', color: Colors.red);
                }
              },
              child: const Text('ضغط'),
            ),
          ],
        ),
      ),
    );
  }

  Future<int> _getTotalDbSizeBytes() async {
    final dbDir = await sqflite.getDatabasesPath();
    int total = 0;
    for (final ext in ['', '-wal', '-shm']) {
      final file = File(p.join(dbDir, 'marina_hotel.db$ext'));
      if (file.existsSync()) {
        total += await file.length();
      }
    }
    return total;
  }

  // ─── إعادة تعيين المزامنة ─────────────────────────────

  void _showResetSyncDialog(BuildContext context, WidgetRef ref) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('إعادة تعيين المزامنة'),
          content: const Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.sync_problem, size: 40, color: Colors.orange),
              SizedBox(height: 12),
              Text(
                'سيتم إيقاف المزامنة الحالية ومسح ذاكرة التخزين المؤقت '
                'ثم بدء مزامنة جديدة.',
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                _showLoading('جاري إعادة تعيين المزامنة...');
                try {
                  await ref
                      .read(maintenanceServiceProvider)
                      .resetSyncAndResync(
                        resetOutboxErrors: () =>
                            ref.read(outboxDaoProvider).resetErrors(),
                      );
                  _hideLoading();
                  _showSnack(
                    'تم إعادة تعيين المزامنة بنجاح',
                    color: Colors.green,
                  );
                  unawaited(_loadSystemInfo());
                } catch (e) {
                  _hideLoading();
                  _showSnack('خطأ في إعادة التعيين: $e', color: Colors.red);
                }
              },
              child: const Text('إعادة التعيين'),
            ),
          ],
        ),
      ),
    );
  }

  // ─── معالجة الرصيد التراكمي ──────────────────────────

  void _showProcessPendingBalanceDialog(BuildContext context, WidgetRef ref) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.account_balance_wallet, color: Colors.teal),
              SizedBox(width: 8),
              Text('معالجة الرصيد التراكمي'),
            ],
          ),
          content: const Text(
            'سيتم البحث عن المدفوعات التراكمية المعلقة وتحويلها '
            'إلى مدفوعات فعلية مع إعادة حساب الأرصدة.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                _showLoading('جاري معالجة الرصيد التراكمي...');
                try {
                  final result = await _processPendingBalances(ref);
                  _hideLoading();
                  if (result.isEmpty) {
                    _showSnack(
                      'لا توجد مدفوعات تراكمية معلقة',
                      color: Colors.blue,
                    );
                  } else if (mounted) {
                    _showProcessingResultDialog(context, result);
                  }
                } catch (e) {
                  _hideLoading();
                  _showSnack('خطأ: $e', color: Colors.red);
                }
              },
              style: ElevatedButton.styleFrom(backgroundColor: Colors.teal),
              child: const Text('معالجة'),
            ),
          ],
        ),
      ),
    );
  }

  Future<List<Map<String, dynamic>>> _processPendingBalances(
    WidgetRef ref,
  ) async {
    final db = ref.read(databaseProvider);
    final paymentsRepo = ref.read(paymentsRepoProvider);
    final derivedService = BookingDerivedFieldsService(db);

    final pendingPayments =
        await (db.select(db.payments)
              ..where((p) => p.isPendingBalance.equals(true))
              ..where((p) => p.isVoided.equals(false))
              ..where((p) => p.deletedAt.isNull()))
            .get();

    if (pendingPayments.isEmpty) {
      return const <Map<String, dynamic>>[];
    }

    final results = await db.transaction(() async {
      final batchResults = <Map<String, dynamic>>[];
      final affectedBookingIds = <int>{};
      for (final payment in pendingPayments) {
        final updated = await paymentsRepo.update(
          payment.id,
          isPendingBalance: false,
          revenueType: 'room',
        );
        if (updated != 1) {
          throw StateError('تعذر تحويل الدفعة رقم ${payment.id}');
        }
        batchResults.add({
          'id': payment.id,
          'roomNumber': payment.roomNumber ?? '—',
          'amount': payment.amount,
          'paymentDate': payment.paymentDate,
          'paymentMethod': payment.paymentMethod,
        });
        if (payment.bookingLocalId != null) {
          affectedBookingIds.add(payment.bookingLocalId!);
        }
      }

      for (final bookingId in affectedBookingIds) {
        await derivedService.refreshForBookingId(bookingId);
      }
      await derivedService.refreshAllActiveBookings();
      return batchResults;
    });

    try {
      await CloudflareSyncManager.instance.pushLocalChanges();
    } catch (e) {
      throw StateError(
        'تم التحويل محلياً داخل معاملة واحدة، لكن فشل رفع '
        'التغييرات إلى Cloudflare: $e',
      );
    }
    return results;
  }

  void _showProcessingResultDialog(
    BuildContext context,
    List<Map<String, dynamic>> results,
  ) {
    final totalAmount = results.fold<double>(
      0,
      (s, r) => s + (r['amount'] as double),
    );

    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => Directionality(
          textDirection: TextDirection.rtl,
          child: AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.check_circle, color: Colors.teal),
                SizedBox(width: 8),
                Text('تمت المعالجة بنجاح'),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.teal.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.payments, color: Colors.teal, size: 20),
                      const SizedBox(width: 8),
                      Text(
                        '${results.length} دفعة',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Colors.teal,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        '${totalAmount.toStringAsFixed(0)} ر.ي',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          color: Colors.teal,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 250),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: results.length,
                    itemBuilder: (_, i) {
                      final r = results[i];
                      return ListTile(
                        dense: true,
                        leading: CircleAvatar(
                          radius: 14,
                          backgroundColor: Colors.teal.withValues(alpha: 0.1),
                          child: Text(
                            r['roomNumber'] as String,
                            style: const TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                              color: Colors.teal,
                            ),
                          ),
                        ),
                        title: Text(
                          '${(r['amount'] as double).toStringAsFixed(0)} ر.ي — ${r['paymentMethod']}',
                          style: const TextStyle(fontSize: 12),
                        ),
                        subtitle: Text(
                          r['paymentDate'] as String,
                          style: const TextStyle(
                            fontSize: 10,
                            color: Colors.grey,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('إغلاق'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ─── مسح Outbox ───────────────────────────────────────

  void _showOutboxResetDialog(BuildContext context, WidgetRef ref) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('إعادة محاولة Outbox الفاشل'),
          content: const Text(
            'ستُعاد العمليات الفاشلة فقط إلى حالة "معلقة" للمحاولة مرة أخرى.\n'
            'لن تُحذف أي عملية أو بيانات محلية.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                _showLoading('جاري إعادة تعيين Outbox...');
                try {
                  final outboxDao = ref.read(outboxDaoProvider);
                  await outboxDao.resetErrors();
                  final stuckCount = await outboxDao.cleanupStuckEntries();
                  _hideLoading();
                  _showSnack(
                    'تم إعادة تعيين Outbox ($stuckCount عملية عالقة)',
                    color: Colors.green,
                  );
                  unawaited(_loadSystemInfo());
                } catch (e) {
                  _hideLoading();
                  _showSnack('خطأ: $e', color: Colors.red);
                }
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.deepPurple,
              ),
              child: const Text('إعادة المحاولة'),
            ),
          ],
        ),
      ),
    );
  }

  // ─── إعادة تشغيل مزامنة Cloudflare ─────────────────────

  void _showRestartDialog(BuildContext context) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('إعادة تشغيل مزامنة Cloudflare'),
          content: const Text(
            'سيتم إعادة تشغيل مراقب المزامنة وإعادة فحص '
            'اتصال Cloudflare. قد يستغرق ذلك بضع ثوانٍ.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                _showLoading('جاري إعادة تشغيل مزامنة Cloudflare...');
                try {
                  await ref.read(syncGuardianProvider).restart();
                  _hideLoading();
                  _showSnack(
                    'تم إعادة تشغيل مزامنة Cloudflare بنجاح',
                    color: Colors.green,
                  );
                  unawaited(_loadSystemInfo());
                } catch (e) {
                  _hideLoading();
                  _showSnack('خطأ: $e', color: Colors.red);
                }
              },
              style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
              child: const Text('إعادة التشغيل'),
            ),
          ],
        ),
      ),
    );
  }

  // ─── إعادة تعيين التطبيق ─────────────────────────────

  void _showResetAppDialog(BuildContext context) {
    // ✅ (منزولة من فرع الأداء) إعادة تعيين التطبيق للمدير وحده
    // (نهج _requireAdmin في المرجع) — حارس صريح حتى لو وصل الحدث من مسار آخر.
    if (!_isAdminMaintenance) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('⚠️ إعادة تعيين التطبيق متاحة للمدير فقط'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.delete_forever, color: Colors.red),
              SizedBox(width: 8),
              Text('إعادة تعيين التطبيق', style: TextStyle(color: Colors.red)),
            ],
          ),
          content: const Text(
            'تحذير: هذا الإجراء لا يمكن التراجع عنه!\n\n'
            'سيتم حذف جميع البيانات المحلية نهائياً وإعادة التهيئة.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.pop(ctx);
                _showConfirmResetDialog(context);
              },
              style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
              child: const Text('إعادة التعيين'),
            ),
          ],
        ),
      ),
    );
  }

  void _showConfirmResetDialog(BuildContext context) {
    final confirmationController = TextEditingController();
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: const Text('تأكيد نهائي'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'سيُحذف مخزن البيانات المحلي فقط. يجب رفع جميع التغييرات '
                  'إلى Cloudflare أو إنشاء نسخة احتياطية قبل المتابعة.',
                ),
                const SizedBox(height: 16),
                const Text('اكتب «حذف» لتفعيل زر الحذف.'),
                const SizedBox(height: 8),
                TextField(
                  controller: confirmationController,
                  autofocus: true,
                  onChanged: (_) => setDialogState(() {}),
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    hintText: 'حذف',
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('إلغاء'),
              ),
              ElevatedButton(
                onPressed: confirmationController.text.trim() == 'حذف'
                    ? () => _confirmResetApp(ctx)
                    : null,
                style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                child: const Text('تأكيد الحذف'),
              ),
            ],
          ),
        ),
      ).whenComplete(confirmationController.dispose),
    );
  }

  Future<void> _confirmResetApp(BuildContext dialogContext) async {
    if (!_isAdminMaintenance || !mounted) {
      return;
    }

    var dialogClosed = false;
    try {
      final pending = await ref
          .read(outboxDaoProvider)
          .countUndeliveredToPrimary();
      if (pending > 0) {
        if (mounted) {
          Navigator.pop(dialogContext);
          dialogClosed = true;
          _showSnack(
            'تم إلغاء الحذف: توجد $pending تغييرات لم تُرفع. '
            'ارفعها إلى Cloudflare أولاً.',
            color: Colors.orange,
          );
        }
        return;
      }

      if (!mounted) {
        return;
      }
      Navigator.pop(dialogContext);
      dialogClosed = true;
      _showLoading('جاري إعادة تعيين التطبيق...');
      await _performDatabaseReset();
    } catch (e) {
      if (mounted && !dialogClosed) {
        Navigator.pop(dialogContext);
      }
      if (mounted) {
        _hideLoading();
        _showSnack('تعذر التحقق من Outbox: $e', color: Colors.red);
      }
    }
  }

  Future<void> _performDatabaseReset() async {
    var needsRecovery = true;
    try {
      await ref.read(syncGuardianProvider).stop();
      await DatabaseManager.close();

      final dbPath = p.join(
        await sqflite.getDatabasesPath(),
        SqliteBackupRestore.kDefaultDbFileName,
      );
      await sqflite.deleteDatabase(dbPath);

      final prefs = await SharedPreferences.getInstance();
      const keysToRemove = [
        'appwrite_last_sync_time',
        'appwrite_pull_after_drive_skip_done',
        'sync_last_pull_booking_nights',
        'appwrite_delta_sync_enabled',
        'last_auto_backup_timestamp',
        'auto_backup_enabled',
        'delta_sync_enabled',
        'backup_mode',
        'appwrite_last_delta_sync',
        'last_app_open_pull',
        'device_id',
        'appwrite_delta_device_id',
        'cf_last_pull_cursor',
        'cf_full_sync_completed',
      ];
      for (final key in keysToRemove) {
        await prefs.remove(key);
      }

      await DatabaseManager.reopen();
      final reopenedDatabase = DatabaseManager.instance;
      ref.read(databaseGenerationProvider.notifier).state++;

      final cloudflare = CloudflareSyncManager.instance;
      cloudflare.reattachDatabase(reopenedDatabase);
      await cloudflare.resetSyncState();
      await ref.read(syncGuardianProvider).replaceDatabase(reopenedDatabase);
      needsRecovery = false;

      _hideLoading();
      _showSnack(
        'تمت إعادة التعيين وربط Cloudflare بالقاعدة الجديدة.',
        color: Colors.green,
      );
      unawaited(_loadSystemInfo());
    } catch (e) {
      _hideLoading();
      _showSnack('خطأ في إعادة التعيين: $e', color: Colors.red);
    } finally {
      if (needsRecovery) {
        await _recoverAfterDatabaseReset();
      }
    }
  }

  Future<void> _recoverAfterDatabaseReset() async {
    try {
      if (!DatabaseManager.isInitialized) {
        await DatabaseManager.reopen();
      }
      final recoveredDatabase = DatabaseManager.instance;
      ref.read(databaseGenerationProvider.notifier).state++;

      final cloudflare = CloudflareSyncManager.instance;
      cloudflare.reattachDatabase(recoveredDatabase);
      await cloudflare.resetSyncState();
      await ref.read(syncGuardianProvider).replaceDatabase(recoveredDatabase);
    } catch (e) {
      dlog(() => '❌ Database reset recovery failed: $e');
      if (mounted) {
        _showSnack(
          'تعذر استعادة قاعدة البيانات بعد الفشل: $e',
          color: Colors.red,
        );
      }
    }
  }
}
