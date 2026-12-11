import 'package:drift/drift.dart' show Variable;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../providers/repository_providers.dart';
import '../../../../services/cloudflare_d1_service.dart';
import '../../../../services/cloudflare_d1_app_users_source.dart';
import '../../../../services/auth_local_store.dart';
import '../../../../services/daos/outbox_dao.dart';

/// الجداول المحلية المطابقة لمجموعات Appwrite Cloud (collections) —
/// مشتقة من خريطة `_entityToCollectionId` في AppwriteSyncManager ومن دورة
/// السحب الفعلية. blacklist جدول Drift مستقل (منذ migration 72).
/// app_users يُبنى كمصدر تركيبي من الحسابات المحلية/السحابية وصلاحيات المستخدمين.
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
/// app_users يُبنى كمصدر تركيبي من الحسابات المحلية/السحابية وصلاحيات المستخدمين.
const Set<String> kD1SyntheticTables = <String>{'app_users'};

/// ✅ استبعاد صفوف القائمة السوداء القديمة من رفع shift_notes.
/// الهجرة 72 تنسخ صفوف created_by='blacklist' إلى جدول blacklist المستقل
/// لكنها لا تحذفها من shift_notes — بدون هذا الفلتر ستُرفع مرتين
/// (داخل shift_notes وداخل blacklist) وتتضخم المرآة المخصصة للملاحظات.
const String kShiftNotesD1ExclusionWhere =
    "(created_by IS NULL OR created_by <> 'blacklist')";

/// جداول تشغيل محلية لا تمثل بيانات الفندق ولا يجوز رفعها إلى D1 من شاشة
/// النسخ الاحتياطي، حتى عند إيقاف مرشح Appwrite واختيار «كل الجداول».
bool _isD1SyncInfrastructure(String name) =>
    name == 'outbox' || name.startsWith('sync_');

/// استبعاد بنية المزامنة الداخلية فقط؛ app_users مصدر تركيبي مسموح
/// لأنه يحتوي بيانات الحسابات وصلاحياتها بعد تنقيح كلمات المرور.
bool _isD1ExcludedTable(String name) => _isD1SyncInfrastructure(name);

/// تبويب رفع البيانات المحلية (المسحوبة من Appwrite) إلى Cloudflare D1.
///
/// المسار للقراءة فقط من القاعدة المحلية (SELECT) ثم INSERT مع DO NOTHING عند التعارض؛
/// أي سجل موجود بمفتاح فريد يُتخطى ولا يُستبدل. لا يمس حلقة مزامنة Appwrite.
/// القيود المطبقة (مثبتة تجريبياً): عبارات حرفية متعددة بلا معاملات في
/// النداء الواحد — دفعات تصل إلى 800 عبارة، مع حد حجم محسوب ببايتات UTF-8.
class CloudflareD1Tab extends ConsumerStatefulWidget {
  const CloudflareD1Tab({super.key, this.authLocalStore});

  /// مخزن الحسابات قابل للحقن حتى تبقى اختبارات الواجهة مستقلة عن Appwrite.
  final AuthLocalStore? authLocalStore;

  @override
  ConsumerState<CloudflareD1Tab> createState() => _CloudflareD1TabState();
}

class _LocalTableInfo {
  _LocalTableInfo({
    required this.name,
    required this.rowCount,
    required this.createSqlList,
    this.syntheticRows,
  });

  final String name;
  final int rowCount;
  final List<String> createSqlList;
  final List<Map<String, Object?>>? syntheticRows;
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
  bool _overwriteOnConflict = false;

  /// الافتراضي: جداول مزامنة Appwrite فقط (مطابقة للـ collections) —
  /// ويمكن إظهار جميع الجداول المحلية عبر المفتاح في بطاقة الجداول.
  bool _appwriteOnly = true;

  CloudflareD1ProbeResult? _probeResult;
  List<String>? _d1Tables;
  List<_LocalTableInfo> _localTables = const [];
  List<Map<String, Object?>> _appUsersRows = const [];
  final Set<String> _selected = <String>{};

  double _progress = 0;
  String _stage = '';
  final List<String> _logs = <String>[];
  CloudflareD1UploadResult? _result;
  CloudflareD1Service? _activeService;
  int _outboxPending = 0;

  @override
  void initState() {
    super.initState();
    _restoreSettings();
    _loadLocalTables();
    _loadOutboxInfo();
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

  Future<void> _probe() async {
    if (!_config.isComplete) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('أكمل الحقول: معرف الحساب ومعرف القاعدة والتوكن'),
        ),
      );
      return;
    }
    // حفظ التوكن والمعرفات قبل الفحص حتى لا تضيع الإعدادات عند الضغط
    // على «فحص الاتصال» مباشرة دون الضغط على زر «حفظ».
    await CloudflareD1Settings.save(
      _config,
      deviceLabel: _deviceLabelCtrl.text.trim(),
    );
    setState(() {
      _probing = true;
      _probeResult = null;
    });
    CloudflareD1Service? service;
    try {
      service = CloudflareD1Service(_config);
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
      service?.close();
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<void> _loadLocalTables() async {
    setState(() => _loadingTables = true);
    try {
      final db = ref.read(databaseProvider);
      const excluded =
          "name NOT LIKE 'sqlite_%' AND name != 'android_metadata' "
          "AND name != 'room_master_table' AND name NOT LIKE '_cf_%'";
      final rows = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type='table' AND $excluded ORDER BY name",
          )
          .get();
      final names = rows
          .map((r) => r.data['name']?.toString() ?? '')
          .where((n) => n.isNotEmpty)
          .toList();

      // جلب DDL (جداول + فهارس) مرتبة: الجداول أولاً ثم فهارسها.
      final ddlRows = await db
          .customSelect(
            "SELECT type, tbl_name, sql FROM sqlite_master WHERE sql IS NOT NULL "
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
        // ✅ صفوف blacklist داخل shift_notes لا تُحسب ولا تُرفع (نفس فلتر readChunk أدناه).
        final countWhere = n == 'shift_notes'
            ? 'WHERE $kShiftNotesD1ExclusionWhere'
            : '';
        final countRows = await db
            .customSelect(
              'SELECT COUNT(*) AS n FROM "${n.replaceAll('"', '""')}" $countWhere',
            )
            .get();
        final count = (countRows.first.data['n'] as int?) ?? 0;
        tables.add(
          _LocalTableInfo(
            name: n,
            rowCount: count,
            createSqlList: ddlByTable[n] ?? const <String>[],
          ),
        );
      }

      // app_users ليس جدول Drift؛ ننشئ مرآة تركيبية من الحسابات
      // المحلية + Appwrite Cloud + user_permissions قبل عرض الجداول.
      final authInputs = await (widget.authLocalStore ?? AuthLocalStore())
          .loadD1BackupInputs();
      final appUsersRows = buildAppUsersBackupRows(authInputs);
      tables.add(
        _LocalTableInfo(
          name: 'app_users',
          rowCount: appUsersRows.length,
          createSqlList: const <String>[kAppUsersD1CreateSql],
          syntheticRows: appUsersRows,
        ),
      );

      if (!mounted) return;
      setState(() {
        _localTables = tables;
        _appUsersRows = appUsersRows;
        _selected
          ..clear()
          ..addAll(_visibleTables.map((t) => t.name));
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

  /// الجداول الظاهرة حسب وضع التصفية (مزامنة Appwrite فقط / الكل).
  /// app_users جدول تركيبي يعرض الحسابات وصلاحياتها ضمن مرآة D1.
  List<_LocalTableInfo> get _visibleTables {
    if (!_appwriteOnly) {
      return _localTables.where((t) => !_isD1ExcludedTable(t.name)).toList();
    }
    return _localTables
        .where(
          (t) =>
              kAppwriteSyncedTables.contains(t.name) ||
              kD1SyntheticTables.contains(t.name),
        )
        .toList();
  }

  void _selectAllVisible() {
    setState(() {
      _selected
        ..clear()
        ..addAll(_visibleTables.map((t) => t.name));
    });
  }

  Future<void> _confirmAndUpload() async {
    await _confirmAndUploadMode(changesOnly: false);
  }

  Future<void> _confirmAndUploadChangesOnly() async {
    await _confirmAndUploadMode(changesOnly: true);
  }

  Future<void> _confirmAndUploadMode({required bool changesOnly}) async {
    _selected.removeWhere(_isD1ExcludedTable);
    if (_selected.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('اختر جدولاً واحداً على الأقل')),
      );
      return;
    }
    final totalRows = _localTables
        .where((t) => _selected.contains(t.name) && !_isD1ExcludedTable(t.name))
        .fold<int>(0, (a, t) => a + t.rowCount);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          changesOnly
              ? 'تأكيد رفع التغييرات إلى Cloudflare D1'
              : 'تأكيد الرفع إلى Cloudflare D1',
        ),
        content: Text(
          changesOnly
              ? 'سيتم رفع الصفوف التي تغيرت منذ آخر رفع ناجح لكل جدول. '
                    'العدد التقديري الحالي: $totalRows صفاً.\n\n'
              : 'سيتم رفع ${_selected.length} جدولاً ($totalRows صفاً) إلى قاعدة '
                    'D1 المحددة.\n\n'
                    '• لا يُحذف أي سجل موجود في D1 (لا حذف، فقط إضافة${changesOnly || _overwriteOnConflict ? ' أو تحديث المتطابق' : ''}).\n'
                    '• تُرفع الجداول أبأً قبل أبناءها وفق المفاتيح الأجنبية (D1 يفرضها ولا يمكن إيقافها) — يُنصح باختيار كل الجداول المتزامنة معاً حتى توجد صفوف الأب عند رفع الأبناء.\n'
                    '• يتضمن app_users أسماء الحسابات والأدوار وصلاحيات كل مستخدم؛ كلمات المرور لا تُصدّر كنص صريح، بل تجزئات PBKDF2 فقط للحسابات التي لديها تجزئة.\n'
                    '• قد تظهر تحذيرات للسجلات التاريخية التي تحتاج مراجعة.',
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
    if (!mounted || confirmed != true) return;
    await _upload(changesOnly: changesOnly);
  }

  Future<void> _upload({required bool changesOnly}) async {
    // الحفظ التلقائي يضمن بقاء التوكن محفوظاً عند بدء الرفع مباشرة.
    await CloudflareD1Settings.save(
      _config,
      deviceLabel: _deviceLabelCtrl.text.trim(),
    );
    final db = ref.read(databaseProvider);
    final service = CloudflareD1Service(_config);
    _activeService = service;
    final uploadCutoff = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final watermarks = <String, int>{};

    final sources = <CloudflareD1SourceTable>[];

    // ✅ (migration 72) blacklist جدول Drift حقيقي منذ migration 72 — يُرفع
    // عبر المسار العام أدناه من sqlite_master (بلا صفوف تركيبية).
    // app_users يُرفع كمرآة تركيبية — متزامن عبر Appwrite مباشرة (outbox → app_users collection).
    for (final t in _localTables) {
      if (!_selected.contains(t.name) || _isD1ExcludedTable(t.name)) {
        continue;
      }
      final table = t;
      if (table.name == 'app_users') {
        final rows = _appUsersRows;
        sources.add(
          CloudflareD1SourceTable(
            name: 'app_users',
            rowCount: rows.length,
            createSqlList: const <String>[kAppUsersD1CreateSql],
            readChunk: (limit, offset) async => sliceRows(rows, limit, offset),
          ),
        );
        continue;
      }
      final quotedTable = table.name.replaceAll('"', '""');
      final infoRows = await db
          .customSelect('PRAGMA table_info("$quotedTable")')
          .get();
      final columns = infoRows
          .map((r) => r.data['name']?.toString().toLowerCase())
          .whereType<String>()
          .toSet();
      final hasUpdatedAt = columns.contains('updated_at');
      if (changesOnly && !hasUpdatedAt) {
        _logs.add('تخطي ${table.name}: لا يحتوي updated_at لتحديد التغييرات');
        continue;
      }
      final watermark = changesOnly
          ? await CloudflareD1Settings.tableWatermark(_config, table.name)
          : 0;
      if (changesOnly) watermarks[table.name] = uploadCutoff;

      final filters = <String>[];
      if (table.name == 'shift_notes') {
        filters.add(kShiftNotesD1ExclusionWhere);
      }
      if (changesOnly) {
        filters.add('updated_at > ? AND updated_at <= ?');
      }
      final uploadWhere = filters.isEmpty
          ? ''
          : 'WHERE ${filters.join(' AND ')}';
      final filterVariables = changesOnly
          ? <Variable>[
              Variable.withInt(watermark),
              Variable.withInt(uploadCutoff),
            ]
          : <Variable>[];
      final countRows = await db
          .customSelect(
            'SELECT COUNT(*) AS n FROM "$quotedTable" $uploadWhere',
            variables: filterVariables,
          )
          .get();
      final filteredRowCount = (countRows.first.data['n'] as int?) ?? 0;
      sources.add(
        CloudflareD1SourceTable(
          name: table.name,
          rowCount: changesOnly ? filteredRowCount : table.rowCount,
          createSqlList: table.createSqlList,
          readChunk: (limit, offset) async {
            // ORDER BY rowid يثبّت ترتيب الصفوف بين دفعات LIMIT/OFFSET —
            // بدون ترتيب صريح قد يعيد SQLite الصفوف بترتيب غير مضمون بين
            // الاستعلامات فتتكرر صفوف أو تُتخطى في الترقيم الصفحي.
            final rows = await db
                .customSelect(
                  'SELECT * FROM "$quotedTable" '
                  '$uploadWhere ORDER BY rowid LIMIT ? OFFSET ?',
                  variables: [
                    ...filterVariables,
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
      final label = _deviceLabelCtrl.text.trim();
      final result = await service.uploadData(
        tables: sources,
        deviceLabel: label.isEmpty ? null : label,
        overwrite: changesOnly || _overwriteOnConflict,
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
      if (result.ok && changesOnly) {
        for (final entry in watermarks.entries) {
          await CloudflareD1Settings.saveTableWatermark(
            _config,
            entry.key,
            entry.value,
          );
        }
      }
      if (result.errors.isNotEmpty) {
        setState(() {
          _logs
            ..clear()
            ..addAll(result.errors.take(10));
        });
      }
    } on CloudflareD1Exception catch (e) {
      if (!mounted) return;
      setState(() {
        _uploading = false;
        _stage = 'فشل الرفع: ${e.message}';
      });
    } catch (e) {
      // أي استثناء غير متوقع (قراءة محلية/ذاكرة/غيره) يجب ألا يترك الحالة
      // عالقة على "جاري الرفع" — كل الأزرار معطلة أثناء _uploading.
      if (!mounted) return;
      setState(() {
        _uploading = false;
        _stage = 'فشل الرفع بخطأ غير متوقع: $e';
      });
    } finally {
      _activeService = null;
      service.close();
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
          'ينقل هذا التبويب نسخة بيانات محلية إلى Cloudflare D1. هوية السجل '
          'المحمولة هي local_uuid للجداول المتزامنة؛ والجداول المساعدة تحتفظ '
          'بمفتاحها المحلي عند عدم وجود local_uuid فريد. الصفوف الموجودة ذات '
          'المفتاح نفسه يتم تجاهلها دون تحديث أو استبدال، ولا يتغير مسار '
          'مزامنة Appwrite أو outbox.',
          textAlign: TextAlign.start,
        ),
        const SizedBox(height: 10),
        Card(
          color: colorScheme.tertiaryContainer,
          child: const Padding(
            padding: EdgeInsets.all(12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.verified_user_outlined),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'حارس الهوية: employees / expenses / salary_withdrawals وكيانات الرواتب يجب أن تحمل local_uuid، والروابط employee_uuid. أي سجل بلا هوية ثابتة لا يُعاد تعيينه اعتمادًا على id الرقمي.',
                  ),
                ),
              ],
            ),
          ),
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
                    'صلاحية الكتابة (DML) متاحة — الرفع ممكن',
                    'صلاحية الكتابة (DML) محجوبة',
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
                        'الجداول ($_selected/${_visibleTables.length} محددة — '
                        '$selectedRows صف)',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                    TextButton(
                      onPressed: _visibleTables.isEmpty
                          ? null
                          : _selectAllVisible,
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
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  value: _appwriteOnly,
                  onChanged: _uploading
                      ? null
                      : (v) {
                          setState(() {
                            _appwriteOnly = v;
                            _selected
                              ..clear()
                              ..addAll(_visibleTables.map((t) => t.name));
                          });
                        },
                  title: const Text('جداول مزامنة Appwrite Cloud فقط'),
                  subtitle: const Text(
                    'الجداول التشغيلية المتزامنة مع Appwrite؛ تُستبعد حسابات المستخدمين '
                    'والجداول الداخلية للمزامنة حتى عند اختيار كل الجداول.',
                  ),
                ),
                if (missingInD1.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'تنبيه: ${missingInD1.length} جدولاً محدداً غير موجود في D1 '
                      '(سيُنشأ أثناء الرفع عند توفر صلاحية إنشاء الجداول): '
                      '${missingInD1.take(5).join('، ')}',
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
                    constraints: const BoxConstraints(maxHeight: 200),
                    child: ListView.builder(
                      shrinkWrap: true,
                      // ✅ تمرير داخلي مقصود: البطاقة مصغّرة (200px) لكن كل
                      // الجداول تظل قابلة للوصول — NeverScrollable كان يقتطع
                      // القائمة (21 جدولاً ≈ 1500px) ويخفي الجداول السفلية.
                      physics: const ClampingScrollPhysics(),
                      itemCount: _visibleTables.length,
                      itemBuilder: (context, i) {
                        final t = _visibleTables[i];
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

        // ── خيار سياسة التعارض ──
        SwitchListTile(
          value: _overwriteOnConflict,
          onChanged: _uploading
              ? null
              : (v) => setState(() => _overwriteOnConflict = v),
          title: const Text('الكتابة فوق السجلات المتطابقة'),
          subtitle: Text(
            _overwriteOnConflict
                ? 'عند تعارض المفتاح الفريد: يُحدّث السجل القديم في D1 بأحدث القيم من هذا الجهاز (ON CONFLICT DO UPDATE).'
                : 'عند تعارض المفتاح الفريد: يُتخطى السجل الموجود في D1 كما هو (ON CONFLICT DO NOTHING).',
          ),
          secondary: Icon(_overwriteOnConflict ? Icons.publish : Icons.block),
        ),

        // ── الرفع ──
        if (_uploading) ...[
          LinearProgressIndicator(value: _progress),
          const SizedBox(height: 10),
          Text(_stage, textAlign: TextAlign.center),
          const SizedBox(height: 12),
        ],
        Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed:
                        (_uploading ||
                            _localTables.isEmpty ||
                            !(_probeResult?.dmlAllowed ?? false))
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
                      _uploading
                          ? 'جاري الرفع...'
                          : 'رفع البيانات المحددة الآن',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed:
                        (_uploading ||
                            _localTables.isEmpty ||
                            !(_probeResult?.dmlAllowed ?? false))
                        ? null
                        : _confirmAndUploadChangesOnly,
                    icon: const Icon(Icons.sync),
                    label: const Text('رفع التغييرات فقط'),
                  ),
                ),
              ],
            ),
            if (_uploading) ...[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () => _activeService?.cancel(),
                icon: const Icon(Icons.stop),
                label: const Text('إيقاف'),
              ),
            ],
          ],
        ),
        if (!(_probeResult?.dmlAllowed ?? false) && _probeResult != null) ...[
          const SizedBox(height: 8),
          Text(
            'لا يمكن الرفع: صلاحية الكتابة غير متاحة بالتوكن الحالي.',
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
                        ? 'اكتملت معالجة الرفع بنجاح'
                        : 'اكتمل مع أخطاء',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'جداول: ${_result!.tablesDone} — صفوف تمت معالجتها (قد تشمل المتجاوزة): ${_result!.rowsUploaded} — '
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
