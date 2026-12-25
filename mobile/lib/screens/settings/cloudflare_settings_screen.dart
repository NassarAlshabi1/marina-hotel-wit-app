// ignore_for_file: use_build_context_synchronously
import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../components/app_scaffold.dart';
import '../../providers/appwrite_providers.dart' as ap;
import '../../services/appwrite_cache_manager.dart';
import '../../services/appwrite_logger.dart';
import '../../services/appwrite_models.dart';
import '../../services/cloudflare_backup_service.dart';
import '../../services/cloudflare_csv_export_service.dart';
import '../../services/cloudflare_xlsx_export_service.dart';
import '../../utils/safe_prefs.dart';
import 'cloudflare_connection_settings_screen.dart';
import 'cloudflare_logs_screen.dart';
import 'cloudflare_sync_stats_screen.dart';

class CloudflareSettingsScreen extends ConsumerStatefulWidget {
  const CloudflareSettingsScreen({super.key});

  @override
  ConsumerState<CloudflareSettingsScreen> createState() =>
      _AppwriteSettingsScreenState();
}

class _AppwriteSettingsScreenState
    extends ConsumerState<CloudflareSettingsScreen> {
  bool _cacheEnabled = true;
  int _cacheTTLHours = 6;
  int _cacheMaxSizeMB = 20;
  String _logLevel = 'info';
  bool _logConsole = true;
  bool _logFile = false;
  bool _isLoading = false;

  /// تنفيذ آمن لـ setState — يتحقق من mounted قبل الاستدعاء.
  void _safeSetState(VoidCallback fn) {
    if (mounted) {
      setState(fn);
    } else {
      fn();
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadSettings());
    unawaited(_checkConnection());
  }

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) {
      return;
    }
    // قراءات آمنة: قيمة فاسدة النوع/خارج خيارات القائمة المنسدلة
    // كانت ترمي TypeError أو تُسقط Dropdown (قيمة بلا عنصر).
    final cacheTtl = prefs.safeInt('appwrite_cache_ttl', fallback: 6);
    final cacheMaxSize = prefs.safeInt(
      'appwrite_cache_max_size',
      fallback: 20,
    );
    setState(() {
      _cacheEnabled = prefs.safeBool('appwrite_cache_enabled', fallback: true);
      _cacheTTLHours = const [1, 2, 6, 12, 24].contains(cacheTtl)
          ? cacheTtl
          : 6;
      _cacheMaxSizeMB = const [5, 10, 20, 50, 100].contains(cacheMaxSize)
          ? cacheMaxSize
          : 20;
      _logLevel = prefs.safeString('appwrite_log_level') ?? 'info';
      _logConsole = prefs.safeBool('appwrite_log_console', fallback: true);
      _logFile = prefs.safeBool('appwrite_log_file', fallback: false);
    });
    await _applyLoggerSettings();
  }

  LogLevel _selectedLogLevel() {
    switch (_logLevel) {
      case 'debug':
        return LogLevel.debug;
      case 'warning':
        return LogLevel.warning;
      case 'error':
        return LogLevel.error;
      case 'critical':
        return LogLevel.critical;
      case 'info':
      default:
        return LogLevel.info;
    }
  }

  Future<void> _applyLoggerSettings() {
    return ref
        .read(ap.appwriteLoggerProvider)
        .initialize(
          minLevel: _selectedLogLevel(),
          enableConsole: _logConsole,
          enableFile: _logFile,
        );
  }

  Future<void> _saveLocalSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('appwrite_cache_enabled', _cacheEnabled);
    await prefs.setInt('appwrite_cache_ttl', _cacheTTLHours);
    await prefs.setInt('appwrite_cache_max_size', _cacheMaxSizeMB);
    await prefs.setString('appwrite_log_level', _logLevel);
    await prefs.setBool('appwrite_log_console', _logConsole);
    await prefs.setBool('appwrite_log_file', _logFile);
  }

  Future<void> _copyToClipboard(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('📋 تم النسخ إلى الحافظة'),
          backgroundColor: Colors.green,
          duration: Duration(seconds: 1),
        ),
      );
    }
  }

  Future<void> _checkConnection() async {
    await ref.read(ap.connectionStatusProvider.notifier).checkConnection();
  }

  /// ✅ إصلاح شاشة إعدادات Appwrite Cloud: يُستدعى عند العودة من شاشة
  /// إعدادات الاتصال — يعيد فحص الاتصال ويُحدّث معلومات المشروع المعروضة
  /// (Endpoint/Project/Database) التي كانت تبقى قديمة بعد تغيير الإعدادات.
  Future<void> _refreshAfterConfigChange() async {
    ref.invalidate(ap.projectInfoProvider);
    await _checkConnection();
  }

  @override
  Widget build(BuildContext context) {
    final connectionState = ref.watch(ap.connectionStatusProvider);
    final syncStatsAsync = ref.watch(ap.syncStatsProvider);
    final cacheStats = ref.watch(ap.cacheStatsProvider);
    final logStats = ref.watch(ap.logStatsProvider);
    final projectInfo = ref.watch(ap.projectInfoProvider);
    final devicesAsync = ref.watch(ap.devicesListProvider);

    return AppScaffold(
      title: 'إعدادات Appwrite',
      body: RefreshIndicator(
        onRefresh: () async {
          await _checkConnection();
          ref.invalidate(ap.projectInfoProvider);
          ref.invalidate(ap.syncStatsProvider);
          ref.invalidate(ap.devicesListProvider);
        },
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // قسم حالة الاتصال
            _buildConnectionSection(context, connectionState, projectInfo),
            const SizedBox(height: 16),

            // قسم المزامنة
            _buildSyncSection(context, syncStatsAsync),
            const SizedBox(height: 16),

            // قسم التخزين المؤقت
            _buildCacheSection(context, cacheStats),
            const SizedBox(height: 16),

            // قسم السجلات
            _buildLogsSection(context, logStats),
            const SizedBox(height: 16),

            // قسم الأجهزة المسجلة
            _buildDevicesSection(context, devicesAsync),
            const SizedBox(height: 16),

            // قسم إدارة البيانات
            _buildDataManagementSection(context),
            const SizedBox(height: 16),

            // قسم الاختبارات
            _buildTestingSection(context),
          ],
        ),
      ),
    );
  }

  // ==================== قسم حالة الاتصال ====================
  Widget _buildConnectionSection(
    BuildContext context,
    ap.ConnectionState state,
    Map<String, String> info,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.cloud, color: Colors.blue, size: 24),
                SizedBox(width: 8),
                Text(
                  'حالة الاتصال',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const Divider(height: 24),

            // مؤشر الحالة
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: state.isConnected
                    ? Colors.green.shade50
                    : Colors.red.shade50,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: state.isConnected ? Colors.green : Colors.red,
                  width: 2,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    state.isConnected ? Icons.check_circle : Icons.error,
                    color: state.isConnected ? Colors.green : Colors.red,
                    size: 32,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          state.isConnected ? 'متصل بنجاح' : 'غير متصل',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: state.isConnected
                                ? Colors.green
                                : Colors.red,
                          ),
                        ),
                        if (state.errorMessage != null) ...[
                          const SizedBox(height: 4),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  state.errorMessage!,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Colors.red.shade700,
                                  ),
                                ),
                              ),
                              IconButton(
                                onPressed: () =>
                                    _copyToClipboard(state.errorMessage!),
                                icon: const Icon(Icons.copy, size: 16),
                                tooltip: 'نسخ الخطأ',
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            ListTile(
              leading: const Icon(Icons.settings, color: Colors.blue),
              title: const Text('إعدادات الاتصال السحابي'),
              subtitle: const Text('تغيير Endpoint و Project و Database'),
              trailing: const Icon(Icons.arrow_forward_ios, size: 16),
              onTap: () async {
                await Navigator.push<void>(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => const CloudflareConnectionSettingsScreen(),
                  ),
                );
                // تحديث الحالة والمعلومات فور العودة من شاشة إعدادات الاتصال
                if (mounted) {
                  await _refreshAfterConfigChange();
                }
              },
            ),
            const Divider(height: 24),

            // معلومات المشروع
            _buildInfoRow('Endpoint', info['endpoint'] ?? '---'),
            _buildInfoRow('Project ID', info['projectId'] ?? '---'),
            _buildInfoRow('Database ID', info['databaseId'] ?? '---'),

            const SizedBox(height: 12),

            // زر اختبار الاتصال
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: state.isChecking ? null : _checkConnection,
                icon: state.isChecking
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh),
                label: Text(
                  state.isChecking ? 'جاري الفحص...' : 'اختبار الاتصال',
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== قسم المزامنة ====================
  Widget _buildSyncSection(
    BuildContext context,
    AsyncValue<Map<String, dynamic>> statsAsync,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.sync, color: Colors.cyan, size: 24),
                SizedBox(width: 8),
                Text(
                  'المزامنة بين الأجهزة',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'تُدار الفترة والتشغيل التلقائي والشبكة والبطارية من شاشة المزامنة الموحدة.',
              style: TextStyle(color: Colors.grey),
            ),
            const Divider(height: 24),
            statsAsync.when(
              data: (stats) => _buildSyncStats(context, stats),
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => Text(
                'تعذر تحميل الإحصاءات: $e',
                style: const TextStyle(color: Colors.red),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: _isLoading ? null : _syncNow,
                icon: const Icon(Icons.sync),
                label: const Text('مزامنة الآن'),
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () => Navigator.push<void>(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => const CloudflareSyncStatsScreen(),
                  ),
                ),
                icon: const Icon(Icons.analytics),
                label: const Text('عرض التفاصيل'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSyncStats(BuildContext context, Map<String, dynamic> stats) {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _buildStatCard(
                title: 'إجمالي',
                value: '${stats['totalSyncs'] ?? 0}',
                icon: Icons.sync_alt,
                color: Colors.blue,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _buildStatCard(
                title: 'ناجح',
                value: '${stats['successfulSyncs'] ?? 0}',
                icon: Icons.check_circle,
                color: Colors.green,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _buildStatCard(
                title: 'فشل',
                value: '${stats['failedSyncs'] ?? 0}',
                icon: Icons.error,
                color: Colors.red,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _buildStatCard(
                title: 'رفع',
                value: '${stats['totalRecordsPushed'] ?? 0}',
                icon: Icons.upload,
                color: Colors.orange,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _buildStatCard(
                title: 'تحميل',
                value: '${stats['totalRecordsPulled'] ?? 0}',
                icon: Icons.download,
                color: Colors.purple,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _buildStatCard(
                title: 'تضارب',
                value: '${stats['totalConflicts'] ?? 0}',
                icon: Icons.warning,
                color: Colors.amber,
              ),
            ),
          ],
        ),
        if (stats['lastSyncTime'] != null) ...[
          const SizedBox(height: 8),
          Text(
            'آخر مزامنة: ${_formatDateTime(stats['lastSyncTime'] as String?)}',
            style: const TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ],
    );
  }

  // ==================== قسم التخزين المؤقت ====================
  Widget _buildCacheSection(BuildContext context, CacheStatistics cacheStats) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.storage, color: Colors.purple, size: 24),
                SizedBox(width: 8),
                Text(
                  'إعدادات التخزين المؤقت',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const Divider(height: 24),

            // تفعيل التخزين المؤقت
            _buildSettingSwitch(
              title: 'تفعيل التخزين المؤقت',
              subtitle: 'تحسين الأداء وتقليل استهلاك البيانات',
              value: _cacheEnabled,
              onChanged: (value) {
                setState(() => _cacheEnabled = value);
                unawaited(_saveLocalSettings());
                ref.read(ap.appwriteCacheManagerProvider).setEnabled(value);
              },
            ),

            // مدة الصلاحية
            ListTile(
              title: const Text('مدة صلاحية البيانات'),
              subtitle: Text('$_cacheTTLHours ساعة'),
              trailing: DropdownButton<int>(
                value: _cacheTTLHours,
                items: [1, 2, 6, 12, 24].map((int value) {
                  return DropdownMenuItem<int>(
                    value: value,
                    child: Text('$value ساعة'),
                  );
                }).toList(),
                onChanged: (value) {
                  if (value != null) {
                    setState(() => _cacheTTLHours = value);
                    unawaited(_saveLocalSettings());
                    ref
                        .read(ap.appwriteCacheManagerProvider)
                        .setDefaultTTL(Duration(hours: value));
                  }
                },
              ),
            ),

            // الحد الأقصى للحجم
            ListTile(
              title: const Text('الحد الأقصى لحجم الذاكرة'),
              subtitle: Text('$_cacheMaxSizeMB ميجابايت'),
              trailing: DropdownButton<int>(
                value: _cacheMaxSizeMB,
                items: [5, 10, 20, 50, 100].map((int value) {
                  return DropdownMenuItem<int>(
                    value: value,
                    child: Text('$value MB'),
                  );
                }).toList(),
                onChanged: (value) {
                  if (value != null) {
                    setState(() => _cacheMaxSizeMB = value);
                    unawaited(_saveLocalSettings());
                    ref
                        .read(ap.appwriteCacheManagerProvider)
                        .setMaxSizeMB(value);
                  }
                },
              ),
            ),

            const Divider(height: 24),

            // إحصائيات الذاكرة المؤقتة
            Row(
              children: [
                Expanded(
                  child: _buildStatCard(
                    title: 'العناصر',
                    value: '${cacheStats.validEntries}',
                    icon: Icons.inventory_2,
                    color: Colors.blue,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildStatCard(
                    title: 'الحجم',
                    value: cacheStats.totalSizeMB,
                    icon: Icons.data_usage,
                    color: Colors.green,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildStatCard(
                    title: 'الاستخدام',
                    value: '${cacheStats.usagePercentage.toStringAsFixed(0)}%',
                    icon: Icons.pie_chart,
                    color: Colors.orange,
                  ),
                ),
              ],
            ),

            const SizedBox(height: 12),

            // زر مسح الذاكرة المؤقتة
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: _isLoading ? null : _clearCache,
                icon: const Icon(Icons.delete_sweep),
                label: const Text('مسح الذاكرة المؤقتة'),
                style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== قسم السجلات ====================
  Widget _buildLogsSection(BuildContext context, Map<String, int> stats) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.article, color: Colors.green, size: 24),
                SizedBox(width: 8),
                Text(
                  'إعدادات السجلات',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const Divider(height: 24),

            // مستوى التسجيل
            ListTile(
              title: const Text('مستوى التسجيل'),
              subtitle: Text(_logLevel.toUpperCase()),
              trailing: DropdownButton<String>(
                value: _logLevel,
                items: ['debug', 'info', 'warning', 'error', 'critical'].map((
                  String value,
                ) {
                  return DropdownMenuItem<String>(
                    value: value,
                    child: Text(value.toUpperCase()),
                  );
                }).toList(),
                onChanged: (value) async {
                  if (value != null) {
                    setState(() => _logLevel = value);
                    await _saveLocalSettings();
                    if (!mounted) return;
                    await _applyLoggerSettings();
                  }
                },
              ),
            ),

            // تسجيل في Console
            _buildSettingSwitch(
              title: 'تسجيل في Console',
              subtitle: 'عرض السجلات في وحدة التحكم',
              value: _logConsole,
              onChanged: (value) async {
                setState(() => _logConsole = value);
                await _saveLocalSettings();
                if (!mounted) return;
                await _applyLoggerSettings();
              },
            ),

            // تسجيل في الملفات
            _buildSettingSwitch(
              title: 'تسجيل في الملفات',
              subtitle: 'حفظ السجلات في ملفات نصية',
              value: _logFile,
              onChanged: (value) async {
                setState(() => _logFile = value);
                await _saveLocalSettings();
                if (!mounted) return;
                await _applyLoggerSettings();
              },
            ),

            const Divider(height: 24),

            // إحصائيات السجلات
            Row(
              children: [
                Expanded(
                  child: _buildStatCard(
                    title: 'الإجمالي',
                    value: '${stats['total'] ?? 0}',
                    icon: Icons.article,
                    color: Colors.blue,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildStatCard(
                    title: 'أخطاء',
                    value: '${stats['error'] ?? 0}',
                    icon: Icons.error,
                    color: Colors.red,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildStatCard(
                    title: 'تحذيرات',
                    value: '${stats['warning'] ?? 0}',
                    icon: Icons.warning,
                    color: Colors.orange,
                  ),
                ),
              ],
            ),

            const SizedBox(height: 12),

            // أزرار السجلات
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: () {
                      unawaited(
                        Navigator.push<void>(
                          context,
                          MaterialPageRoute<void>(
                            builder: (context) => const CloudflareLogsScreen(),
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.visibility),
                    label: const Text('عرض السجلات'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: _isLoading ? null : _exportLogs,
                    icon: const Icon(Icons.file_download),
                    label: const Text('تصدير'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: _isLoading ? null : _clearLogs,
                    icon: const Icon(Icons.delete),
                    label: const Text('مسح'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.red,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // ==================== قسم الأجهزة المسجلة ====================
  Widget _buildDevicesSection(
    BuildContext context,
    AsyncValue<List<AppwriteDevice>> devicesAsync,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.devices, color: Colors.teal, size: 24),
                SizedBox(width: 8),
                Text(
                  'الأجهزة المسجلة',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const Divider(height: 24),

            devicesAsync.when(
              data: (devices) {
                if (devices.isEmpty) {
                  return const Center(
                    child: Padding(
                      padding: EdgeInsets.all(16),
                      child: Text('لا توجد أجهزة مسجلة'),
                    ),
                  );
                }
                return Column(
                  children: devices.map<Widget>((device) {
                    return ListTile(
                      leading: const Icon(
                        Icons.phone_android,
                        color: Colors.teal,
                      ),
                      title: Text(device.deviceName),
                      subtitle: Text(
                        '${device.deviceModel} - ${device.osVersion}',
                      ),
                      trailing: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: device.status == 'active'
                              ? Colors.green
                              : Colors.grey,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          device.status == 'active' ? 'نشط' : 'غير نشط',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                );
              },
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => Row(
                children: [
                  Expanded(
                    child: Text(
                      'خطأ: $e',
                      style: const TextStyle(color: Colors.red),
                    ),
                  ),
                  IconButton(
                    onPressed: () => _copyToClipboard('خطأ: $e'),
                    icon: const Icon(Icons.copy, size: 16),
                    tooltip: 'نسخ الخطأ',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 12),

            // زر تحديث
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _isLoading
                    ? null
                    : () => ref.invalidate(ap.devicesListProvider),
                icon: const Icon(Icons.refresh),
                label: const Text('تحديث قائمة الأجهزة'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== قسم إدارة البيانات ====================
  Widget _buildDataManagementSection(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.data_usage, color: Colors.indigo, size: 24),
                SizedBox(width: 8),
                Text(
                  'إدارة البيانات',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const Divider(height: 24),
            _buildDataActionCard(
              icon: Icons.backup,
              color: Colors.purple,
              title: 'نسخة احتياطية شاملة من السحابة',
              subtitle: 'سحب كل الجداول والفهارس من Appwrite Cloud',
              details: const [
                'يشمل جميع الجداول والفهارس والبيانات',
                'يتم حفظ النسخة في ملف JSON قابل للمشاركة',
                'قد يستغرق وقتاً حسب حجم البيانات',
              ],
              actionLabel: 'إنشاء النسخة',
              onPressed: _exportFullCloudBackup,
            ),
            const SizedBox(height: 12),
            _buildDataActionCard(
              icon: Icons.grid_on,
              color: Colors.teal,
              title: 'تصدير قاعدة البيانات إلى Excel (XLSX)',
              subtitle:
                  'سحب جميع الجداول من Appwrite Cloud إلى ملف Excel واحد '
                  'على ذاكرة الهاتف',
              details: const [
                'ورقة لكل جدول بأسماء عربية + ورقة ملخص بالأعداد',
                'قراءة فقط من السحابة — لا تعدل أي بيانات',
                'يُستثنى الجداول التقنية (devices، sync_logs)',
                'يمكنك اختيار مكان الحفظ ثم مشاركة الملف',
              ],
              actionLabel: 'تصدير إلى Excel',
              onPressed: _exportDatabaseToXlsx,
            ),
            const SizedBox(height: 12),
            _buildDataActionCard(
              icon: Icons.table_view,
              color: Colors.deepPurple,
              title: 'تصدير جدول إلى CSV',
              subtitle:
                  'اختر جدولًا واحدًا من Appwrite Cloud واحفظه في الذاكرة الخارجية',
              details: const [
                'ملف CSV مستقل للجدول المختار، بترميز UTF-8 داعم للعربية',
                'يمكن اختيار مجلد الحفظ من نافذة النظام، مثل Downloads أو بطاقة SD',
                'يشمل الجداول التجارية؛ يستثني devices وsync_logs التقنية',
                'قراءة فقط من السحابة — لا تعدل أي بيانات',
              ],
              actionLabel: 'اختيار الجدول والتصدير',
              onPressed: _exportSelectedTableCsv,
            ),
            const SizedBox(height: 12),
            _buildDataActionCard(
              icon: Icons.cloud_upload,
              color: Colors.blue,
              title: 'رفع البيانات إلى Appwrite',
              subtitle:
                  'يرفع جميع سجلات الأعمال المحلية المتزامنة إلى Appwrite Cloud',
              details: const [
                'يشمل الحجوزات والضيوف والمخزون والرواتب والسجلات المرتبطة',
                'يستخدم معرّف السجل المحلي لتحديثه أو إنشائه دون تكرار',
                'يشمل علامات الحذف المنطقي ويعرض عدد الأخطاء إن وجدت',
                'قد يستغرق وقتاً حسب حجم البيانات',
              ],
              actionLabel: 'بدء الرفع',
              onPressed: _pushAllData,
            ),
            const SizedBox(height: 12),
            _buildDataActionCard(
              icon: Icons.cloud_download,
              color: Colors.green,
              title: 'سحب البيانات من Appwrite',
              subtitle: 'يحمّل البيانات من السحابة إلى الجهاز',
              details: const [
                'قد يستبدل بعض البيانات المحلية',
                'يتطلب اتصالاً مستقراً بالإنترنت',
                'يُنصح بأخذ نسخة احتياطية قبل السحب',
              ],
              actionLabel: 'بدء السحب',
              onPressed: _pullAllData,
            ),
            const SizedBox(height: 12),
            ListTile(
              leading: const Icon(Icons.restart_alt, color: Colors.orange),
              title: const Text('إعادة تعيين المزامنة'),
              subtitle: const Text('مسح حالة المزامنة والبدء من جديد'),
              trailing: const Icon(Icons.arrow_forward_ios, size: 16),
              onTap: _resetSync,
            ),
          ],
        ),
      ),
    );
  }

  // ==================== قسم الاختبارات ====================
  Widget _buildTestingSection(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.science, color: Colors.deepOrange, size: 24),
                SizedBox(width: 8),
                Text(
                  'الاختبارات والتشخيص',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const Divider(height: 24),
            _buildActionButton(
              label: 'اختبار الاتصال',
              icon: Icons.network_check,
              onPressed: _testConnection,
            ),
            const SizedBox(height: 8),
            _buildActionButton(
              label: 'اختبار المزامنة',
              icon: Icons.sync_problem,
              onPressed: _testSync,
            ),
            const SizedBox(height: 8),
            _buildActionButton(
              label: 'اختبار الذاكرة المؤقتة',
              icon: Icons.memory,
              onPressed: _testCache,
            ),
          ],
        ),
      ),
    );
  }

  // ==================== مكونات مساعدة ====================

  Widget _buildDataActionCard({
    required IconData icon,
    required Color color,
    required String title,
    required String subtitle,
    required List<String> details,
    required String actionLabel,
    required VoidCallback onPressed,
  }) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: color),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            style: TextStyle(
              color:
                  Theme.of(context).textTheme.bodyMedium?.color ??
                  Colors.black87,
            ),
          ),
          const SizedBox(height: 8),
          ...details.map(
            (detail) => Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                '• $detail',
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: _isLoading ? null : onPressed,
              icon: Icon(icon),
              label: Text(actionLabel),
              style: ElevatedButton.styleFrom(backgroundColor: color),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(fontSize: 14, color: Colors.grey)),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: const TextStyle(fontSize: 14),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSettingSwitch({
    required String title,
    required String subtitle,
    required bool value,
    required void Function(bool) onChanged,
  }) {
    return SwitchListTile(
      title: Text(title),
      subtitle: Text(subtitle, style: const TextStyle(fontSize: 12)),
      value: value,
      onChanged: onChanged,
    );
  }

  Widget _buildStatCard({
    required String title,
    required String value,
    required IconData icon,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        children: [
          Icon(icon, color: color, size: 24),
          const SizedBox(height: 4),
          Text(
            value,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
          Text(title, style: const TextStyle(fontSize: 10, color: Colors.grey)),
        ],
      ),
    );
  }

  Widget _buildActionButton({
    required String label,
    required IconData icon,
    required VoidCallback onPressed,
    Color? color,
  }) {
    return SizedBox(
      width: double.infinity,
      child: ElevatedButton.icon(
        onPressed: _isLoading ? null : onPressed,
        icon: Icon(icon),
        label: Text(label),
        style: color != null
            ? ElevatedButton.styleFrom(backgroundColor: color)
            : null,
      ),
    );
  }

  String _formatDateTime(String? isoString) {
    if (isoString == null) {
      return '---';
    }
    try {
      final dt = DateTime.parse(isoString);
      return DateFormat('yyyy-MM-dd HH:mm').format(dt);
    } catch (e) {
      return '---';
    }
  }

  // ==================== الأحداث ====================

  Future<void> _syncNow() async {
    setState(() => _isLoading = true);
    try {
      final syncManager = ref.read(ap.appwriteSyncManagerProvider);
      final result = await syncManager.sync();

      // ✅ إصلاح الحجوزات يتم فقط عبر Google Drive Backup — لا عبر Appwrite
      // if (result.isSuccess && result.recordsPulled > 0) {
      //   final fixService = RestoreFixService(DatabaseManager.instance);
      //   final fixReport = await fixService.runAutoFixAfterRestore();
      //   dlog(() => //     'Auto-fix after sync: ${fixReport.bookingsFixed} bookings fixed');
      // }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Expanded(
                  child: Text(
                    result.isSuccess
                        ? 'تمت المزامنة بنجاح'
                        : 'فشلت المزامنة: ${result.errorMessage}',
                  ),
                ),
                if (!result.isSuccess)
                  IconButton(
                    onPressed: () => _copyToClipboard(
                      'فشلت المزامنة: ${result.errorMessage}',
                    ),
                    icon: const Icon(Icons.copy, size: 16),
                    tooltip: 'نسخ الخطأ',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
              ],
            ),
            backgroundColor: result.isSuccess ? Colors.green : Colors.red,
          ),
        );
        ref.invalidate(ap.syncStatsProvider);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Expanded(
                  child: Text(
                    'خطأ: $e',
                    style: const TextStyle(color: Colors.red),
                  ),
                ),
                IconButton(
                  onPressed: () => _copyToClipboard('خطأ: $e'),
                  icon: const Icon(Icons.copy, size: 16),
                  tooltip: 'نسخ الخطأ',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
              ],
            ),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      _safeSetState(() => _isLoading = false);
    }
  }

  Future<void> _clearCache() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تأكيد'),
        content: const Text('هل تريد مسح جميع البيانات المؤقتة؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop<bool>(context, false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop<bool>(context, true),
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            child: const Text('مسح'),
          ),
        ],
      ),
    );

    if (confirmed ?? false) {
      ref.read(ap.appwriteCacheManagerProvider).clear();
      ref.invalidate(ap.cacheStatsProvider);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('تم مسح الذاكرة المؤقتة')));
      }
    }
  }

  Future<void> _clearLogs() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تأكيد'),
        content: const Text('هل تريد مسح جميع السجلات؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop<bool>(context, false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop<bool>(context, true),
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            child: const Text('مسح'),
          ),
        ],
      ),
    );

    if (confirmed ?? false) {
      ref.read(ap.appwriteLoggerProvider).clearLogs();
      ref.invalidate(ap.logStatsProvider);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('تم مسح السجلات')));
      }
    }
  }

  Future<void> _exportLogs() async {
    setState(() => _isLoading = true);
    try {
      final file = await ref.read(ap.appwriteLoggerProvider).exportLogs();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              file != null ? 'تم التصدير إلى: ${file.path}' : 'فشل التصدير',
            ),
            backgroundColor: file != null ? Colors.green : Colors.red,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Expanded(
                  child: Text(
                    'خطأ: $e',
                    style: const TextStyle(color: Colors.red),
                  ),
                ),
                IconButton(
                  onPressed: () => _copyToClipboard('خطأ: $e'),
                  icon: const Icon(Icons.copy, size: 16),
                  tooltip: 'نسخ الخطأ',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
              ],
            ),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      _safeSetState(() => _isLoading = false);
    }
  }

  // ==================== تصدير قاعدة البيانات إلى Excel ====================

  Future<void> _exportDatabaseToXlsx() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تصدير قاعدة البيانات إلى Excel'),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'سيتم سحب جميع الجداول التجارية من Appwrite Cloud وإنشاء ملف XLSX.',
            ),
            SizedBox(height: 8),
            Text('• ورقة لكل جدول بأسماء عربية + ورقة ملخص بالأعداد'),
            Text('• قراءة فقط — لن تُعدَّل أي بيانات'),
            Text('• قد يستغرق وقتاً حسب حجم البيانات'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop<bool>(context, false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop<bool>(context, true),
            child: const Text('تصدير'),
          ),
        ],
      ),
    );

    if (confirmed != true) {
      return;
    }

    final suggestedName =
        'marina_appwrite_export_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}.xlsx';
    final chosenPath = await FilePicker.platform.saveFile(
      dialogTitle: 'اختر مكان حفظ ملف Excel',
      fileName: suggestedName,
    );
    if (chosenPath == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تم إلغاء اختيار مسار الحفظ')),
        );
      }
      return;
    }

    setState(() => _isLoading = true);
    final navigator = Navigator.of(context, rootNavigator: true);
    final progress = ValueNotifier<XlsxExportProgress>(
      const XlsxExportProgress(0, 1, 'تحضير التصدير...'),
    );

    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: const Text('جاري التصدير إلى Excel...'),
          content: ValueListenableBuilder<XlsxExportProgress>(
            valueListenable: progress,
            builder: (context, p, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LinearProgressIndicator(value: p.fraction),
                const SizedBox(height: 12),
                Text('${p.done} / ${p.total} — ${p.currentLabel}'),
              ],
            ),
          ),
        ),
      ),
    );

    try {
      final service = AppwriteXlsxExportService(
        fetcher: AppwriteXlsxExportService.fetcherOf(
          ref.read(ap.appwriteServiceProvider),
        ),
      );
      final result = await service.export(
        targetPath: chosenPath,
        onProgress: (p) => progress.value = p,
      );
      navigator.pop(); // إغلاق حوار التقدم
      progress.dispose();
      if (!mounted) {
        return;
      }

      final sortedCounts = result.counts.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));

      unawaited(
        showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('تم تصدير قاعدة البيانات'),
            content: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('المسار: ${result.file.path}'),
                  const SizedBox(height: 12),
                  Text('إجمالي السجلات: ${result.totalRecords}'),
                  const SizedBox(height: 8),
                  const Text('تفاصيل الجداول:'),
                  const SizedBox(height: 6),
                  ...sortedCounts.map((e) => Text('• ${e.key}: ${e.value}')),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('إغلاق'),
              ),
              TextButton(
                onPressed: () async {
                  Navigator.pop(context);
                  await Share.shareXFiles([XFile(result.file.path)]);
                },
                child: const Text('مشاركة'),
              ),
            ],
          ),
        ),
      );
    } catch (e) {
      navigator.pop(); // إغلاق حوار التقدم
      progress.dispose();
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('فشل تصدير قاعدة البيانات: $e'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      _safeSetState(() => _isLoading = false);
    }
  }

  Future<void> _exportSelectedTableCsv() async {
    var selectedCollectionId = 'bookings';
    final collectionId = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('اختر الجدول للتصدير'),
          content: SizedBox(
            width: 420,
            height: 380,
            // RadioGroup يدير groupValue/onChanged لكل الراديات الفرعية
            // (بديل groupValue/onChanged المُهمَلة على RadioListTile منذ 3.32).
            child: RadioGroup<String>(
              groupValue: selectedCollectionId,
              onChanged: (value) {
                if (value != null) {
                  setDialogState(() => selectedCollectionId = value);
                }
              },
              child: ListView(
                children: [
                  const Padding(
                    padding: EdgeInsets.only(bottom: 8),
                    child: Text(
                      'اختر جدولًا واحدًا. سيُحفظ كملف CSV مستقل ويمكنك تكرار العملية لجداول أخرى.',
                    ),
                  ),
                  ...kExportableCollections.entries.map(
                    (entry) => RadioListTile<String>(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: entry.key,
                      title: Text(entry.value),
                      subtitle: Text(entry.key),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, selectedCollectionId),
              child: const Text('متابعة'),
            ),
          ],
        ),
      ),
    );
    if (collectionId == null || !mounted) return;

    final label = kExportableCollections[collectionId]!;
    final suggestedName =
        'marina_${collectionId}_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now())}.csv';
    final chosenPath = await FilePicker.platform.saveFile(
      dialogTitle: 'اختر مكان حفظ CSV — $label',
      fileName: suggestedName,
      type: FileType.custom,
      allowedExtensions: const ['csv'],
    );
    if (chosenPath == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تم إلغاء اختيار مسار الحفظ')),
        );
      }
      return;
    }
    if (!mounted) return;
    final targetPath = chosenPath.toLowerCase().endsWith('.csv')
        ? chosenPath
        : '$chosenPath.csv';

    setState(() => _isLoading = true);
    final navigator = Navigator.of(context, rootNavigator: true);
    var progressDialogOpen = true;
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          title: const Text('جاري تصدير CSV'),
          content: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 14),
              Flexible(child: Text('جاري سحب جدول $label من Appwrite...')),
            ],
          ),
        ),
      ),
    );

    try {
      final service = AppwriteCsvExportService(
        fetcher: AppwriteCsvExportService.fetcherOf(
          ref.read(ap.appwriteServiceProvider),
        ),
      );
      final result = await service.exportCollection(
        collectionId: collectionId,
        targetPath: targetPath,
      );
      navigator.pop();
      progressDialogOpen = false;
      if (!mounted) return;

      final share = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('تم تصدير الجدول'),
          content: Text(
            'الجدول: ${result.collectionLabel}\n'
            'عدد السجلات: ${result.recordCount}\n'
            'المسار: ${result.file.path}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('إغلاق'),
            ),
            FilledButton.icon(
              onPressed: () => Navigator.pop(dialogContext, true),
              icon: const Icon(Icons.share),
              label: const Text('مشاركة'),
            ),
          ],
        ),
      );
      if (share == true) {
        try {
          await Share.shareXFiles([
            XFile(result.file.path),
          ], text: 'تصدير CSV — ${result.collectionLabel}');
        } catch (error) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('تم حفظ الملف، لكن تعذرت مشاركته: $error'),
              ),
            );
          }
        }
      }
    } catch (error) {
      if (progressDialogOpen) navigator.pop();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('فشل تصدير جدول $label إلى CSV: $error'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      _safeSetState(() => _isLoading = false);
    }
  }

  Future<void> _exportFullCloudBackup() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('نسخة احتياطية شاملة من Appwrite'),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('سيتم سحب كل الجداول والفهارس والبيانات من Appwrite Cloud.'),
            SizedBox(height: 8),
            Text('• سيتم إنشاء ملف JSON قابل للمشاركة'),
            Text('• قد يستغرق وقتاً حسب حجم البيانات'),
            Text('• يُفضّل توفر اتصال مستقر بالإنترنت'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop<bool>(context, false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop<bool>(context, true),
            child: const Text('بدء النسخ'),
          ),
        ],
      ),
    );

    if (confirmed != true) {
      return;
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Row(
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                ),
              ),
              SizedBox(width: 12),
              Expanded(child: Text('جاري إنشاء النسخة الاحتياطية الشاملة...')),
            ],
          ),
          duration: Duration(minutes: 5),
        ),
      );
    }

    setState(() => _isLoading = true);
    try {
      final deviceId = ref.read(ap.appwriteSyncManagerProvider).currentDeviceId;
      final service = CloudflareBackupService(
        appwriteService: ref.read(ap.appwriteServiceProvider),
      );

      // ✅ اختيار المسار الذي يحدّده المستخدم لحفظ النسخة الاحتياطية
      final suggestedName =
          'appwrite_full_backup_${DateFormat('yyyyMMdd_HHmmss').format(DateTime.now().toUtc())}.json';
      final chosenPath = await FilePicker.platform.saveFile(
        dialogTitle: 'اختر مكان حفظ النسخة الاحتياطية',
        fileName: suggestedName,
      );
      if (chosenPath == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).hideCurrentSnackBar();
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('تم إلغاء اختيار مسار الحفظ')),
          );
        }
        return;
      }

      final result = await service.exportBackup(
        deviceId: deviceId,
        includeSchema: true,
        targetPath: chosenPath,
      );

      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).hideCurrentSnackBar();

      final sortedCounts = result.counts.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));

      unawaited(
        showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('تم إنشاء النسخة الاحتياطية'),
            content: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('المسار: ${result.file.path}'),
                  const SizedBox(height: 12),
                  Text('إجمالي السجلات: ${result.totalRecords}'),
                  const SizedBox(height: 8),
                  const Text('تفاصيل الجداول:'),
                  const SizedBox(height: 6),
                  ...sortedCounts.map((e) => Text('• ${e.key}: ${e.value}')),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('إغلاق'),
              ),
              TextButton(
                onPressed: () async {
                  Navigator.pop(context);
                  await Share.shareXFiles([XFile(result.file.path)]);
                },
                child: const Text('مشاركة'),
              ),
            ],
          ),
        ),
      );
    } catch (e) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('فشل إنشاء النسخة الاحتياطية: $e'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      _safeSetState(() => _isLoading = false);
    }
  }

  Future<void> _pushAllData() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تأكيد الرفع'),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'سيتم إنشاء أو تحديث السجلات السحابية باستخدام بيانات هذا الجهاز المحلية.',
            ),
            SizedBox(height: 8),
            Text(
              '• يشمل السجلات المحذوفة منطقيًا والجداول المتزامنة مثل الضيوف والمخزون والرواتب',
            ),
            Text('• قد تستبدل النسخة المحلية بيانات السجل نفسه في السحابة'),
            Text('• قد يستغرق وقتاً حسب حجم البيانات'),
            Text('• يُفضل توفر اتصال مستقر بالإنترنت'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop<bool>(context, false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop<bool>(context, true),
            child: const Text('بدء الرفع'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) {
      return;
    }

    _safeSetState(() => _isLoading = true);
    try {
      final manager = ref.read(ap.appwriteSyncManagerProvider);
      // ✅ مسار Cloudflare: pushAllLocalData يعيد عدد السجلات المرسلة
      // عبر outbox (لا خريطة إحصاءات — انظر تحذير التضليل في المدير).
      final pushedCount = await manager.pushAllLocalData();
      if (mounted) {
        ref.invalidate(ap.syncStatsProvider);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'اكتمل الرفع: أُرسل $pushedCount سجل إلى Cloudflare',
            ),
            backgroundColor: Colors.green,
            duration: const Duration(seconds: 6),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Expanded(child: Text('فشل الرفع: $e')),
                IconButton(
                  onPressed: () => _copyToClipboard('فشل الرفع: $e'),
                  icon: const Icon(Icons.copy, size: 16),
                  tooltip: 'نسخ الخطأ',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
              ],
            ),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      _safeSetState(() => _isLoading = false);
    }
  }

  Future<void> _pullAllData() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تأكيد السحب'),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('سيتم تحميل البيانات من السحابة إلى الجهاز.'),
            SizedBox(height: 8),
            Text('• قد يتم استبدال بعض البيانات المحلية'),
            Text('• يُنصح بأخذ نسخة احتياطية قبل السحب'),
            Text('• قد يستغرق وقتاً حسب حجم البيانات'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop<bool>(context, false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop<bool>(context, true),
            child: const Text('بدء السحب'),
          ),
        ],
      ),
    );

    if (confirmed != true) {
      return;
    }

    setState(() => _isLoading = true);
    try {
      final manager = ref.read(ap.appwriteSyncManagerProvider);
      final pulledChanges = await manager.pullAllRemoteData();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              pulledChanges
                  ? 'تم سحب التغييرات من السحابة بنجاح'
                  : 'اكتمل الفحص دون تغييرات مطبقة؛ قد لا توجد تغييرات جديدة أو توجد تغييرات محلية غير مرفوعة',
            ),
            backgroundColor: pulledChanges ? Colors.green : Colors.orange,
          ),
        );
        ref.invalidate(ap.syncStatsProvider);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Row(
              children: [
                Expanded(child: Text('فشل السحب: $e')),
                IconButton(
                  onPressed: () => _copyToClipboard('فشل السحب: $e'),
                  icon: const Icon(Icons.copy, size: 16),
                  tooltip: 'نسخ الخطأ',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
              ],
            ),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      _safeSetState(() => _isLoading = false);
    }
  }

  Future<void> _resetSync() async {
    if (_isLoading) {
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تأكيد'),
        content: const Text('هل تريد إعادة تعيين حالة المزامنة؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop<bool>(context, false),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop<bool>(context, true),
            style: ElevatedButton.styleFrom(backgroundColor: Colors.orange),
            child: const Text('إعادة تعيين'),
          ),
        ],
      ),
    );

    if (confirmed != true) {
      return;
    }

    setState(() => _isLoading = true);
    try {
      await ref.read(ap.appwriteSyncManagerProvider).resetSyncState();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('تم إعادة تعيين مؤشر المزامنة المحلي فقط'),
            backgroundColor: Colors.green,
          ),
        );
        ref.invalidate(ap.syncStatsProvider);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('فشل إعادة تعيين المزامنة: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      _safeSetState(() => _isLoading = false);
    }
  }

  Future<void> _testConnection() async {
    await _checkConnection();
  }

  Future<void> _testSync() async {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('اختبار المزامنة...')));
    }
    await _syncNow();
  }

  Future<void> _testCache() async {
    final stats = ref.read(ap.cacheStatsProvider);
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('نتائج اختبار الذاكرة المؤقتة'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('إجمالي العناصر: ${stats.totalEntries}'),
              Text('العناصر الصالحة: ${stats.validEntries}'),
              Text('العناصر منتهية: ${stats.expiredEntries}'),
              Text('الحجم المستخدم: ${stats.totalSizeMB} MB'),
              Text(
                'نسبة الاستخدام: ${stats.usagePercentage.toStringAsFixed(1)}%',
              ),
              Text(
                'معدل الإصابة: ${(stats.hitRate * 100).toStringAsFixed(1)}%',
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('إغلاق'),
            ),
          ],
        ),
      ),
    );
  }
}
