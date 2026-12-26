import 'dart:async';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../providers/repository_providers.dart';
import '../../../../services/cloudflare_config.dart';
import '../../../../services/cloudflare_d1_push_mirror.dart';
import '../../../../services/cloudflare_d1_service.dart';
import '../../../../services/cloudflare_sync_manager.dart';
import '../../../../services/daos/outbox_dao.dart';
import '../../../../widgets/cloudflare_auto_connection_card.dart';

const Set<String> kAppwriteSyncedTables = <String>{
  'rooms',
  'bookings',
  'booking_nights',
  'booking_notes',
  'booking_price_adjustments',
  'payments',
  'payment_voids',
  'price_adjustments',
  'expenses',
  'debts',
  'employees',
  'guest_infos',
  'cash_transactions',
  'shift_notes',
  'blacklist',
  'salary_cycles',
  'salary_payments',
  'salary_withdrawals',
  'salary_carry_over_logs',
  'audit_logs',
  'inventory_items',
  'inventory_transactions',
};

/// blacklist جدول Drift مستقل (منذ migration 72) — يُرفع إلى D1 كجدول مستقل.
/// app_users لا يُرفع إلى D1 — متزامن عبر Appwrite مباشرة (outbox → app_users collection).
const Set<String> kD1SyntheticTables = <String>{};

const String kShiftNotesD1ExclusionWhere =
    "(created_by IS NULL OR created_by <> 'blacklist')";

/// تبويب رفع بيانات جداول المزامنة (المطابقة لمجموعات Appwrite Cloud)
/// إلى Cloudflare D1.
///
/// ✅ (2026-09-28 — قرار RU3) الرفع الفعلي للبيانات يمر عبر outbox +
/// CloudflareSyncManager (نفس بروتوكول /api/sync/push الذي تستخدمه
/// المزامنة العادية) بدل INSERT OR REPLACE الخام عبر REST API الإداري.
/// السبب: INSERT OR REPLACE لا يفحص version/الساعة المتجهة قبل
/// الاستبدال — أُثبت تجريبياً (raw_d1_backup_upload_outbox_test.dart،
/// RU3) أنه يمحو صمتاً تعديلات خادمية أحدث حقيقية إن رفع جهاز يحمل
/// نسخة محلية قديمة. مسار /push محمي بـ resolveLwwDecision
/// (worker/src/database.ts:976) الذي يرفض أي دفعة أقدم زمنياً/إصدارياً
/// من الصف المخزَّن حالياً — التفاصيل في CloudflareD1PushMirror.
/// القراءة تبقى من القاعدة المحلية فقط (SELECT) — لا يمس حلقة مزامنة
/// Appwrite ولا يحذف أي سجل بعيد.
/// النطاق: [CloudflareConfig.d1BackupTables] = كيانات النطاق الافتراضي
/// للمزامنة حصراً (migrationOrder — 24 كياناً بتأكيد المستخدم
/// 2026-09-05 الذي أضاف user_app/app_users ثم devices)، ومعها يظهر كيان
/// blacklist باسمه في القائمة ومصدره الجدول المحلي المستقل
/// blacklist_entries (مواءمة مع فرع Android) — جدول D1 يبقى blacklist.
/// app_users له جدول Drift محلي (schemaVersion 66) فيمرّ
/// كأي جدول فيزيائي. hotel_day_ledger جدول محلي-فقط (تأكيد المستخدم)
/// وجداول البنية المحلية — كلها مستبعدة.
/// القيود المطبقة (مثبتة تجريبياً): ≤ 96 معاملاً لكل استعلام،
/// وعبارات متعددة بلا معاملات في النداء الواحد.
class CloudflareD1Tab extends ConsumerStatefulWidget {
  const CloudflareD1Tab({super.key});

  /// ✅ حصر نطاق الرفع على [CloudflareConfig.d1BackupTables] = كيانات
  /// النطاق الافتراضي للمزامنة حصراً (migrationOrder — نفس
  /// ENTITY_TABLES في worker/src/database.ts).
  ///
  /// أي جدول محلي بلا مقابل في النطاق (outbox، sync_remote_meta،
  /// sync_state، sync_log، hotel_day_ledger المحلي-فقط بتأكيد
  /// المستخدم 2026-09-05، custom_list_items، جداول Room
  /// الداخلية…) يُستبعد هنا، وكيان blacklist يُتخطى في الفلترة
  /// الفيزيائية (لا جدول محلي اسمه blacklist — مصدره blacklist_entries
  /// ويُضاف افتراضياً في `_loadLocalTables`). app_users له جدول
  /// محلي (AppUsers، schemaVersion 66) فيمرّ في الفلترة الفيزيائية.
  @visibleForTesting
  static List<String> scopeSyncTables(Iterable<String> existingTables) {
    final existing = existingTables.toSet();
    return CloudflareConfig.d1BackupTables.where(existing.contains).toList();
  }

  @override
  ConsumerState<CloudflareD1Tab> createState() => _CloudflareD1TabState();
}

class _LocalTableInfo {
  _LocalTableInfo({
    required this.name,
    required this.rowCount,
    required this.createSqlList,
  });

  final String name;
  final int rowCount;
  final List<String> createSqlList;
}

class _CloudflareD1TabState extends ConsumerState<CloudflareD1Tab> {
  final _accountIdCtrl = TextEditingController();
  final _databaseIdCtrl = TextEditingController();
  final _tokenCtrl = TextEditingController();
  final _deviceLabelCtrl = TextEditingController();

  bool _obscureToken = true;
  bool _loadingSettings = true;
  bool _probing = false;
  bool _loadingTables = false;
  bool _uploading = false;

  CloudflareD1ProbeResult? _probeResult;
  List<String>? _d1Tables;
  List<_LocalTableInfo> _localTables = const [];
  final Set<String> _selected = <String>{};

  double _progress = 0;
  String _stage = '';
  final List<String> _logs = <String>[];
  CloudflareD1UploadResult? _result;
  CloudflareD1PushMirror? _activeMirror;
  int _outboxPending = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_restoreSettings());
    unawaited(_loadLocalTables());
    unawaited(_loadOutboxInfo());
  }

  @override
  void dispose() {
    _accountIdCtrl.dispose();
    _databaseIdCtrl.dispose();
    _tokenCtrl.dispose();
    _deviceLabelCtrl.dispose();
    super.dispose();
  }

  Future<void> _restoreSettings() async {
    final cfg = await CloudflareD1Settings.load();
    final label = await CloudflareD1Settings.deviceLabel();
    if (!mounted) return;
    setState(() {
      _accountIdCtrl.text = cfg.accountId;
      _databaseIdCtrl.text = cfg.databaseId;
      _tokenCtrl.text = cfg.apiToken;
      _deviceLabelCtrl.text = label;
      _loadingSettings = false;
    });
  }

  Future<void> _loadOutboxInfo() async {
    try {
      final db = ref.read(databaseProvider);
      final pending = await OutboxDao(db).countUndeliveredToPrimary();
      if (!mounted) return;
      setState(() => _outboxPending = pending);
    } catch (_) {
      // معلومة استشارية فقط — لا تعطل الشاشة
    }
  }

  Future<void> _save() async {
    await CloudflareD1Settings.save(
      CloudflareD1Config(
        accountId: _accountIdCtrl.text.trim(),
        databaseId: _databaseIdCtrl.text.trim(),
        apiToken: _tokenCtrl.text.trim(),
      ),
      deviceLabel: _deviceLabelCtrl.text.trim(),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('تم حفظ إعدادات Cloudflare D1')),
    );
  }

  CloudflareD1Config get _config => CloudflareD1Config(
    accountId: _accountIdCtrl.text.trim(),
    databaseId: _databaseIdCtrl.text.trim(),
    apiToken: _tokenCtrl.text.trim(),
  );

  /// ✅ الرفع الفعلي (CloudflareD1PushMirror) يمر عبر جلسة مزامنة الجهاز
  /// العادية (JWT عبر CloudflareSyncManager) لا التوكن الإداري أعلاه —
  /// هذا هو الشرط الحقيقي لتفعيل زر الرفع الآن، لا فحص DML الإداري
  /// (probe) الذي بات تشخيصياً بحتاً بعد قرار RU3.
  bool get _syncSessionReady => CloudflareSyncManager().token != null;

  Future<void> _probe() async {
    if (!_config.isComplete) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('أكمل الحقول: معرف الحساب ومعرف القاعدة والتوكن'),
        ),
      );
      return;
    }
    setState(() {
      _probing = true;
      _probeResult = null;
    });
    try {
      final service = CloudflareD1Service(_config);
      final result = await service.probe();
      List<String> d1Tables;
      try {
        d1Tables = await service.listD1Tables();
      } on CloudflareD1Exception {
        d1Tables = const <String>[];
      }
      if (!mounted) return;
      setState(() {
        _probeResult = result;
        _d1Tables = d1Tables;
      });
    } on CloudflareD1Exception catch (e) {
      if (!mounted) return;
      setState(() => _probeResult = null);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('فشل الفحص: ${e.message}')));
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<void> _loadLocalTables() async {
    setState(() => _loadingTables = true);
    try {
      final db = ref.read(databaseProvider);
      // ✅ نطاق الرفع: CloudflareConfig.d1BackupTables = كيانات النطاق
      // الافتراضي للمزامنة (migrationOrder — 24 كياناً بتأكيد المستخدم
      // 2026-09-05). لا يُرفع قاعدة البيانات المحلية كاملة. كيان
      // blacklist لا جدول محلياً باسمه (مصدره blacklist_entries) فيُتخطى
      // بفحص sqlite_master ثم يُضاف افتراضياً أدناه. app_users له جدول
      // محلي (AppUsers، schemaVersion 66) فيُكتشف فيزيائياً كأي جدول.
      // hotel_day_ledger (محلي-فقط بتأكيد المستخدم 2026-09-05)
      // وجداول البنية المحلية (outbox, sync_remote_meta, sync_state,
      // sync_log, custom_list_items، ...) مستبعدة عمداً — لا مقابل
      // لها في النطاق الافتراضي.
      const wanted = CloudflareConfig.d1BackupTables;
      final existingRows = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type='table' AND name IN "
            "(${List.filled(wanted.length, '?').join(',')})",
            variables: wanted.map(Variable.withString).toList(),
          )
          .get();
      final names = CloudflareD1Tab.scopeSyncTables(
        existingRows.map((r) => r.data['name']?.toString() ?? ''),
      );

      // جلب DDL (جداول + فهارس) مرتبة: الجداول أولاً ثم فهارسها.
      final ddlRows = await db
          .customSelect(
            'SELECT type, tbl_name, sql FROM sqlite_master WHERE sql IS NOT NULL '
            "AND name NOT LIKE 'sqlite_%' AND type IN ('table','index') "
            "ORDER BY CASE type WHEN 'table' THEN 0 ELSE 1 END",
          )
          .get();
      final ddlByTable = <String, List<String>>{};
      for (final r in ddlRows) {
        final tbl = r.data['tbl_name']?.toString() ?? '';
        final sql = r.data['sql']?.toString() ?? '';
        if (tbl.isEmpty || sql.isEmpty) continue;
        (ddlByTable[tbl] ??= <String>[]).add(sql);
      }

      final tables = <_LocalTableInfo>[];
      for (final n in names) {
        // shift_notes: العدّ يستبعد الصفوف الموسومة بالتسمية القديمة
        // (أجهزة على المخطط السابق — مزامنتها ككيان shift_notes كانت
        // ستكرر القائمة السوداء).
        final countSql = n == 'shift_notes'
            ? 'SELECT COUNT(*) AS n FROM shift_notes WHERE created_by != '
                  "'${CloudflareConfig.blacklistStorageTag}'"
            : 'SELECT COUNT(*) AS n FROM "${n.replaceAll('"', '""')}"';
        final countRows = await db.customSelect(countSql).get();
        final count = (countRows.first.data['n'] as int?) ?? 0;
        tables.add(
          _LocalTableInfo(
            name: n,
            rowCount: count,
            createSqlList: ddlByTable[n] ?? const <String>[],
          ),
        );
      }

      // ✅ blacklist: الكيان يظهر باسمه في القائمة (عقد ENTITY_TABLES
      // واسم جدول D1) لكن مصدره الجدول المحلي المستقل blacklist_entries
      // (مواءمة مع فرع Android) — جدول D1 موجود مسبقاً من
      // worker/schema.sql فلا DDL مطلوب.
      final blCountRows = await db
          .customSelect('SELECT COUNT(*) AS n FROM blacklist_entries')
          .get();
      tables.add(
        _LocalTableInfo(
          name: 'blacklist',
          rowCount: (blCountRows.first.data['n'] as int?) ?? 0,
          createSqlList: const <String>[],
        ),
      );
      if (!mounted) return;
      setState(() {
        _localTables = tables;
        _selected
          ..clear()
          ..addAll(tables.map((t) => t.name));
      });
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('تعذر قراءة الجداول المحلية: $e')));
    } finally {
      if (mounted) setState(() => _loadingTables = false);
    }
  }

  Future<void> _confirmAndUpload() async {
    if (_selected.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('اختر جدولاً واحداً على الأقل')),
      );
      return;
    }
    final totalRows = _localTables
        .where((t) => _selected.contains(t.name))
        .fold<int>(0, (a, t) => a + t.rowCount);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تأكيد الرفع إلى Cloudflare D1'),
        content: Text(
          'سيتم رفع ${_selected.length} جدولاً ($totalRows صفاً) عبر بروتوكول '
          'المزامنة الحقيقي (/api/sync/push) — كل صف يمر بنفس فحص الإصدار '
          'والساعة المتجهة الذي يحمي التعديلات العادية.\n\n'
          '• لا يُحذف أي سجل موجود في D1 غير موجود محلياً.\n'
          '• الخادم يرفض تلقائياً أي صف قديم على هذا الجهاز إن كان أحدث '
          'فعلياً على D1 (لا يمكن لجهاز لم يُزامن منذ فترة أن يمحو عمل '
          'جهاز آخر).\n'
          '• إعادة الرفع آمنة (نفس البيانات تُعاد إرسالها بلا ضرر).\n'
          '• قد يستغرق وقتاً أطول من الرفع المباشر السابق لأنه يمر بحدود '
          'المعدّل العادية للمزامنة — هذا مقصود وجزء من الحماية.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('رفع الآن'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _upload();
  }

  Future<void> _upload() async {
    final db = ref.read(databaseProvider);
    // ✅ الكتابة الفعلية إلى D1 تمر عبر CloudflareD1PushMirror (outbox +
    // /api/sync/push) لا عبر CloudflareD1Service — عضوها الساكن
    // (shiftNotesSourceSql) لا يحتاج نسخة (instance).
    final mirror = CloudflareD1PushMirror(db);
    _activeMirror = mirror;

    final sources = <CloudflareD1SourceTable>[];
    for (final t in _localTables) {
      if (!_selected.contains(t.name)) continue;
      final table = t;
      sources.add(
        CloudflareD1SourceTable(
          name: table.name,
          rowCount: table.rowCount,
          createSqlList: table.createSqlList,
          readChunk: (limit, offset) async {
            // blacklist: مصدره الجدول المحلي المستقل blacklist_entries
            // (أعمدة مطابقة لجدول D1 blacklist — مواءمة Android).
            if (table.name == 'blacklist') {
              final rows = await db
                  .customSelect(
                    'SELECT * FROM blacklist_entries LIMIT ? OFFSET ?',
                    variables: [
                      Variable.withInt(limit),
                      Variable.withInt(offset),
                    ],
                  )
                  .get();
              return rows.map((r) => r.data).toList();
            }
            // shift_notes: يستبعد الصفوف الموسومة بالتسمية القديمة
            // (مزامنتها ككيان shift_notes كانت ستكرر القائمة السوداء).
            final sourceSql = table.name == 'shift_notes'
                ? CloudflareD1Service.shiftNotesSourceSql
                : 'SELECT * FROM "${table.name.replaceAll('"', '""')}"';
            final rows = await db
                .customSelect(
                  '$sourceSql LIMIT ? OFFSET ?',
                  variables: [
                    Variable.withInt(limit),
                    Variable.withInt(offset),
                  ],
                )
                .get();
            return rows.map((r) => r.data).toList();
          },
        ),
      );
    }

    setState(() {
      _uploading = true;
      _progress = 0;
      _stage = 'بدء الرفع...';
      _result = null;
      _logs.clear();
    });

    try {
      final result = await mirror.upload(
        tables: sources,
        onProgress: (p) {
          if (!mounted) return;
          setState(() {
            _progress = p.tableFraction.clamp(0.0, 1.0);
            _stage =
                '${p.currentTable} '
                '(${p.tableIndex + 1}/${p.tableCount}) — '
                '${p.rowsDone}/${p.rowsTotal} صف';
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _result = result;
        _uploading = false;
        _stage = result.cancelled ? 'أُوقف الرفع' : 'اكتمل الرفع';
      });
      if (result.errors.isNotEmpty) {
        setState(() {
          _logs
            ..clear()
            ..addAll(result.errors.take(10));
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _uploading = false;
        _stage = 'فشل الرفع: $e';
      });
    } finally {
      _activeMirror = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final d1Set = _d1Tables?.toSet();
    final selectedRows = _localTables
        .where((t) => _selected.contains(t.name))
        .fold<int>(0, (a, t) => a + t.rowCount);
    final missingInD1 = d1Set == null
        ? const <String>[]
        : _selected.where((n) => !d1Set.contains(n)).toList();

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const CloudflareAutoConnectionCard(),
        const SizedBox(height: 8),
        Card(
          color: colorScheme.primaryContainer,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.dns),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'رفع البيانات إلى Cloudflare D1',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'ينقل هذا التبويب بيانات جداول المزامنة (كيانات مزامنة '
          'Cloudflare حصراً) إلى قاعدة Cloudflare D1. '
          'القراءة من القاعدة المحلية فقط (SELECT)، والكتابة عبر بروتوكول '
          'المزامنة الحقيقي (outbox + /api/sync/push) — كل صف يمر بنفس '
          'فحص الإصدار والساعة المتجهة الذي يحمي أي تعديل عادي، فلا يمكن '
          'لجهاز قديم لم يُزامن منذ فترة أن يمحو عمل جهاز أحدث. القائمة '
          'السوداء blacklist تُرفع من جدولها المحلي المستقل '
          'blacklist_entries إلى جدولها في D1، أما hotel_day_ledger '
          '(محلي-فقط) وجداول البنية المحلية (outbox، sync_remote_meta، '
          'sync_state، sync_log، …) فتُستبعد كلياً.',
          textAlign: TextAlign.start,
        ),
        if (_outboxPending > 0) ...[
          const SizedBox(height: 8),
          Text(
            'تنبيه استشاري: توجد $_outboxPending عملية في Outbox غير مُسلّمة — '
            'يمكنك المتابعة لكن يُفضّل تفريغ الرفع الاعتيادي أولاً.',
            style: TextStyle(color: Colors.orange.shade800),
          ),
        ],
        const SizedBox(height: 16),

        // ── الإعدادات ──
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'إعدادات الاتصال',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _accountIdCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Account ID',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _databaseIdCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Database ID (uuid)',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _tokenCtrl,
                  obscureText: _obscureToken,
                  decoration: InputDecoration(
                    labelText: 'API Token (صلاحية D1 Edit يُنصح بها)',
                    border: const OutlineInputBorder(),
                    isDense: true,
                    suffixIcon: IconButton(
                      icon: Icon(
                        _obscureToken ? Icons.visibility_off : Icons.visibility,
                      ),
                      tooltip: _obscureToken ? 'إظهار التوكن' : 'إخفاء التوكن',
                      onPressed: () =>
                          setState(() => _obscureToken = !_obscureToken),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _deviceLabelCtrl,
                  decoration: const InputDecoration(
                    labelText: 'وسم الجهاز (اختياري — يُسجل مع النسخة)',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 10,
                  children: [
                    OutlinedButton.icon(
                      onPressed: (_probing || _uploading || _loadingSettings)
                          ? null
                          : _save,
                      icon: const Icon(Icons.save),
                      label: const Text('حفظ'),
                    ),
                    FilledButton.icon(
                      onPressed: (_probing || _uploading || _loadingSettings)
                          ? null
                          : _probe,
                      icon: _probing
                          ? const SizedBox(
                              height: 16,
                              width: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.wifi_tethering),
                      label: const Text('فحص الاتصال والصلاحيات'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_probeResult != null) ...[
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _probeRow(
                    _probeResult!.tokenValid,
                    'التوكن صالح وفعّال',
                    'التوكن غير صالح',
                  ),
                  _probeRow(
                    _probeResult!.databaseReachable,
                    'القاعدة متاحة: ${_probeResult!.databaseName ?? _databaseIdCtrl.text}',
                    'القاعدة غير موجودة في الحساب',
                  ),
                  _probeRow(
                    _probeResult!.dmlAllowed,
                    'صلاحية الكتابة (DML) متاحة على التوكن الإداري '
                        '(تشخيصي فقط — الرفع الفعلي يمر عبر /push ولا يعتمد '
                        'على هذا التوكن)',
                    'صلاحية الكتابة (DML) محجوبة على التوكن الإداري '
                        '(لا يمنع الرفع الفعلي)',
                    detail: _probeResult!.dmlError,
                  ),
                  _probeRow(
                    _probeResult!.ddlAllowed,
                    'صلاحية إنشاء الجداول (DDL) متاحة',
                    'إنشاء الجداول (DDL) محجوب — لا يمنع الرفع؛ المخطط موجود مسبقاً',
                  ),
                  if (_d1Tables != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        'جداول D1: ${_d1Tables!.length} — '
                        'مغطاة محلياً: ${_localTables.where((t) => d1Set!.contains(t.name)).length}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 16),

        // ── الجداول المحلية ──
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'جداول المزامنة السحابية '
                        '($_selected/${_localTables.length} محددة — '
                        '$selectedRows صف)',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    TextButton(
                      onPressed: _localTables.isEmpty
                          ? null
                          : () => setState(
                              () => _selected
                                ..clear()
                                ..addAll(_localTables.map((t) => t.name)),
                            ),
                      child: const Text('الكل'),
                    ),
                    TextButton(
                      onPressed: _localTables.isEmpty
                          ? null
                          : () => setState(_selected.clear),
                      child: const Text('لا شيء'),
                    ),
                  ],
                ),
                if (missingInD1.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'تنبيه: ${missingInD1.length} جدولاً محدداً غير موجود في D1 '
                      '(ستفشل): ${missingInD1.take(5).join('، ')}',
                      style: TextStyle(color: Colors.orange.shade800),
                    ),
                  ),
                if (_loadingTables)
                  const Padding(
                    padding: EdgeInsets.all(20),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 320),
                    child: ListView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: _localTables.length,
                      itemBuilder: (context, i) {
                        final t = _localTables[i];
                        final existsInD1 =
                            d1Set == null || d1Set.contains(t.name);
                        return CheckboxListTile(
                          dense: true,
                          value: _selected.contains(t.name),
                          onChanged: _uploading
                              ? null
                              : (v) => setState(() {
                                  if (v == true) {
                                    _selected.add(t.name);
                                  } else {
                                    _selected.remove(t.name);
                                  }
                                }),
                          title: Text(t.name),
                          subtitle: Text(
                            '${t.rowCount} صف'
                            '${existsInD1 ? '' : ' — غير موجود في D1'}',
                          ),
                        );
                      },
                    ),
                  ),
                TextButton.icon(
                  onPressed: (_loadingTables || _uploading)
                      ? null
                      : _loadLocalTables,
                  icon: const Icon(Icons.refresh),
                  label: const Text('تحديث قائمة الجداول والأعداد'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),

        // ── الرفع ──
        if (_uploading) ...[
          LinearProgressIndicator(value: _progress),
          const SizedBox(height: 10),
          Text(_stage, textAlign: TextAlign.center),
          const SizedBox(height: 12),
        ],
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed:
                    (_uploading || _localTables.isEmpty || !_syncSessionReady)
                    ? null
                    : _confirmAndUpload,
                icon: _uploading
                    ? const SizedBox(
                        height: 18,
                        width: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.cloud_upload),
                label: Text(
                  _uploading ? 'جاري الرفع...' : 'رفع البيانات المحددة الآن',
                ),
              ),
            ),
            if (_uploading) ...[
              const SizedBox(width: 10),
              OutlinedButton.icon(
                onPressed: () => _activeMirror?.cancel(),
                icon: const Icon(Icons.stop),
                label: const Text('إيقاف'),
              ),
            ],
          ],
        ),
        if (!_syncSessionReady) ...[
          const SizedBox(height: 8),
          Text(
            'لا يمكن الرفع: جلسة مزامنة Cloudflare للجهاز غير مهيّأة بعد '
            '(الرفع الفعلي يمر عبر /api/sync/push بنفس مصادقة المزامنة '
            'العادية، لا التوكن الإداري أعلاه). فعّل المزامنة العادية أولاً.',
            style: TextStyle(color: colorScheme.error),
          ),
        ],
        if (_result != null) ...[
          const SizedBox(height: 16),
          Card(
            color: _result!.ok ? Colors.green.shade50 : Colors.red.shade50,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _result!.cancelled
                        ? 'أُوقف الرفع جزئياً'
                        : _result!.ok
                        ? 'اكتمل الرفع بنجاح'
                        : 'اكتمل مع أخطاء',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'جداول: ${_result!.tablesDone} — صفوف: ${_result!.rowsUploaded} — '
                    'نداءات: ${_result!.apiCalls} — '
                    'الزمن: ${_result!.elapsed.inSeconds}ث',
                  ),
                  for (final w in _result!.warnings.take(3))
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        w,
                        style: TextStyle(color: Colors.orange.shade800),
                      ),
                    ),
                  for (final e in _result!.errors.take(5))
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        e,
                        style: TextStyle(color: colorScheme.error),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
        if (_logs.isNotEmpty) ...[
          const SizedBox(height: 8),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final line in _logs)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        line,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 24),
      ],
    );
  }

  Widget _probeRow(bool ok, String okText, String failText, {String? detail}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            ok ? Icons.check_circle : Icons.cancel,
            size: 18,
            color: ok ? Colors.green : Colors.red,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(ok ? okText : failText),
                if (!ok && detail != null && detail.isNotEmpty)
                  Text(detail, style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
