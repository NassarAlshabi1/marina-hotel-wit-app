// ignore_for_file: use_build_context_synchronously
import 'dart:convert';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/repository_providers.dart';
import '../../services/local_db.dart';
import '../../services/sync_conflict_resolver.dart';
import '../../utils/performance_monitor.dart';

/// مراجعة التعارضات المتزامنة واعتماد نسخة محلية أو سحابية صراحةً.
class SyncConflictsScreen extends ConsumerStatefulWidget {
  const SyncConflictsScreen({super.key});

  @override
  ConsumerState<SyncConflictsScreen> createState() =>
      _SyncConflictsScreenState();
}

class _SyncConflictsScreenState extends ConsumerState<SyncConflictsScreen> {
  late final SyncConflictResolver _resolver;
  late Future<List<SyncConflictRow>> _pendingConflicts;
  final Set<int> _resolvingIds = <int>{};

  @override
  void initState() {
    super.initState();
    _resolver = SyncConflictResolver(ref.read(databaseProvider));
    _pendingConflicts = _resolver.getPendingConflicts();
  }

  Future<void> _reload() async {
    final request = _resolver.getPendingConflicts();
    if (mounted) setState(() => _pendingConflicts = request);
    try {
      await request;
    } catch (_) {
      // FutureBuilder renders the query error state without losing the screen.
    }
  }

  Future<void> _resolve(
    SyncConflictRow conflict, {
    required bool useRemote,
  }) async {
    final choice = useRemote ? 'نسخة السحابة' : 'النسخة المحلية';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('اعتماد $choice؟'),
        content: Text(
          useRemote
              ? 'سيتم تطبيق بيانات السحابة محلياً وتعليم عمليات Outbox المحلية لهذا السجل بأنها مستبدلة بالسحابة، لمنع إعادة رفعها فوق النسخة المختارة.'
              : 'ستبقى البيانات المحلية كما هي، وستُعاد عمليات Outbox المعلقة إلى طابور المزامنة.'
                    ' قد يؤدي اعتماد المحلي إلى الكتابة فوق نسخة السحابة.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('اعتماد الاختيار'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _resolvingIds.add(conflict.id));
    try {
      await _resolver.resolveManually(
        conflictId: conflict.id,
        useRemote: useRemote,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('تم اعتماد $choice وتحديث حالة المزامنة')),
      );
      await _reload();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('تعذر حل التعارض؛ لم تُعتمد أي نسخة. $error'),
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
      );
    } finally {
      if (mounted) setState(() => _resolvingIds.remove(conflict.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    return PerformanceInspector(
      name: 'SyncConflictsScreen',
      child: Scaffold(
        appBar: AppBar(
          title: const Text('معالجة تعارضات المزامنة'),
          actions: [
            IconButton(
              tooltip: 'تحديث القائمة',
              icon: const Icon(Icons.refresh),
              onPressed: () => unawaited(_reload()),
            ),
          ],
        ),
        body: FutureBuilder<List<SyncConflictRow>>(
          future: _pendingConflicts,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return _messageState(
                icon: Icons.error_outline,
                title: 'تعذر تحميل التعارضات',
                subtitle: 'حاول تحديث القائمة. لم يتم تغيير بيانات المزامنة.',
                action: TextButton.icon(
                  onPressed: () => unawaited(_reload()),
                  icon: const Icon(Icons.refresh),
                  label: const Text('إعادة المحاولة'),
                ),
              );
            }
            if (!snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            final conflicts = snapshot.data!;
            if (conflicts.isEmpty) {
              return _messageState(
                icon: Icons.check_circle_outline,
                title: 'لا توجد تعارضات تحتاج إلى قرار',
                subtitle: 'التغييرات الموقوفة للمراجعة ستظهر هنا.',
              );
            }
            return RefreshIndicator(
              onRefresh: _reload,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
                children: [
                  Card(
                    color: Theme.of(
                      context,
                    ).colorScheme.surfaceContainerHighest,
                    child: const Padding(
                      padding: EdgeInsets.all(14),
                      child: Text(
                        'راجع النسختين قبل الاختيار. اعتماد المحلي يعيد عمليات السجل إلى المزامنة؛ '
                        'واعتماد السحابة يطبق نسختها ويمنع رفع تغييرات السجل المحلية فوقها.',
                      ),
                    ),
                  ),
                  for (final conflict in conflicts) _conflictCard(conflict),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _conflictCard(SyncConflictRow conflict) {
    final busy = _resolvingIds.contains(conflict.id);
    final entity = _entityName(conflict.targetTable);
    final local = _decode(conflict.localPayload);
    final remote = _decode(conflict.remotePayload);
    return Card(
      clipBehavior: Clip.antiAlias,
      margin: const EdgeInsets.only(top: 10),
      child: ExpansionTile(
        leading: const Icon(Icons.compare_arrows, color: Colors.deepOrange),
        title: Text('$entity · ${_shortUuid(conflict.uuid)}'),
        subtitle: Text('سُجل في ${_formatDate(conflict.createdAt)}'),
        childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
        children: [
          _snapshotPanel('النسخة المحلية', local, Colors.blue),
          const SizedBox(height: 10),
          _snapshotPanel('نسخة السحابة', remote, Colors.teal),
          const SizedBox(height: 14),
          if (busy)
            const Padding(
              padding: EdgeInsets.all(12),
              child: CircularProgressIndicator(),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: () => _resolve(conflict, useRemote: false),
                  icon: const Icon(Icons.phone_android),
                  label: const Text('اعتماد المحلي وإعادة المزامنة'),
                ),
                FilledButton.tonalIcon(
                  onPressed: () => _resolve(conflict, useRemote: true),
                  icon: const Icon(Icons.cloud_download_outlined),
                  label: const Text('اعتماد نسخة السحابة'),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _snapshotPanel(String title, Map<String, dynamic> data, Color color) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.45)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(fontWeight: FontWeight.bold, color: color),
          ),
          const SizedBox(height: 8),
          SelectableText(
            const JsonEncoder.withIndent('  ').convert(data),
            textDirection: TextDirection.ltr,
            style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
          ),
        ],
      ),
    );
  }

  Map<String, dynamic> _decode(String json) {
    try {
      final value = jsonDecode(json);
      if (value is Map) return Map<String, dynamic>.from(value);
    } catch (_) {
      // Keep corrupt snapshots visible instead of silently hiding the conflict.
    }
    return <String, dynamic>{'تعذر تحليل البيانات': json};
  }

  Widget _messageState({
    required IconData icon,
    required String title,
    required String subtitle,
    Widget? action,
  }) => Center(
    child: Padding(
      padding: const EdgeInsets.all(28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 58, color: Colors.grey),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 18),
          ),
          const SizedBox(height: 8),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.grey),
          ),
          if (action != null) ...[const SizedBox(height: 12), action],
        ],
      ),
    ),
  );

  String _shortUuid(String uuid) =>
      uuid.length > 12 ? '${uuid.substring(0, 12)}…' : uuid;

  String _entityName(String entity) => switch (entity) {
    'bookings' => 'حجز',
    'rooms' => 'غرفة',
    'payments' => 'دفعة',
    'expenses' => 'مصروف',
    'debts' => 'دين',
    'employees' => 'موظف',
    'salary_cycles' => 'دورة راتب',
    'salary_payments' => 'دفعة راتب',
    'salary_withdrawals' => 'سلفة راتب',
    _ => entity,
  };

  String _formatDate(String value) {
    final parsed = DateTime.tryParse(value)?.toLocal();
    if (parsed == null) return value;
    final d = parsed;
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')} '
        '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }
}
