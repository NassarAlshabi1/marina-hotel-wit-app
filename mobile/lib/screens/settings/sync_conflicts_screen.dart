// ignore_for_file: use_build_context_synchronously
import 'dart:async';
import 'dart:convert';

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
  final Map<int, Future<Map<String, dynamic>?>> _syncMetadataCache = {};
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _resolver = SyncConflictResolver(ref.read(databaseProvider));
    _pendingConflicts = _resolver.getPendingConflicts();
    _searchController.addListener(_handleSearchChanged);
  }

  @override
  void dispose() {
    _searchController
      ..removeListener(_handleSearchChanged)
      ..dispose();
    super.dispose();
  }

  void _handleSearchChanged() {
    final query = _searchController.text.trim().toLowerCase();
    if (query == _searchQuery) return;
    setState(() => _searchQuery = query);
  }

  Future<void> _reload() async {
    final request = _resolver.getPendingConflicts();
    if (mounted) setState(() => _pendingConflicts = request);
    try {
      await request;
    } catch (_) {
      // FutureBuilder shows a retry state without discarding the page.
    }
  }

  Future<void> _resolve(
    SyncConflictRow conflict, {
    required bool useRemote,
  }) async {
    final choice = useRemote ? 'نسخة السحابة' : 'نسخة هذا الجهاز';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: Icon(useRemote ? Icons.cloud_done_outlined : Icons.phone_android),
        title: Text('الاحتفاظ بـ$choice؟'),
        content: Text(
          useRemote
              ? 'ستُطبّق بيانات السحابة على هذا الجهاز، وستُمنع التغييرات المحلية القديمة من استبدالها عند المزامنة.'
              : 'ستبقى بيانات هذا الجهاز، وستُعاد عملياته إلى طابور المزامنة وقد تستبدل نسخة السحابة.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('رجوع للمقارنة'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('تأكيد الاختيار'),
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
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text('تم الاحتفاظ بـ$choice وتحديث حالة المزامنة'),
          ),
        );
      await _reload();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            backgroundColor: Theme.of(context).colorScheme.error,
            content: Text('لم يُعتمد الاختيار. بقي التعارض دون تغيير. $error'),
            action: SnackBarAction(label: 'إعادة التحميل', onPressed: _reload),
          ),
        );
    } finally {
      if (mounted) setState(() => _resolvingIds.remove(conflict.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return PerformanceInspector(
      name: 'SyncConflictsScreen',
      child: Scaffold(
        appBar: AppBar(
          title: const Text('مراجعة التعارضات'),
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
                icon: Icons.cloud_off_outlined,
                title: 'تعذر تحميل التعارضات',
                subtitle:
                    'لم تتغير بيانات المزامنة. تحقق من الاتصال ثم أعد المحاولة.',
                action: FilledButton.tonalIcon(
                  onPressed: () => unawaited(_reload()),
                  icon: const Icon(Icons.refresh),
                  label: const Text('إعادة المحاولة'),
                ),
              );
            }
            if (!snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }

            final conflicts = [...snapshot.data!]
              ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
            if (conflicts.isEmpty) {
              return _messageState(
                icon: Icons.check_circle_outline,
                color: colors.primary,
                title: 'كل شيء متزامن',
                subtitle: 'لا توجد تغييرات متضاربة تنتظر قرارك الآن.',
              );
            }

            final visibleConflicts = conflicts.where(_matchesSearch).toList();
            return RefreshIndicator(
              onRefresh: _reload,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
                children: [
                  _summaryCard(conflicts.length, colors),
                  const SizedBox(height: 14),
                  TextField(
                    controller: _searchController,
                    textDirection: TextDirection.rtl,
                    decoration: InputDecoration(
                      hintText: 'ابحث بنوع السجل أو المعرّف',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _searchQuery.isEmpty
                          ? null
                          : IconButton(
                              tooltip: 'مسح البحث',
                              onPressed: _searchController.clear,
                              icon: const Icon(Icons.close),
                            ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                      filled: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (visibleConflicts.isEmpty)
                    _messageState(
                      icon: Icons.search_off,
                      title: 'لا توجد نتائج',
                      subtitle: 'جرّب البحث بنوع سجل آخر أو بمعرّف أقصر.',
                    )
                  else ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(
                        'الأحدث أولاً · ${visibleConflicts.length} من ${conflicts.length}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                    for (final conflict in visibleConflicts)
                      _conflictCard(conflict),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  bool _matchesSearch(SyncConflictRow conflict) {
    if (_searchQuery.isEmpty) return true;
    final query = _searchQuery;
    return _entityName(conflict.targetTable).toLowerCase().contains(query) ||
        conflict.targetTable.toLowerCase().contains(query) ||
        conflict.uuid.toLowerCase().contains(query) ||
        _shortUuid(conflict.uuid).toLowerCase().contains(query);
  }

  Widget _summaryCard(int count, ColorScheme colors) {
    return Card(
      color: colors.secondaryContainer,
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.compare_arrows, color: colors.onSecondaryContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '$count ${count == 1 ? 'تعارض بانتظار المراجعة' : 'تعارضات بانتظار المراجعة'}',
                    style: TextStyle(
                      color: colors.onSecondaryContainer,
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    'قارن الاختلافات واختر النسخة التي تريد الاحتفاظ بها. لن تتغير البيانات قبل تأكيدك.',
                    style: TextStyle(color: colors.onSecondaryContainer),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _conflictCard(SyncConflictRow conflict) {
    final local = _decode(conflict.localPayload);
    final remote = _decode(conflict.remotePayload);
    final differences = _differences(local, remote);
    final colors = Theme.of(context).colorScheme;
    final busy = _resolvingIds.contains(conflict.id);
    final title = _recordTitle(
      conflict.targetTable,
      conflict.uuid,
      local,
      remote,
    );

    return Card(
      clipBehavior: Clip.antiAlias,
      margin: const EdgeInsets.only(top: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 15, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(
                  backgroundColor: colors.tertiaryContainer,
                  foregroundColor: colors.onTertiaryContainer,
                  child: Icon(_entityIcon(conflict.targetTable)),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '${_entityName(conflict.targetTable)} · ${_formatDate(conflict.createdAt)}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                _statusChip(differences.length),
              ],
            ),
            const SizedBox(height: 16),
            _conflictReason(conflict),
            const SizedBox(height: 12),
            if (differences.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colors.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Text(
                  'لم تُكتشف حقول مختلفة قابلة للعرض. افتح التفاصيل التقنية للمراجعة.',
                  textAlign: TextAlign.start,
                ),
              )
            else ...[
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'الاختلافات',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                  Text(
                    '${differences.length} ${differences.length == 1 ? 'حقل' : 'حقول'}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              for (final entry in differences.take(8))
                _differenceRow(entry.key, entry.value.$1, entry.value.$2),
              if (differences.length > 8)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'وهناك ${differences.length - 8} حقول أخرى في التفاصيل التقنية.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ],
            const SizedBox(height: 8),
            _technicalDetails(local, remote, conflict.uuid),
            const Divider(height: 24),
            Text(
              'اختر النسخة التي تصبح المعتمدة لهذا السجل:',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
            ),
            const SizedBox(height: 10),
            if (busy)
              const _ResolvingIndicator()
            else
              LayoutBuilder(
                builder: (context, constraints) {
                  final compact = constraints.maxWidth < 380;
                  final localButton = OutlinedButton.icon(
                    onPressed: () => _resolve(conflict, useRemote: false),
                    icon: const Icon(Icons.phone_android),
                    label: const Text('نسخة هذا الجهاز'),
                  );
                  final cloudButton = FilledButton.icon(
                    onPressed: () => _resolve(conflict, useRemote: true),
                    icon: const Icon(Icons.cloud_download_outlined),
                    label: const Text('نسخة السحابة'),
                  );
                  if (compact) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        localButton,
                        const SizedBox(height: 8),
                        cloudButton,
                      ],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: localButton),
                      const SizedBox(width: 10),
                      Expanded(child: cloudButton),
                    ],
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _differenceRow(String key, dynamic localValue, dynamic remoteValue) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(top: 7),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _fieldLabel(key),
            style: Theme.of(
              context,
            ).textTheme.labelLarge?.copyWith(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 7),
          _valueLine('هذا الجهاز', localValue, colors.primary),
          const SizedBox(height: 4),
          _valueLine('السحابة', remoteValue, colors.tertiary),
        ],
      ),
    );
  }

  Widget _valueLine(String label, dynamic value, Color color) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 86,
          child: Text(label, style: TextStyle(color: color, fontSize: 12)),
        ),
        Expanded(
          child: SelectableText(
            _displayValue(value),
            textDirection: _textDirection(value),
            style: const TextStyle(fontSize: 13),
          ),
        ),
      ],
    );
  }

  Widget _conflictReason(SyncConflictRow conflict) {
    final metadata = _syncMetadataCache.putIfAbsent(
      conflict.logId,
      () => _readSyncMetadata(conflict.logId),
    );
    final colors = Theme.of(context).colorScheme;
    return FutureBuilder<Map<String, dynamic>?>(
      future: metadata,
      builder: (context, snapshot) {
        final details = snapshot.data;
        final type = details?['type']?.toString();
        final String explanation = switch (type) {
          'vector_clock_concurrent_legacy' =>
            'سُجّلت تعديلات متزامنة على هذا السجل في الجهاز وAppwrite قبل اكتمال تبادلها. سجل المزامنة يشير إلى تعارض Vector Clock؛ لذلك يلزم اختيار النسخة المعتمدة يدوياً.',
          'remote_version_newer' =>
            'اكتشف النظام أن إصدار Appwrite أحدث من الإصدار المحلي عند المزامنة. راجع الاختلافات قبل اختيار النسخة التي تريد الاحتفاظ بها.',
          _ =>
            'اكتشف النظام اختلافاً بين النسخة المحلية ونسخة السحابة أثناء المزامنة. لا يسجل هذا التعارض سبباً أدق؛ قارن الحقول أدناه واختر النسخة المعتمدة.',
        };
        return Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: colors.tertiaryContainer.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.info_outline,
                size: 20,
                color: colors.onTertiaryContainer,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'سبب التعارض',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: colors.onTertiaryContainer,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      snapshot.connectionState == ConnectionState.waiting
                          ? 'جارٍ قراءة تفاصيل تسجيل المزامنة…'
                          : explanation,
                      style: TextStyle(color: colors.onTertiaryContainer),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<Map<String, dynamic>?> _readSyncMetadata(int logId) async {
    try {
      final db = ref.read(databaseProvider);
      final row = await (db.select(
        db.syncLog,
      )..where((entry) => entry.id.equals(logId))).getSingleOrNull();
      if (row == null || row.metadata.isEmpty) return null;
      final value = jsonDecode(row.metadata);
      if (value is Map) return Map<String, dynamic>.from(value);
    } catch (_) {
      // The general explanation remains useful when old logs lack metadata.
    }
    return null;
  }

  Widget _technicalDetails(
    Map<String, dynamic> local,
    Map<String, dynamic> remote,
    String uuid,
  ) {
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 8),
      leading: const Icon(Icons.data_object, size: 20),
      title: const Text('تفاصيل تقنية', style: TextStyle(fontSize: 14)),
      subtitle: const Text('المعرّف والبيانات الكاملة للنسختين'),
      children: [
        _technicalPayload('نسخة هذا الجهاز', local, Colors.blue),
        const SizedBox(height: 8),
        _technicalPayload('نسخة السحابة', remote, Colors.teal),
        const SizedBox(height: 8),
        SelectableText(
          'UUID: $uuid',
          textDirection: TextDirection.ltr,
          style: Theme.of(
            context,
          ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
        ),
      ],
    );
  }

  Widget _technicalPayload(
    String label,
    Map<String, dynamic> data,
    Color color,
  ) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.35)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(color: color, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 6),
          SelectableText(
            const JsonEncoder.withIndent('  ').convert(data),
            textDirection: TextDirection.ltr,
            style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
          ),
        ],
      ),
    );
  }

  Widget _statusChip(int differenceCount) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: colors.errorContainer,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        differenceCount == 0 ? 'مراجعة' : '$differenceCount اختلاف',
        style: TextStyle(
          color: colors.onErrorContainer,
          fontSize: 11,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  List<MapEntry<String, (dynamic, dynamic)>> _differences(
    Map<String, dynamic> local,
    Map<String, dynamic> remote,
  ) {
    final keys = {...local.keys, ...remote.keys}.toList()..sort();
    return [
      for (final key in keys)
        if (!_valuesEqual(local[key], remote[key]))
          MapEntry(key, (local[key], remote[key])),
    ];
  }

  bool _valuesEqual(dynamic a, dynamic b) => jsonEncode(a) == jsonEncode(b);

  Map<String, dynamic> _decode(String json) {
    try {
      final value = jsonDecode(json);
      if (value is Map) return Map<String, dynamic>.from(value);
    } catch (_) {
      // Keep malformed snapshots available in the technical details.
    }
    return <String, dynamic>{'تعذر تحليل البيانات': json};
  }

  Widget _messageState({
    required IconData icon,
    required String title,
    required String subtitle,
    Color? color,
    Widget? action,
  }) => Center(
    child: SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.all(28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 58, color: color ?? Colors.grey),
          const SizedBox(height: 14),
          Text(
            title,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 8),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          if (action != null) ...[const SizedBox(height: 16), action],
        ],
      ),
    ),
  );

  String _recordTitle(
    String entity,
    String conflictUuid,
    Map<String, dynamic> local,
    Map<String, dynamic> remote,
  ) {
    for (final key in const [
      'name',
      'guest_name',
      'guestName',
      'room_number',
      'roomNumber',
      'number',
      'title',
    ]) {
      final value = local[key] ?? remote[key];
      if (value != null && value.toString().trim().isNotEmpty) {
        return '${_entityName(entity)} · ${_displayValue(value)}';
      }
    }
    return '${_entityName(entity)} · ${_shortUuid(conflictUuid)}';
  }

  String _shortUuid(String uuid) => uuid.length > 14
      ? '${uuid.substring(0, 10)}…${uuid.substring(uuid.length - 3)}'
      : uuid;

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

  IconData _entityIcon(String entity) => switch (entity) {
    'bookings' => Icons.hotel_outlined,
    'rooms' => Icons.meeting_room_outlined,
    'payments' || 'salary_payments' => Icons.payments_outlined,
    'expenses' => Icons.receipt_long_outlined,
    'debts' => Icons.account_balance_wallet_outlined,
    'employees' => Icons.badge_outlined,
    _ => Icons.sync_problem_outlined,
  };

  String _fieldLabel(String field) => switch (field) {
    'uuid' || 'id' => 'المعرّف',
    'name' => 'الاسم',
    'guest_name' || 'guestName' => 'اسم النزيل',
    'room_number' || 'roomNumber' || 'room_id' || 'roomId' => 'الغرفة',
    'status' => 'الحالة',
    'amount' => 'المبلغ',
    'total' => 'الإجمالي',
    'paid' || 'paid_amount' || 'paidAmount' => 'المدفوع',
    'remaining' || 'remaining_amount' || 'remainingAmount' => 'المتبقي',
    'check_in' || 'checkIn' || 'check_in_date' => 'تاريخ الدخول',
    'check_out' || 'checkOut' || 'check_out_date' => 'تاريخ المغادرة',
    'created_at' || 'createdAt' => 'تاريخ الإنشاء',
    'updated_at' || 'updatedAt' || 'lastModified' => 'آخر تعديل',
    'notes' || 'note' => 'ملاحظات',
    'phone' || 'phone_number' => 'رقم الهاتف',
    'is_active' || 'isActive' => 'نشط',
    _ => _humanizeKey(field),
  };

  String _humanizeKey(String value) => value
      .replaceAllMapped(RegExp(r'([a-z])([A-Z])'), (m) => '${m[1]} ${m[2]}')
      .replaceAll('_', ' ');

  String _displayValue(dynamic value) {
    if (value == null) return 'غير محدد';
    if (value is bool) return value ? 'نعم' : 'لا';
    if (value is Map || value is List) return jsonEncode(value);
    final text = value.toString();
    return text.isEmpty ? 'فارغ' : text;
  }

  TextDirection _textDirection(dynamic value) {
    if (value is num || value is bool) return TextDirection.ltr;
    if (value is String && RegExp(r'^[\d+\-()./ :]+$').hasMatch(value)) {
      return TextDirection.ltr;
    }
    return TextDirection.rtl;
  }

  String _formatDate(String value) {
    final parsed = DateTime.tryParse(value)?.toLocal();
    if (parsed == null) return value;
    return '${parsed.year}-${parsed.month.toString().padLeft(2, '0')}-${parsed.day.toString().padLeft(2, '0')} '
        '${parsed.hour.toString().padLeft(2, '0')}:${parsed.minute.toString().padLeft(2, '0')}';
  }
}

class _ResolvingIndicator extends StatelessWidget {
  const _ResolvingIndicator();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          SizedBox(width: 10),
          Text('جارٍ تطبيق اختيارك…'),
        ],
      ),
    );
  }
}
