// ignore_for_file: use_build_context_synchronously
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/repository_providers.dart';
import '../../services/conflict_manager.dart';
import '../../services/daos/outbox_dao.dart';
import '../../services/local_db.dart' show OutboxData;
import '../../utils/debug_log.dart';
import '../../utils/performance_monitor.dart';
import '../../utils/root_save_notifications.dart';

/// شاشة مراقبة التعارضات — تعرض التعارضات المعلقة وتسمح بحلها
class SyncConflictsScreen extends ConsumerStatefulWidget {
  const SyncConflictsScreen({super.key});

  @override
  ConsumerState<SyncConflictsScreen> createState() =>
      _SyncConflictsScreenState();
}

class _SyncConflictsScreenState extends ConsumerState<SyncConflictsScreen> {
  late final ConflictManager _conflictManager;
  late final OutboxDao _outboxDao;

  /// صفوف dead-letter الجاري إحياؤها — منع النقر المزدوج.
  final Set<int> _revivingIds = <int>{};

  @override
  void initState() {
    super.initState();
    _conflictManager = ConflictManager(ref.read(databaseProvider));
    _outboxDao = OutboxDao(ref.read(databaseProvider));
    unawaited(_conflictManager.loadPendingConflicts());
  }

  /// إحياء صف dead-letter واحد بعد تأكيد صريح: يعود pending
  /// بختم actor جلسة المُحيي الحالية (reviveFromDead) فيُرفع
  /// تلقائياً عند توفر الاتصال، ويبقى معلّقاً أوفلاين بلا فقد.
  /// هذا هو طريق إعادة المحاولة الموعود لعملية دُفنت
  /// بـpermission_revoked بعد إعادة منح الصلاحية.
  Future<void> _reviveDead(OutboxData row) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('إعادة محاولة عملية مدفونة'),
        content: Text(
          'ستعود عملية ${row.entity} إلى قائمة الرفع وتُنسب '
          'لجلستك الحالية، وتُرفع تلقائياً عند توفر الاتصال. '
          'إن لم تُعد صلاحية المنفّذ الأصلي بعد، أعد منحها أولاً '
          'وإلا رُفضت العملية مجدداً.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('إعادة المحاولة'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _reviveDeadRows([row]);
  }

  Future<void> _reviveAllDead(List<OutboxData> rows) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('إعادة محاولة كل العمليات المدفونة'),
        content: Text(
          'ستعود ${rows.length} عملية إلى قائمة الرفع وتُنسب '
          'لجلستك الحالية، وتُرفع تلقائياً عند توفر الاتصال.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('إعادة الكل'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _reviveDeadRows(rows);
  }

  Future<void> _reviveDeadRows(List<OutboxData> rows) async {
    final fresh = rows.where((r) => !_revivingIds.contains(r.id)).toList();
    if (fresh.isEmpty) return;
    setState(() => _revivingIds.addAll(fresh.map((r) => r.id)));
    var revived = 0;
    try {
      for (final row in fresh) {
        if (await _outboxDao.reviveFromDead(row.id)) revived++;
      }
      RootSaveNotifications.instance.showMessage(
        scope: 'dead_letter_revive',
        message: revived == 0
            ? 'لم تُحيَ أي عملية — ربما عولجت سلفاً'
            : 'أُعيدت $revived عملية إلى قائمة الرفع وستُرفع '
                  'تلقائياً عند توفر الاتصال',
        backgroundColor: revived == 0 ? Colors.orange : Colors.green,
      );
    } catch (e) {
      dlog(() => '❌ reviveFromDead failed: $e');
      RootSaveNotifications.instance.showMessage(
        scope: 'dead_letter_revive',
        message: 'تعذّرت إعادة المحاولة — العملية ما تزال محفوظة، حاول مجدداً',
        backgroundColor: Colors.red,
      );
    } finally {
      if (mounted) {
        setState(() => _revivingIds.removeAll(fresh.map((r) => r.id)));
      }
    }
  }

  /// قسم العمليات المدفونة (dead-letter) أعلى الشاشة: مرئية
  /// بعددها وسبب دفنها، ولكلٍّ زر إعادة محاولة — بلا هذا القسم
  /// لم يكن للمستخدم أي طريق لإحيائها رغم وعد رسالة الرفض.
  Widget _buildDeadLetterSection() {
    return StreamBuilder<List<OutboxData>>(
      stream: _outboxDao.watchDead(),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          dlog(() => '❌ dead-letter stream error: ${snapshot.error}');
          return const ListTile(
            leading: Icon(Icons.error_outline, color: Colors.red),
            title: Text('تعذّر تحميل العمليات المدفونة'),
          );
        }
        final dead = snapshot.data ?? const <OutboxData>[];
        if (dead.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              leading: const Icon(Icons.mark_email_unread, color: Colors.red),
              title: Text(
                'عمليات مدفونة بانتظار المراجعة (${dead.length})',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              subtitle: const Text(
                'رُفض رفعها نهائياً (كَسحب صلاحية المنفّذ). '
                'بعد إصلاح السبب أعد محاولتها فتُنسب لجلستك الحالية.',
              ),
              trailing: dead.length > 1
                  ? TextButton(
                      onPressed: _revivingIds.isEmpty
                          ? () => _reviveAllDead(dead)
                          : null,
                      child: const Text('إعادة الكل'),
                    )
                  : null,
            ),
            for (final row in dead)
              Card(
                margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: ListTile(
                  title: Text(
                    '${row.entity} — ${row.op} — '
                    '${row.localUuid.length > 8 ? row.localUuid.substring(0, 8) : row.localUuid}...',
                    style: const TextStyle(fontSize: 14),
                  ),
                  subtitle: Text(
                    [
                      if (row.lastError != null && row.lastError!.isNotEmpty)
                        row.lastError!,
                      'المحاولات: ${row.attempts}',
                    ].join('\n'),
                    style: const TextStyle(fontSize: 12),
                  ),
                  trailing: FilledButton.tonalIcon(
                    onPressed: _revivingIds.contains(row.id)
                        ? null
                        : () => _reviveDead(row),
                    icon: const Icon(Icons.replay, size: 18),
                    label: const Text('إعادة المحاولة'),
                  ),
                ),
              ),
            const Divider(),
          ],
        );
      },
    );
  }

  @override
  void dispose() {
    _conflictManager.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PerformanceInspector(
      name: 'SyncConflictsScreen',
      child: Scaffold(
        appBar: AppBar(
          title: const Text('تعارضات المزامنة'),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'تحديث',
              onPressed: () => _conflictManager.loadPendingConflicts(),
            ),
            IconButton(
              icon: const Icon(Icons.auto_delete),
              tooltip: 'حذف التعارضات المحلولة',
              onPressed: () async {
                final deleted = await _conflictManager
                    .deleteResolvedConflicts();
                RootSaveNotifications.instance.showMessage(
                  scope: 'sync_conflicts_cleanup',
                  message: 'تم حذف $deleted تعارضاً محلولاً',
                );
              },
            ),
          ],
        ),
        body: Column(
          children: [
            // عمليات dead-letter أولاً: رفض دائم يحتاج فعلاً بشرياً
            // (إعادة منح ثم إعادة محاولة) قبل تعارضات الدمج.
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 360),
              child: SingleChildScrollView(child: _buildDeadLetterSection()),
            ),
            Expanded(
              child: RepaintBoundary(
                child: StreamBuilder<List<PendingConflict>>(
                  stream: _conflictManager.conflictsStream,
                  builder: (context, snapshot) {
                    // ✅ معالجة حالة الخطأ — بدونها يظهر للمستخدم قائمة فارغة (كأنه لا توجد
                    // تعارضات) حتى لو انفجر الـ stream، وهو مضلِّل.
                    if (snapshot.hasError) {
                      // 🔒 نسجّل التفاصيل التقنية في debugPrint فقط (للمطورين)، ولا نُظهرها
                      // للمستخدم — قد تحتوي على أسماء جداول/حقول داخلية أو رسائل Appwrite.
                      dlog(
                        () =>
                            '❌ sync_conflicts stream error: ${snapshot.error}',
                      );
                      return Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const Icon(
                                Icons.error_outline,
                                size: 64,
                                color: Colors.red,
                              ),
                              const SizedBox(height: 16),
                              const Text(
                                'حدث خطأ أثناء تحميل التعارضات',
                                style: TextStyle(
                                  fontSize: 18,
                                  color: Colors.grey,
                                ),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 8),
                              const Text(
                                'تحقّق من اتصال الشبكة وحاول مرة أخرى.',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.grey,
                                ),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 16),
                              ElevatedButton.icon(
                                onPressed: () =>
                                    _conflictManager.loadPendingConflicts(),
                                icon: const Icon(Icons.refresh),
                                label: const Text('إعادة المحاولة'),
                              ),
                            ],
                          ),
                        ),
                      );
                    }

                    // ✅ معالجة حالة التحميل — تمنع الشاشة البيضاء قبل وصول أول بيانات.
                    if (snapshot.connectionState == ConnectionState.waiting) {
                      return const Center(child: CircularProgressIndicator());
                    }

                    final conflicts = snapshot.data ?? [];

                    if (conflicts.isEmpty) {
                      return const Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.check_circle_outline,
                              size: 64,
                              color: Colors.green,
                            ),
                            SizedBox(height: 16),
                            Text(
                              'لا توجد تعارضات معلقة',
                              style: TextStyle(
                                fontSize: 18,
                                color: Colors.grey,
                              ),
                            ),
                            SizedBox(height: 8),
                            Text(
                              'جميع التعارضات تم حلها تلقائياً',
                              style: TextStyle(
                                fontSize: 14,
                                color: Colors.grey,
                              ),
                            ),
                          ],
                        ),
                      );
                    }

                    return RefreshIndicator(
                      onRefresh: () => _conflictManager.loadPendingConflicts(),
                      child: ListView.builder(
                        itemCount: conflicts.length,
                        itemBuilder: (context, index) {
                          final conflict = conflicts[index];
                          return Card(
                            margin: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            child: ExpansionTile(
                              title: Text(
                                '${conflict.table} — ${conflict.uuid.substring(0, 8)}...',
                                style: const TextStyle(fontSize: 14),
                              ),
                              subtitle: Text(
                                '${conflict.resolution != null ? "محلول" : "معلق"} — ${_formatDate(conflict.detectedAt)}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Colors.grey,
                                ),
                              ),
                              children: [
                                Padding(
                                  padding: const EdgeInsets.all(12),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        'البيانات المحلية:',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        conflict.localData.toString(),
                                        style: const TextStyle(fontSize: 12),
                                      ),
                                      const Divider(),
                                      const Text(
                                        'البيانات البعيدة:',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        conflict.remoteData.toString(),
                                        style: const TextStyle(fontSize: 12),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    );
                  },
                ),
              ), // RepaintBoundary
            ),
          ],
        ),
      ),
    );
  }

  String _formatDate(DateTime dt) {
    return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
  }
}
