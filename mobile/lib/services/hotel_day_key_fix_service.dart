import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' as d;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/safe_prefs.dart';
import '../utils/time.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import 'sync_constants.dart';

/// ✅ خدمة إصلاح hotelDayKey لجميع الجداول
///
/// **المشكلة:**
/// البيانات القديمة على Appwrite Cloud قد تحتوي على `hotelDayKey`
/// محسوب بقاعدة 14:00 القديمة بدل 14:01.
/// - السجلات بين 14:00 و 14:01 (دقيقة واحدة) تحتوي على hotelDayKey خاطئ
/// - بعض السجلات القديمة لا تحتوي على hotelDayKey أصلاً (null)
///
/// **الحل:**
/// عند تشغيل التطبيق، نعيد حساب hotelDayKey لكل سجل إذا كان خاطئًا.
/// هذا يُصلح البيانات المحلية (SQLite) — وعند المزامنة التالية
/// سيُرفع hotelDayKey المصحح إلى Appwrite Cloud عبر Outbox.
///
/// **الجداول المعالجة:**
/// - expenses (حقل التاريخ: date)
/// - salary_withdrawals (حقل التاريخ: withdrawDate)
/// - payments (حقل التاريخ: paymentDate)
/// - booking_nights (حقل التاريخ: nightStart)
/// - salary_payments (حقل التاريخ: paymentDateIso)
/// - payment_voids (حقل التاريخ: voidedAtIso)
/// - audit_logs (حقل التاريخ: timestampIso)
///
/// **ملاحظة:** booking_price_adjustments لا تحتوي على hotelDayKey
/// لكنها تحتوي على effectiveHotelDay (مفتاح اليوم الفندقي نفسه)
/// لذلك لا تحتاج إصلاح.
class HotelDayKeyFixService {
  HotelDayKeyFixService._();
  static final HotelDayKeyFixService instance = HotelDayKeyFixService._();

  // ═══════════════════════════════════════════════════════════════
  // ✅ (2026-09-30) حارس البصمة — تخطي الفحص عند ثبات البيانات.
  //
  // التشخيص (بأدلة الكود): runIfNeeded كان يحمّل ~12 جدولاً كاملاً في
  // ذاكرة Dart عند كل إقلاع بارد — audit_logs وpayments وexpenses×2
  // وsalary_withdrawals×3 وemployees×2 وغيرها — حتى في الحالة المستقرة
  // (totalFixed == 0). على جهاز 1GB: عاصفة deserialization + ضغط GC
  // وتأخير بدء المزامنة. الحارس يختزلها إلى 9 استعلامات تجميعية
  // (COUNT+MAX) ثم تخطٍّ كامل.
  //
  // برهان سلامة التخطي — الفحص يُتخطى فقط إذا تحققت كلها:
  // 1) لا صف مطبَّق من السحب على جداول المصدر منذ آخر فحص نظيف
  //    (أعلام تلوث دائمة عبر markTableDirtyFromSync من مدير المزامنة).
  // 2) بصمة الجداول (COUNT + MAX(updated_at)) مطابقة للمخزّن —
  //    تكشف الاستعادة من نسخة قديمة.
  // 3) نسخة السكيمة وقاعدة الحساب لم تتغيرا.
  // الكتابة المحلية تستخدم القاعدة الحالية فمفاتيحها سليمة بالبناء،
  // وكتابات المزامنة الأخرى (tombstones/derived/version) لا تمس مادة
  // المفتاح (العمود الزمني + hotelDayKey). أي استثناء → الفحص الأصلي.
  // ═══════════════════════════════════════════════════════════════

  /// جداول المصدر لكل فحص من الفحوص التسعة (مطابق لأجسام _fix*).
  static const Map<String, List<String>> _sweepSources = {
    'expenses': ['expenses'],
    'withdrawals': ['salary_withdrawals'],
    'withdrawals_uuid': ['salary_withdrawals', 'employees'],
    'links': ['expenses', 'salary_withdrawals', 'employees'],
    'payments': ['payments'],
    'nights': ['booking_nights'],
    'salary_payments': ['salary_payments'],
    'voids': ['payment_voids'],
    'audit': ['audit_logs'],
  };

  static const String _stampsPrefsKey = 'hdkf_clean_stamps_v1';
  static const String _dirtyPrefsKey = 'hdkf_dirty_tables_v1';

  /// نسخة قاعدة [computeCorrectHotelDayKey] — تُرفع يدوياً عند تغييرها.
  static const int _ruleVersion = 1;

  /// جداول لوثها السحب ولم يُحفظ تلوثها بعد.
  static final Set<String> _dirtyTables = {};
  static Timer? _dirtyFlushTimer;

  /// قرارات آخر تشغيل (sweep → هل أُجري فعلاً؟) — للتشخيص والاختبارات.
  final Map<String, bool> lastSweepRan = {};

  /// يُستدعى من مدير المزامنة بعد تطبيق صف مسحوب بنجاح.
  ///
  /// أسماء الكيانات مطابقة لأسماء الجداول على الجداول المفحوصة؛ أي
  /// كيان آخر يُخزّن بلا أثر (لا يطابق أي مصدر فحص). الحفظ مُجمَّع
  /// بمهلة قصيرة حتى لا تُغرق دفعة سحب كبيرة قناة SharedPreferences.
  static void markTableDirtyFromSync(String entity) {
    _dirtyTables.add(entity);
    _dirtyFlushTimer ??= Timer(const Duration(milliseconds: 500), () {
      _dirtyFlushTimer = null;
      unawaited(_flushDirtyTables());
    });
  }

  static Future<void> _flushDirtyTables() async {
    if (_dirtyTables.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final persisted = prefs.safeStringListOrNull(_dirtyPrefsKey) ?? const [];
      final merged = <String>{...persisted, ..._dirtyTables}.toList();
      await prefs.setStringList(_dirtyPrefsKey, merged);
    } catch (_) {
      // فشل الحفظ يُعوَّض تلقائياً: العلامات تبقى في الذاكرة وأي
      // تلوث لاحق يعيد الحفظ شاملاً إياها.
    }
  }

  /// حفظ فوري لعلامات التلوث (ي bypass المهلة) — للاختبارات فقط.
  @visibleForTesting
  static Future<void> flushDirtyForTesting() async {
    _dirtyFlushTimer?.cancel();
    _dirtyFlushTimer = null;
    await _flushDirtyTables();
  }

  @visibleForTesting
  void resetForTesting() {
    lastSweepRan.clear();
    _dirtyFlushTimer?.cancel();
    _dirtyFlushTimer = null;
    _dirtyTables.clear();
  }

  /// تشغيل الإصلاح (مرة واحدة فقط لكل جلسة)
  Future<void> runIfNeeded(AppDatabase db) async {
    dlog('🔧 HotelDayKeyFixService: بدء فحص وإصلاح hotelDayKey...');

    int totalFixed = 0;

    try {
      // تثبيت علامات التلوث التي سبقت التشغيل (سحب متسابق مع الإقلاع):
      // تُدمج مع المخزّن ثم تُصفَّر الذاكرة لتمييز ما يصل أثناء التشغيل
      // (يبقى ملوثاً للتشغيل التالي لأن صفوفه وصلت بعد الفحص).
      _dirtyFlushTimer?.cancel();
      _dirtyFlushTimer = null;
      final racedMarks = Set<String>.of(_dirtyTables);
      _dirtyTables.clear();
      final persistedDirty = await _loadDirtyTables();
      final dirtyAtStart = <String>{...persistedDirty, ...racedMarks};

      final stamps = await _loadStamps();
      final schemaVersion = db.schemaVersion;
      lastSweepRan.clear();
      final sweptSources = <String>{};
      totalFixed += await _guardedSweep(
        db,
        stamps,
        schemaVersion,
        dirtyAtStart,
        sweptSources,
        'expenses',
        _fixExpenses,
      );
      totalFixed += await _guardedSweep(
        db,
        stamps,
        schemaVersion,
        dirtyAtStart,
        sweptSources,
        'withdrawals',
        _fixSalaryWithdrawals,
      );
      totalFixed += await _guardedSweep(
        db,
        stamps,
        schemaVersion,
        dirtyAtStart,
        sweptSources,
        'withdrawals_uuid',
        _fixSalaryWithdrawalsEmployeeUuid,
      );
      totalFixed += await _guardedSweep(
        db,
        stamps,
        schemaVersion,
        dirtyAtStart,
        sweptSources,
        'links',
        _fixExpenseWithdrawalLinks,
      );
      totalFixed += await _guardedSweep(
        db,
        stamps,
        schemaVersion,
        dirtyAtStart,
        sweptSources,
        'payments',
        _fixPayments,
      );
      totalFixed += await _guardedSweep(
        db,
        stamps,
        schemaVersion,
        dirtyAtStart,
        sweptSources,
        'nights',
        _fixBookingNights,
      );
      totalFixed += await _guardedSweep(
        db,
        stamps,
        schemaVersion,
        dirtyAtStart,
        sweptSources,
        'salary_payments',
        _fixSalaryPayments,
      );
      totalFixed += await _guardedSweep(
        db,
        stamps,
        schemaVersion,
        dirtyAtStart,
        sweptSources,
        'voids',
        _fixPaymentVoids,
      );
      totalFixed += await _guardedSweep(
        db,
        stamps,
        schemaVersion,
        dirtyAtStart,
        sweptSources,
        'audit',
        _fixAuditLogs,
      );
      // حفظ الطوابع + التلوث المتبقي: (قديم − مفحوص) ∪ (وصل أثناء
      // التشغيل). الترتيب مقصود: علامة وصلت بعد فحص جدولها يجب أن
      // تبقى (صفوفها لم تُفحص)، وunion بعد الإزالة يضمن ذلك.
      final remainingDirty = <String>{...dirtyAtStart}
        ..removeAll(sweptSources)
        ..addAll(_dirtyTables);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_stampsPrefsKey, jsonEncode(stamps));
      await prefs.setStringList(_dirtyPrefsKey, remainingDirty.toList());
      _dirtyTables
        ..clear()
        ..addAll(remainingDirty);
    } catch (e) {
      dwarn(() => '⚠️ HotelDayKeyFixService: خطأ أثناء الإصلاح: $e');
    }

    if (totalFixed > 0) {
      dlog(() => '✅ HotelDayKeyFixService: تم إصلاح $totalFixed سجل إجمالاً');
    } else {
      dlog('✅ HotelDayKeyFixService: لا توجد سجلات تحتاج إصلاح');
    }
  }

  /// فحص واحد محروس: تخطٍّ عند (لا تلوث + بصمة مطابقة + نسخ مطابقة).
  ///
  /// استثناءات الفحص نفسه تنتشر كما كانت قبل الحارس (تُجهض البقية
  /// ويُمسكها catch في [runIfNeeded]) — لا تغيير في سلوك الأخطاء.
  Future<int> _guardedSweep(
    AppDatabase db,
    Map<String, dynamic> stamps,
    int schemaVersion,
    Set<String> dirtyAtStart,
    Set<String> sweptSources,
    String name,
    Future<int> Function(AppDatabase) sweep,
  ) async {
    var skip = false;
    try {
      final sources = _sweepSources[name]!;
      if (!sources.any(dirtyAtStart.contains)) {
        final fp = await _fingerprint(db, sources);
        skip = _stampMatches(stamps[name], fp, schemaVersion);
      }
    } catch (_) {
      skip = false;
    }
    if (skip) {
      lastSweepRan[name] = false;
      return 0;
    }
    lastSweepRan[name] = true;
    final fixed = await sweep(db);
    try {
      // إعادة قراءة البصمة بعد الفحص (الفحص نفسه يكتب version+1).
      final fpAfter = await _fingerprint(db, _sweepSources[name]!);
      stamps[name] = {
        'schema': schemaVersion,
        'rule': _ruleVersion,
        'fp': fpAfter,
      };
      sweptSources.addAll(_sweepSources[name]!);
    } catch (_) {
      // فشل التخزين = إعادة الفحص عند التشغيل التالي (fail-open).
    }
    return fixed;
  }

  /// بصمة خفيفة: COUNT + MAX(updated_at) لكل جدول (تجميع فقط، بلا
  /// تحميل صفوف). أسماء الجداول من ثابت داخلي — لا حقن SQL.
  Future<Map<String, List<int>>> _fingerprint(
    AppDatabase db,
    List<String> tables,
  ) async {
    final fp = <String, List<int>>{};
    for (final t in tables) {
      final row = await db
          .customSelect(
            'SELECT COUNT(*) AS c, COALESCE(MAX(updated_at), 0) AS m FROM $t',
          )
          .getSingle();
      final c = row.data['c'];
      final m = row.data['m'];
      fp[t] = [
        if (c is num) c.toInt() else 0,
        if (m is num) m.toInt() else 0,
      ];
    }
    return fp;
  }

  bool _stampMatches(
    dynamic stamp,
    Map<String, List<int>> fp,
    int schemaVersion,
  ) {
    if (stamp is! Map) return false;
    if (stamp['schema'] != schemaVersion) return false;
    if (stamp['rule'] != _ruleVersion) return false;
    final sfp = stamp['fp'];
    if (sfp is! Map) return false;
    for (final entry in fp.entries) {
      final s = sfp[entry.key];
      if (s is! List || s.length != 2) return false;
      if (s[0] != entry.value[0] || s[1] != entry.value[1]) return false;
    }
    return true;
  }

  Future<Map<String, dynamic>> _loadStamps() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.safeString(_stampsPrefsKey);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : {};
    } catch (_) {
      return {};
    }
  }

  Future<Set<String>> _loadDirtyTables() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return Set<String>.of(
        prefs.safeStringListOrNull(_dirtyPrefsKey) ?? const [],
      );
    } catch (_) {
      return {};
    }
  }

  // ═══════════════════════════════════════════════════════════════
  // حساب hotelDayKey الصحيح من التاريخ
  // ═══════════════════════════════════════════════════════════════

  /// حساب مفتاح اليوم الفندقي من تاريخ (تقويمي أو ISO)
  ///
  /// - تاريخ تقويمي (yyyy-MM-dd): يمرّر 14:01 لضمان اليوم الفندقي الصحيح
  /// - تاريخ ISO مع وقت (yyyy-MM-dd HH:mm): يستخدم الوقت مباشرة
  static String computeCorrectHotelDayKey(String date) {
    final trimmed = date.trim();
    if (trimmed.isEmpty) throw const FormatException('empty date');
    // A date-only value denotes that calendar day, independent of the host TZ.
    if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(trimmed)) {
      final parsed = DateTime.tryParse(trimmed);
      if (parsed == null ||
          parsed.year.toString().padLeft(4, '0') != trimmed.substring(0, 4) ||
          parsed.month.toString().padLeft(2, '0') != trimmed.substring(5, 7) ||
          parsed.day.toString().padLeft(2, '0') != trimmed.substring(8, 10)) {
        throw const FormatException(r'invalid calendar date: $trimmed');
      }
      return HotelTimeEngine.getHotelDayKey(
        dateTime: DateTime(parsed.year, parsed.month, parsed.day, 14, 1),
      );
    }
    // Do not reinterpret malformed or unknown UTC strings as today's date.
    final normalized = trimmed.contains('T')
        ? trimmed
        : trimmed.replaceFirst(' ', 'T');
    final parsed = DateTime.tryParse(normalized);
    if (parsed == null) {
      throw const FormatException(r'invalid date/time: $trimmed');
    }
    return HotelTimeEngine.getHotelDayKeyFromIso(normalized);
  }

  // ═══════════════════════════════════════════════════════════════
  // إصلاح كل جدول — تحسين أداء: batch updates + mergeBatch
  // ═══════════════════════════════════════════════════════════════

  /// إصلاح expenses
  /// ✅ تحسين أداء: تحويل N × (update + merge) إلى batch update + mergeBatch
  /// سابقاً: N سجل خاطئ → 2N معاملة منفصلة (N update + N merge)
  /// الآن: 1 معاملة للتحديث + 1 معاملة لـ mergeBatch = 2 معاملة فقط
  Future<int> _fixExpenses(AppDatabase db) async {
    try {
      final rows = await (db.select(
        db.expenses,
      )..where((t) => t.deletedAt.isNull())).get();
      final toFix =
          <({int id, String localUuid, String correctKey, int version})>[];
      for (final row in rows) {
        final String correctKey;
        try {
          correctKey = computeCorrectHotelDayKey(row.date);
        } on FormatException {
          continue; // تاريخ غير صالح — لا يُخمَّن اليوم الحالي
        }
        if (row.hotelDayKey != correctKey) {
          toFix.add((
            id: row.id,
            localUuid: row.localUuid,
            correctKey: correctKey,
            version: row.version,
          ));
        }
      }
      if (toFix.isEmpty) return 0;

      await db.transaction(() async {
        for (final item in toFix) {
          await (db.update(
            db.expenses,
          )..where((t) => t.id.equals(item.id))).write(
            ExpensesCompanion(
              hotelDayKey: d.Value(item.correctKey),
              version: d.Value(item.version + 1),
            ),
          );
        }

        final outboxDao = OutboxDao(db);
        final now = Time.nowEpoch();
        await outboxDao.mergeBatch(
          toFix
              .map(
                (item) => <String, dynamic>{
                  'entity': 'expenses',
                  'op': 'update',
                  'localUuid': item.localUuid,
                  'payload': <String, dynamic>{'hotelDayKey': item.correctKey},
                  'clientTs': now,
                },
              )
              .toList(),
        );
      });

      dlog(() => '  📋 expenses: تم إصلاح ${toFix.length} سجل');
      return toFix.length;
    } catch (e) {
      dwarn(() => '  ⚠️ expenses: خطأ $e');
      return 0;
    }
  }

  /// إصلاح salary_withdrawals
  /// ✅ تحسين أداء: نفس نمط _fixExpenses — batch + mergeBatch
  Future<int> _fixSalaryWithdrawals(AppDatabase db) async {
    try {
      final rows = await (db.select(
        db.salaryWithdrawals,
      )..where((t) => t.deletedAt.isNull())).get();
      final toFix =
          <({int id, String localUuid, String correctKey, int version})>[];
      for (final row in rows) {
        final String correctKey;
        try {
          correctKey = computeCorrectHotelDayKey(row.withdrawDate);
        } on FormatException {
          continue; // تاريخ غير صالح — لا يُخمَّن اليوم الحالي
        }
        if (row.hotelDayKey != correctKey) {
          toFix.add((
            id: row.id,
            localUuid: row.localUuid,
            correctKey: correctKey,
            version: row.version,
          ));
        }
      }
      if (toFix.isEmpty) return 0;

      await db.transaction(() async {
        for (final item in toFix) {
          await (db.update(
            db.salaryWithdrawals,
          )..where((t) => t.id.equals(item.id))).write(
            SalaryWithdrawalsCompanion(
              hotelDayKey: d.Value(item.correctKey),
              version: d.Value(item.version + 1),
            ),
          );
        }

        final outboxDao = OutboxDao(db);
        final now = Time.nowEpoch();
        await outboxDao.mergeBatch(
          toFix
              .map(
                (item) => <String, dynamic>{
                  'entity': 'salary_withdrawals',
                  'op': 'update',
                  'localUuid': item.localUuid,
                  'payload': <String, dynamic>{'hotelDayKey': item.correctKey},
                  'clientTs': now,
                },
              )
              .toList(),
        );
      });

      dlog(() => '  📋 salary_withdrawals: تم إصلاح ${toFix.length} سجل');
      return toFix.length;
    } catch (e) {
      dwarn(() => '  ⚠️ salary_withdrawals: خطأ $e');
      return 0;
    }
  }

  /// ✅ إصلاح ربط سحوبات الرواتب بالمصروفات + تعبئة expense_id
  /// + إنشاء outbox للمزامنة مع Appwrite Cloud
  ///
  /// **المشكلة:**
  /// سجلات salary_withdrawals القديمة قد:
  ///   1. لا تحتوي على نمط exp_XX في حقل reason
  ///   2. لا تحتوي على قيمة في عمود expense_id
  /// هذا يسبب تكرار البيانات في تقرير المصروفات لأن السحب
  /// يصبح "يتيماً" بالخطأ (لا يُطابق أي مصروف)
  ///
  /// **الحل:**
  /// لكل سحب راتب بدون exp_XX وبدون expense_id:
  ///   - نبحث عن مصروف راتب مطابق بنفس: employeeId + hotelDayKey + amount
  ///   - إذا وُجد: نحدّث reason = 'exp_{expenseId}' + نعبّئ expense_id
  ///   - نُنشئ عنصر outbox (op='update') لمزامنة التغيير مع Appwrite
  ///   - السحوبات المباشرة (reason يبدأ بـ direct_withdrawal_) لا تُعالج
  ///
  /// كذلك نعبّئ expense_id للسجلات التي تحتوي exp_XX لكن expense_id فارغ
  ///
  /// ✅ تحسين أداء: batch updates + mergeBatch بدل N × (update + merge)
  Future<int> _fixExpenseWithdrawalLinks(AppDatabase db) async {
    final outboxDao = OutboxDao(db);

    try {
      // ─── الخطوة 1: تعبئة expense_id من reason للسجلات الحديثة ───
      int step1Fixed = 0;
      try {
        await db.customStatement(
          'UPDATE salary_withdrawals SET expense_id = CAST(SUBSTR(reason, 5) AS INTEGER) '
          "WHERE reason LIKE 'exp_%' "
          r"AND reason NOT LIKE 'exp_%\_%' ESCAPE '\' "
          'AND expense_id IS NULL '
          'AND deleted_at IS NULL',
        );
        // customStatement() يُرجع void — لا يمكننا معرفة عدد الصفوف المتأثرة
        // نعتبر العملية ناجحة إذا لم تُطلق استثناءً
        step1Fixed = -1; // علامة على أن العملية تمت بدون خطأ
      } catch (e) {
        // العمود قد لا يكون موجوداً بعد
        dwarn(() => '  ⚠️ fixExpenseWithdrawalLinks step1: $e');
      }

      // ─── الخطوة 2: ربط السحوبات القديمة (بدون exp_XX) بالمصروفات ───
      // ✅ مع إنشاء outbox للمزامنة مع Appwrite Cloud
      int step2Fixed = 0;
      final outboxItems = <Map<String, dynamic>>[];
      try {
        // جلب مصروفات الرواتب النشطة
        final salaryExpenses = await (db.select(
          db.expenses,
        )..where((t) => t.deletedAt.isNull())).get();
        final salaryTypeExpenses = salaryExpenses
            .where((e) => _isSalaryType(e.expenseType))
            .toList();

        // جلب سحوبات الرواتب النشطة
        final withdrawals = await (db.select(
          db.salaryWithdrawals,
        )..where((t) => t.deletedAt.isNull())).get();

        // بناء خريطة مصروفات الرواتب: (employeeId, hotelDayKey) → List<Expense>
        final expenseMap = <String, List<Expense>>{};
        for (final exp in salaryTypeExpenses) {
          final dayKey =
              HotelTimeEngine.resolveHotelDayKey(
                storedHotelDayKey: exp.hotelDayKey,
                date: exp.date,
              ) ??
              _extractDatePart(exp.date);
          final key = '${exp.relatedId}_$dayKey';
          expenseMap.putIfAbsent(key, () => []).add(exp);
        }

        // جلب الموظفين لبناء خريطة id → localUuid (لـ employeeUuid في outbox)
        final employees = await (db.select(
          db.employees,
        )..where((t) => t.deletedAt.isNull())).get();
        final empUuidMap = <int, String>{};
        for (final emp in employees) {
          empUuidMap[emp.id] = emp.localUuid;
        }

        // ✅ تحسين: جمع كل التحديثات ثم تنفيذها كدفقة واحدة
        final dbUpdates =
            <({int id, String newReason, int matchedExpId, int version})>[];
        final customSqlUpdates = <({int id, int expenseId})>[];

        for (final sw in withdrawals) {
          // تخطي السحوبات المباشرة (ليس لها مصروف مقابل)
          if (sw.reason != null &&
              sw.reason!.startsWith('direct_withdrawal_')) {
            continue;
          }

          // تخطي السحوبات المرتبطة بالفعل
          final hasExpRef =
              sw.reason != null && RegExp(r'exp_(\d+)').hasMatch(sw.reason!);
          if (hasExpRef) continue;

          // البحث عن مصروف مطابق
          final swDayKey =
              HotelTimeEngine.resolveHotelDayKey(
                storedHotelDayKey: sw.hotelDayKey,
                date: sw.withdrawDate,
              ) ??
              _extractDatePart(sw.withdrawDate);
          final key = '${sw.employeeId}_$swDayKey';
          final candidates = expenseMap[key];
          if (candidates == null || candidates.isEmpty) continue;

          // مطابقة بالمبلغ مع tolerance
          Expense? matched;
          for (final exp in candidates) {
            if ((exp.amount - sw.amount.abs()).abs() <= 0.5) {
              matched = exp;
              break;
            }
          }
          if (matched == null) continue;

          // تسجيل التحديثات للتنفيذ الدفعي — matched مضمون non-null هنا
          final matchedId = matched.id;
          final newReason = 'exp_$matchedId';
          dbUpdates.add((
            id: sw.id,
            newReason: newReason,
            matchedExpId: matchedId,
            version: sw.version,
          ));
          customSqlUpdates.add((id: sw.id, expenseId: matchedId));

          // تسجيل عنصر outbox
          final now = Time.nowEpoch();
          final empUuid = empUuidMap[sw.employeeId];
          outboxItems.add(<String, dynamic>{
            'entity': 'salary_withdrawals',
            'op': 'update',
            'localUuid': sw.localUuid,
            'serverId': sw.serverId,
            'payload': <String, dynamic>{
              'employeeId': sw.employeeId,
              'amount': sw.amount,
              'reason': newReason,
              'expenseId': matchedId,
              'withdrawDate': sw.withdrawDate,
              'hotelDayKey': sw.hotelDayKey ?? swDayKey,
              'withdrawalType': sw.withdrawalType,
              'description': sw.description,
              'lastModified': now,
              if (empUuid != null) 'employeeUuid': empUuid,
            },
            'clientTs': now,
          });

          step2Fixed++;
          dlog(
            () =>
                '  🔗 ربط سحب راتب قديم: sw.id=${sw.id} → expense.id=$matchedId '
                '(موظف=${sw.employeeId}, يوم=$swDayKey, مبلغ=${sw.amount})',
          );
        }

        // ✅ تنفيذ التحديثات + expense_id + mergeBatch في معاملة واحدة
        if (dbUpdates.isNotEmpty) {
          final now = Time.nowEpoch();
          await db.transaction(() async {
            for (final item in dbUpdates) {
              await (db.update(
                db.salaryWithdrawals,
              )..where((t) => t.id.equals(item.id))).write(
                SalaryWithdrawalsCompanion(
                  reason: d.Value(item.newReason),
                  updatedAt: d.Value(now),
                  lastModified: d.Value(now),
                  version: d.Value(item.version + 1),
                ),
              );
            }

            try {
              for (final item in customSqlUpdates) {
                await db.customStatement(
                  'UPDATE salary_withdrawals SET expense_id = ? WHERE id = ?',
                  [item.expenseId, item.id],
                );
              }
            } catch (_) {
              // العمود قد لا يكون موجوداً
            }

            await outboxDao.mergeBatch(outboxItems);
          });
        }
      } catch (e) {
        dwarn(() => '  ⚠️ fixExpenseWithdrawalLinks step2: $e');
      }

      final total = step1Fixed + step2Fixed;
      if (total > 0) {
        dlog(
          () =>
              '  🔗 expense_withdrawal_links: تم إصلاح $total سجل '
              '(step1=$step1Fixed, step2=$step2Fixed, outbox=${outboxItems.length})',
        );
      }
      return total;
    } catch (e) {
      dwarn(() => '  ⚠️ expense_withdrawal_links: خطأ $e');
      return 0;
    }
  }

  /// هل نوع المصروف مرتبط بالرواتب
  static bool _isSalaryType(String type) {
    const salaryKeywords = [
      'رواتب',
      'سحب راتب',
      'سحب من الراتب',
      'خصم راتب',
      'خصم من الراتب',
    ];
    for (final keyword in salaryKeywords) {
      if (type.contains(keyword)) return true;
    }
    return false;
  }

  /// استخراج جزء التاريخ فقط (yyyy-MM-dd) من سلسلة نصية
  static String _extractDatePart(String dateStr) {
    final trimmed = dateStr.trim();
    if (trimmed.length >= 10) {
      return trimmed.substring(0, 10);
    }
    return trimmed;
  }

  ///
  /// **المشكلة:**
  /// السجلات القديمة على Appwrite Cloud لا تحتوي على employeeUuid،
  /// مما يمنع حل FK الموظف عبر الأجهزة المختلفة.
  /// عند المزامنة من جهاز آخر، يتم تخطي السجل كـ "يتيم"
  /// لأن حل FK يعتمد على employeeUuid أولاً.
  ///
  /// **الحل:**
  /// نبحث عن سجلات salary_withdrawals التي لا يوجد لها outbox
  /// مرتبط (أي سبق رفعها)، ونعيد رفعها مع employeeUuid.
  /// لكن هذه الطريقة معقدة — بدلاً من ذلك، نحدث السجل محلياً
  /// لزيادة version، مما يضمن رفعه في المزامنة التالية مع employeeUuid.
  Future<int> _fixSalaryWithdrawalsEmployeeUuid(AppDatabase db) async {
    try {
      // جلب الموظفين لبناء خريطة id → localUuid
      final employees = await (db.select(
        db.employees,
      )..where((t) => t.deletedAt.isNull())).get();
      final empUuidMap = <int, String>{};
      for (final emp in employees) {
        empUuidMap[emp.id] = emp.localUuid;
      }

      // جلب سجلات salary_withdrawals النشطة
      final rows = await (db.select(
        db.salaryWithdrawals,
      )..where((t) => t.deletedAt.isNull())).get();

      const int fixed = 0;
      for (final _ in rows) {
        // لا نحتاج إصلاح employeeUuid محلياً لأن SQLite لا يخزنه
        // لكن نحتاج التأكد أن outbox سيرفعه مع employeeUuid
        // هذا يتم تلقائياً في _processSalaryWithdrawalEntry
        // الذي يضيف employeeUuid من جدول employees
        // لذلك لا نحتاج أي إصلاح محلي هنا
      }
      return fixed;
    } catch (e) {
      dwarn(() => '  ⚠️ salary_withdrawals employeeUuid: خطأ $e');
      return 0;
    }
  }

  /// إصلاح payments
  /// ✅ تحسين أداء: batch + mergeBatch
  Future<int> _fixPayments(AppDatabase db) async {
    try {
      final rows = await (db.select(
        db.payments,
      )..where((t) => t.deletedAt.isNull())).get();
      final toFix =
          <({int id, String localUuid, String correctKey, int version})>[];
      for (final row in rows) {
        if (row.paymentDate.isEmpty) continue;
        final String correctKey;
        try {
          correctKey = computeCorrectHotelDayKey(row.paymentDate);
        } on FormatException {
          continue; // تاريخ غير صالح — لا يُخمَّن اليوم الحالي
        }
        if (row.hotelDayKey != correctKey) {
          toFix.add((
            id: row.id,
            localUuid: row.localUuid,
            correctKey: correctKey,
            version: row.version,
          ));
        }
      }
      if (toFix.isEmpty) return 0;

      await db.transaction(() async {
        for (final item in toFix) {
          await (db.update(
            db.payments,
          )..where((t) => t.id.equals(item.id))).write(
            PaymentsCompanion(
              hotelDayKey: d.Value(item.correctKey),
              version: d.Value(item.version + 1),
            ),
          );
        }

        final outboxDao = OutboxDao(db);
        final now = Time.nowEpoch();
        await outboxDao.mergeBatch(
          toFix
              .map(
                (item) => <String, dynamic>{
                  'entity': 'payments',
                  'op': 'update',
                  'localUuid': item.localUuid,
                  'payload': <String, dynamic>{'hotelDayKey': item.correctKey},
                  'clientTs': now,
                },
              )
              .toList(),
        );
      });

      dlog(() => '  📋 payments: تم إصلاح ${toFix.length} سجل');
      return toFix.length;
    } catch (e) {
      dwarn(() => '  ⚠️ payments: خطأ $e');
      return 0;
    }
  }

  /// إصلاح booking_nights محلياً فقط (ليالي مشتقة بلا outbox).
  Future<int> _fixBookingNights(AppDatabase db) async {
    try {
      final rows = await db.select(db.bookingNights).get();
      final toFix =
          <({int id, String localUuid, String correctKey, int version})>[];
      for (final row in rows) {
        if (row.nightStart.isEmpty) continue;
        final String correctKey;
        try {
          correctKey = computeCorrectHotelDayKey(row.nightStart);
        } on FormatException {
          continue; // تاريخ غير صالح — لا يُخمَّن اليوم الحالي
        }
        if (row.hotelDayKey != correctKey) {
          toFix.add((
            id: row.id,
            localUuid: row.localUuid,
            correctKey: correctKey,
            version: row.version,
          ));
        }
      }
      if (toFix.isEmpty) return 0;

      // الليالي مشتقة تُبنى محلياً على كل جهاز بهويات حتمية
      // (مطابقة Kotlin) — تُصلح محلياً فقط وبلا outbox أبداً؛
      // OutboxDao يرفض booking_nights أصلاً.
      await db.transaction(() async {
        for (final item in toFix) {
          await (db.update(
            db.bookingNights,
          )..where((t) => t.id.equals(item.id))).write(
            BookingNightsCompanion(
              hotelDayKey: d.Value(item.correctKey),
              version: d.Value(item.version + 1),
            ),
          );
        }
      });

      dlog(() => '  📋 booking_nights: تم إصلاح ${toFix.length} سجل');
      return toFix.length;
    } catch (e) {
      dwarn(() => '  ⚠️ booking_nights: خطأ $e');
      return 0;
    }
  }

  /// إصلاح salary_payments
  /// ✅ تحسين أداء: batch + mergeBatch
  Future<int> _fixSalaryPayments(AppDatabase db) async {
    try {
      final rows = await db.select(db.salaryPayments).get();
      final toFix =
          <({int id, String localUuid, String correctKey, int version})>[];
      for (final row in rows) {
        if (row.paymentDateIso.isEmpty) continue;
        final String correctKey;
        try {
          correctKey = computeCorrectHotelDayKey(row.paymentDateIso);
        } on FormatException {
          continue; // تاريخ غير صالح — لا يُخمَّن اليوم الحالي
        }
        if (row.hotelDayKey != correctKey) {
          toFix.add((
            id: row.id,
            localUuid: row.localUuid,
            correctKey: correctKey,
            version: row.version,
          ));
        }
      }
      if (toFix.isEmpty) return 0;

      await db.transaction(() async {
        for (final item in toFix) {
          await (db.update(
            db.salaryPayments,
          )..where((t) => t.id.equals(item.id))).write(
            SalaryPaymentsCompanion(
              hotelDayKey: d.Value(item.correctKey),
              version: d.Value(item.version + 1),
            ),
          );
        }

        final outboxDao = OutboxDao(db);
        final now = Time.nowEpoch();
        await outboxDao.mergeBatch(
          toFix
              .map(
                (item) => <String, dynamic>{
                  'entity': 'salary_payments',
                  'op': 'update',
                  'localUuid': item.localUuid,
                  'payload': <String, dynamic>{'hotelDayKey': item.correctKey},
                  'clientTs': now,
                },
              )
              .toList(),
        );
      });

      dlog(() => '  📋 salary_payments: تم إصلاح ${toFix.length} سجل');
      return toFix.length;
    } catch (e) {
      dwarn(() => '  ⚠️ salary_payments: خطأ $e');
      return 0;
    }
  }

  /// إصلاح payment_voids
  /// ✅ تحسين أداء: batch + mergeBatch
  Future<int> _fixPaymentVoids(AppDatabase db) async {
    try {
      final rows = await db.select(db.paymentVoids).get();
      final toFix =
          <({int id, String localUuid, String correctKey, int version})>[];
      for (final row in rows) {
        if (row.voidedAtIso.isEmpty) continue;
        final String correctKey;
        try {
          correctKey = computeCorrectHotelDayKey(row.voidedAtIso);
        } on FormatException {
          continue; // تاريخ غير صالح — لا يُخمَّن اليوم الحالي
        }
        if (row.hotelDayKey != correctKey) {
          toFix.add((
            id: row.id,
            localUuid: row.localUuid,
            correctKey: correctKey,
            version: row.version,
          ));
        }
      }
      if (toFix.isEmpty) return 0;

      await db.transaction(() async {
        for (final item in toFix) {
          await (db.update(
            db.paymentVoids,
          )..where((t) => t.id.equals(item.id))).write(
            PaymentVoidsCompanion(
              hotelDayKey: d.Value(item.correctKey),
              version: d.Value(item.version + 1),
            ),
          );
        }

        final outboxDao = OutboxDao(db);
        final now = Time.nowEpoch();
        await outboxDao.mergeBatch(
          toFix
              .map(
                (item) => <String, dynamic>{
                  'entity': 'payment_voids',
                  'op': 'update',
                  'localUuid': item.localUuid,
                  'payload': <String, dynamic>{'hotelDayKey': item.correctKey},
                  'clientTs': now,
                },
              )
              .toList(),
        );
      });

      dlog(() => '  📋 payment_voids: تم إصلاح ${toFix.length} سجل');
      return toFix.length;
    } catch (e) {
      dwarn(() => '  ⚠️ payment_voids: خطأ $e');
      return 0;
    }
  }

  /// إصلاح audit_logs
  /// ✅ تحسين أداء: batch + mergeBatch
  Future<int> _fixAuditLogs(AppDatabase db) async {
    try {
      final rows = await db.select(db.auditLogs).get();
      final toFix =
          <({int id, String localUuid, String correctKey, int version})>[];
      for (final row in rows) {
        if (row.timestampIso.isEmpty) continue;
        final String correctKey;
        try {
          correctKey = computeCorrectHotelDayKey(row.timestampIso);
        } on FormatException {
          continue; // تاريخ غير صالح — لا يُخمَّن اليوم الحالي
        }
        if (row.hotelDayKey != correctKey) {
          toFix.add((
            id: row.id,
            localUuid: row.localUuid,
            correctKey: correctKey,
            version: row.version,
          ));
        }
      }
      if (toFix.isEmpty) return 0;

      await db.transaction(() async {
        for (final item in toFix) {
          await (db.update(
            db.auditLogs,
          )..where((t) => t.id.equals(item.id))).write(
            AuditLogsCompanion(
              hotelDayKey: d.Value(item.correctKey),
              version: d.Value(item.version + 1),
            ),
          );
        }

        // ✅ (2026-08-30) audit_logs مستبعد من مزامنة Appwrite
        // (SyncConstants.auditLogsSyncEnabled = false) — لا نُنشئ مدخلات
        // outbox له إطلاقاً لتفادي تراكم مدخلات لن تُرفع أبداً.
        if (SyncConstants.auditLogsSyncEnabled) {
          final outboxDao = OutboxDao(db);
          final now = Time.nowEpoch();
          await outboxDao.mergeBatch(
            toFix
                .map(
                  (item) => <String, dynamic>{
                    'entity': 'audit_logs',
                    'op': 'update',
                    'localUuid': item.localUuid,
                    'payload': <String, dynamic>{
                      'hotelDayKey': item.correctKey,
                    },
                    'clientTs': now,
                  },
                )
                .toList(),
          );
        }
      });

      dlog(() => '  📋 audit_logs: تم إصلاح ${toFix.length} سجل');
      return toFix.length;
    } catch (e) {
      dwarn(() => '  ⚠️ audit_logs: خطأ $e');
      return 0;
    }
  }
}
