import 'dart:async';

import 'package:drift/drift.dart' as d;

import '../../utils/hotel_time_engine.dart';
import '../../utils/time.dart';
import '../auth_local_store.dart';
import '../auto_backup_manager.dart';
import '../crashlytics_service.dart';
import '../daos/expenses_dao.dart';
import '../daos/outbox_dao.dart';
import '../local_db.dart';
import '../salary_expense_classifier.dart';
import '../telegram/telegram_notification_service.dart';
import '../telegram/whatsapp_notification_service.dart';

class ExpensesRepository {
  ExpensesRepository(this.db) {
    outbox = OutboxDao(db);
    dao = ExpensesDao(db, outbox);
  }
  final AppDatabase db;
  late final OutboxDao outbox;
  late final ExpensesDao dao;

  Stream<List<Expense>> watchAll() => dao.watchList();
  Stream<List<Expense>> watchByHotelDayKey(String hotelDayKey) =>
      dao.watchByHotelDayKey(hotelDayKey);
  Stream<Expense?> watchOne(int id) => dao.watchById(id);
  Future<List<Expense>> listFiltered({
    String? from,
    String? to,
    String? expenseType,
  }) => dao.listFiltered(from: from, to: to, expenseType: expenseType);

  /// البحث المتقدم مع دعم البحث النصي في الوصف ونوع المصروف
  Future<List<Expense>> listWithSearch({
    String? search,
    String? from,
    String? to,
  }) => dao.list(search: search, from: from, to: to);

  /// فلترة بـ hotelDayKey مع دعم البحث النصي — الطريقة الدقيقة
  Future<List<Expense>> listFilteredByHotelDay({
    String? fromHotelDay,
    String? toHotelDay,
    String? expenseType,
    String? search,
    bool excludeAdvance = false,
  }) => dao.listFilteredByHotelDay(
    fromHotelDay: fromHotelDay,
    toHotelDay: toHotelDay,
    expenseType: expenseType,
    search: search,
    excludeAdvance: excludeAdvance,
  );

  /// مصروف عائلة الرواتب (سلفة/سحب/خصم/تسديد) = سحب موظف ببوابة
  /// employees.withdraw الصريح أو المدير — حارس مستودع يغطي شاشة
  /// المصروفات وشاشة الموظفين معاً فلا التفاف. المصروفات
  /// المولّدة تلقائياً (أقساط) خارج هذا الحارس.
  Future<void> _requireWithdrawIfSalaryType(String? expenseType) async {
    final type = (expenseType ?? '').trim();
    if (type.isEmpty) return;
    final isSalaryFamily =
        SalaryExpenseClassifier.isSalaryCashOut(type) ||
        SalaryExpenseClassifier.isSalaryDeduction(type) ||
        SalaryExpenseClassifier.isLoanRepayment(type);
    if (!isSalaryFamily) return;
    await AuthLocalStore().requireSessionPermission(
      'employees',
      'withdraw',
      'ليست لديك صلاحية سلفة / سحب الموظفين — راجع مدير النظام',
    );
  }

  Future<int> create({
    required String expenseType,
    required String description,
    required double amount,
    required String date,
    int? relatedId,
    String? hotelDayKey,
    // ✅ التوصية 1: اكتب employeeUuid وقت الإنشاء (وليس فقط وقت الرفع).
    // يجعل كل مصروف راتب جديد محمولاً فورًا حتى قبل المزامنة، ويُغلق خطر #1
    // (employeeUuid لا يُكتب إلا وقت الرفع). الحقن وقت الرفع يبقى كشبكة أمان
    // للسجلات القديمة التي أُنشئت قبل هذا الإصلاح.
    String? employeeUuid,
  }) async {
    await _requireWithdrawIfSalaryType(expenseType);
    try {
      final normalizedDate = Time.safeIsoToDateString(date);
      // التاريخ الذي يحمل وقتاً يحدد يومه الفندقي الحقيقي. أما التاريخ
      // التقويمي فقط فهو اختيار مستخدم لليوم نفسه ويعامل عند 14:01.
      final effectiveHotelDayKey =
          hotelDayKey ??
          _hotelDayKeyForExpenseDate(
            sourceDate: date,
            calendarDate: normalizedDate,
          );
      final result = await dao.insertOne(
        ExpensesCompanion(
          expenseType: d.Value(expenseType),
          relatedId: d.Value(relatedId),
          description: d.Value(description),
          amount: d.Value(amount),
          date: d.Value(normalizedDate),
          hotelDayKey: d.Value(effectiveHotelDayKey),
          employeeUuid: employeeUuid != null && employeeUuid.isNotEmpty
              ? d.Value(employeeUuid)
              : const d.Value.absent(),
        ),
      );
      unawaited(
        AutoBackupManager.instance.onDataChange(
          'expenses',
          'INSERT',
          recordData: {'amount': amount},
        ),
      );
      unawaited(
        WhatsAppNotificationService.instance.notifyNewExpense(
          category: expenseType,
          amount: amount,
          description: description,
        ),
      );
      unawaited(
        TelegramNotificationService.instance.notifyNewExpense(
          category: expenseType,
          amount: amount,
          description: description,
        ),
      );
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'ExpensesRepository',
        action: 'create',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.fatal,
        extra: {'expenseType': expenseType, 'amount': '$amount'},
      );
      rethrow;
    }
  }

  /// إنشاء مصروف مُولّد تلقائياً (سلفة مقسطة / خصم من الراتب)
  Future<int> createAutoGenerated({
    required String expenseType,
    required String description,
    required double amount,
    required String date,
    int? relatedId,
    String? employeeUuid,
  }) async {
    try {
      final normalizedDate = Time.safeIsoToDateString(date);
      final hotelDayKey = _hotelDayKeyForExpenseDate(
        sourceDate: date,
        calendarDate: normalizedDate,
      );
      final result = await dao.insertOne(
        ExpensesCompanion(
          expenseType: d.Value(expenseType),
          relatedId: d.Value(relatedId),
          employeeUuid: employeeUuid != null && employeeUuid.trim().isNotEmpty
              ? d.Value(employeeUuid.trim())
              : const d.Value.absent(),
          description: d.Value(description),
          amount: d.Value(amount),
          date: d.Value(normalizedDate),
          hotelDayKey: d.Value(hotelDayKey),
          isAutoGenerated: const d.Value(true),
        ),
      );
      unawaited(
        AutoBackupManager.instance.onDataChange(
          'expenses',
          'INSERT',
          recordData: {'amount': amount, 'isAutoGenerated': true},
        ),
      );
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'ExpensesRepository',
        action: 'createAutoGenerated',
        error: e,
        stackTrace: stack,
        severity: CrashlyticsSeverity.fatal,
        extra: {'expenseType': expenseType, 'amount': '$amount'},
      );
      rethrow;
    }
  }

  Future<int> update(
    int id, {
    String? expenseType,
    int? relatedId,
    String? description,
    double? amount,
    String? date,
    String? hotelDayKey,
    // ✅ التوصية 1: اكتب employeeUuid وقت التعديل أيضًا.
    // - مرّر قيمة (غير فارغة) لتعيين employeeUuid.
    // - مرّر سلسلة فارغة '' لمسح employeeUuid (عند التحويل من راتب إلى غير راتب).
    // - مرّر null لترك القيمة الحالية دون تغيير (سلوك التوافق للخلف).
    String? employeeUuid,
    bool originIsServer = false,
  }) async {
    final existing = await dao.getById(id);
    if (!originIsServer) {
      // تعديل مصروف راتب قائم (ولو بلا تغيير نوع) أو تحويل مصروف
      // إلى راتب: نفس البوابة. التحويل بعيداً عن الراتب مسموح.
      final effectiveType = expenseType ?? existing?.expenseType;
      await _requireWithdrawIfSalaryType(effectiveType);
    }
    try {
      final normalizedDate = date != null
          ? Time.safeIsoToDateString(date)
          : null;
      // إعادة حسم hotelDayKey (نظير Kotlin 7a886f6): الوارد غير
      // الفارغ يُقبل إن لم يتغير التاريخ أو تغيّر المفتاح عن القديم؛
      // وإلا يُشتق من التاريخ الجديد بحدّ 14:01، فلا يلتصق مفتاح
      // قديم بتاريخ جديد ولا يُكتب "" فارغ. null = القديم، و"" =
      // إعادة حسم صريحة.
      final oldKey = existing?.hotelDayKey?.trim();
      final incoming = (hotelDayKey ?? oldKey)?.trim();
      final dateChanged =
          normalizedDate != null && normalizedDate != existing?.date;
      final effectiveHotelDayKey =
          (incoming != null &&
              incoming.isNotEmpty &&
              (!dateChanged || incoming != oldKey))
          ? incoming
          : date != null
          ? _hotelDayKeyForExpenseDate(
              sourceDate: date,
              calendarDate: normalizedDate!,
            )
          : (oldKey != null && oldKey.isNotEmpty)
          ? oldKey
          : HotelTimeEngine.resolveHotelDayKey(
                  storedHotelDayKey: null,
                  date: existing?.date ?? '',
                ) ??
                HotelTimeEngine.getHotelDayKey();
      final result = await dao.updateById(
        id,
        ExpensesCompanion(
          expenseType: expenseType != null
              ? d.Value(expenseType)
              : const d.Value.absent(),
          relatedId: relatedId != null
              ? d.Value(relatedId)
              : const d.Value.absent(),
          description: description != null
              ? d.Value(description)
              : const d.Value.absent(),
          amount: amount != null ? d.Value(amount) : const d.Value.absent(),
          date: normalizedDate != null
              ? d.Value(normalizedDate)
              : const d.Value.absent(),
          hotelDayKey: d.Value(effectiveHotelDayKey),
          // ✅ التوصية 1: employeeUuid — فارغ = مسح، null = لا تغيير.
          employeeUuid: employeeUuid == null
              ? const d.Value.absent()
              : employeeUuid.isEmpty
              ? const d.Value(null)
              : d.Value(employeeUuid),
        ),
        originIsServer: originIsServer,
      );
      if (result > 0) {
        unawaited(
          AutoBackupManager.instance.onDataChange(
            'expenses',
            'UPDATE',
            recordData: {'id': id},
          ),
        );
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'ExpensesRepository',
        action: 'update',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  Future<int> delete(int id) async {
    try {
      final result = await dao.softDelete(id);
      if (result > 0) {
        unawaited(
          AutoBackupManager.instance.onDataChange(
            'expenses',
            'DELETE',
            recordData: {'id': id},
          ),
        );
      }
      return result;
    } catch (e, stack) {
      await CrashlyticsService.instance.recordScreenError(
        screen: 'ExpensesRepository',
        action: 'delete',
        error: e,
        stackTrace: stack,
        extra: {'id': '$id'},
      );
      rethrow;
    }
  }

  // دوال النسخ الاحتياطي

  /// تصدير بيانات المصروفات
  Future<Map<String, dynamic>> exportData() async {
    final expensesData = await dao.exportToJson();
    final recordCount = await dao.getRecordCount();

    return {'data': expensesData, 'count': recordCount, 'entity': 'expenses'};
  }

  /// استيراد بيانات المصروفات
  Future<void> importData(Map<String, dynamic> data) async {
    if (data.containsKey('data') && data['data'] is List) {
      await dao.importFromJson(
        List<Map<String, dynamic>>.from(data['data'] as List),
      );
    }
  }

  /// مسح جميع البيانات
  Future<void> clearAllData() async {
    await dao.clearAllData();
  }

  /// الحصول على إجمالي عدد السجلات
  Future<int> getRecordCount() async {
    return dao.getRecordCount();
  }

  /// مسند يوم فندقي واحد للمصروفات: المفتاح المخزّن يغلب، والقديم
  /// بلا مفتاح (NULL/فارغ) يُشتق من وقت التسجيل بحدّ 14:01 — تاريخ
  /// بلا وقت هو مفتاح يومه، والطابع الكامل ضمن [14:01، 14:01 التالي)
  /// مع تحويل طوابع Z/offset إلى جدار الفندق (+3).
  String _hotelDayExpensePredicate() =>
      "(hotel_day_key = ? OR ((hotel_day_key IS NULL OR TRIM(hotel_day_key) = '') "
      'AND ((LENGTH(TRIM(date)) <= 10 AND SUBSTR(TRIM(date), 1, 10) = ?) '
      'OR (LENGTH(TRIM(date)) > 10 '
      'AND ${_expenseHotelDateTimeExpr()} >= datetime(?) '
      'AND ${_expenseHotelDateTimeExpr()} < datetime(?)))))';

  String _expenseHotelDateTimeExpr() =>
      '(CASE '
      "WHEN TRIM(date) GLOB '*Z' "
      "OR TRIM(date) GLOB '*[+-][0-9][0-9]:[0-9][0-9]' "
      "THEN datetime(replace(TRIM(date), ' ', 'T'), '+3 hours') "
      "ELSE datetime(replace(TRIM(date), ' ', 'T')) END)";

  List<d.Variable<Object>> _hotelDayExpenseVariables(String hotelDayKey) => [
    d.Variable.withString(hotelDayKey),
    d.Variable.withString(hotelDayKey),
    d.Variable.withString(Time.hotelDayStartIso(hotelDayKey)),
    d.Variable.withString(Time.hotelDayEndIso(hotelDayKey)),
  ];

  /// إجمالي مصروفات يوم فندقي محدد ([date] مفتاح يوم فندقي).
  Future<double> getTotalByDate(String date) => getTotalByHotelDayKey(date);

  Future<double> getTotalByHotelDayKey(String hotelDayKey) async {
    final result = await db
        .customSelect(
          'SELECT COALESCE(SUM(amount), 0.0) AS total FROM expenses '
          'WHERE deleted_at IS NULL AND ${_hotelDayExpensePredicate()}',
          variables: _hotelDayExpenseVariables(hotelDayKey),
          readsFrom: {db.expenses},
        )
        .getSingle();
    return (result.data['total'] as num).toDouble();
  }

  /// مراقبة إجمالي المصروفات ليوم فندقي محدد عبر SQL SUM() — أداء أفضل
  /// من تحميل جميع المصروفات ثم جمعها في Dart. يُحدَّث تلقائياً عند أي تغيير
  /// في جدول المصروفات بفضل Stream من Drift customSelectStream.
  Stream<double> watchTotalByHotelDayKey(String hotelDayKey) {
    return db
        .customSelect(
          'SELECT COALESCE(SUM(amount), 0.0) AS total FROM expenses '
          'WHERE deleted_at IS NULL AND ${_hotelDayExpensePredicate()}',
          variables: _hotelDayExpenseVariables(hotelDayKey),
          readsFrom: {db.expenses},
        )
        .watchSingle()
        .map((result) => (result.data['total'] as num).toDouble());
  }

  /// تعبئة hotelDayKey للمصروفات القديمة الفارغة فقط، مشتقًا من وقت
  /// التسجيل بحدّ 14:01. المفتاح المخزّن يغلب دائمًا ولا يُستبدل.
  Future<int> backfillHotelDayKeys() async {
    final allExpenses = await dao.list(includeDeleted: true);
    final toFix = <({int id, String localUuid, String correctKey})>[];
    for (final expense in allExpenses) {
      if ((expense.hotelDayKey ?? '').trim().isNotEmpty) continue;
      final correctKey = HotelTimeEngine.resolveHotelDayKey(
        storedHotelDayKey: null,
        date: expense.date,
      );
      if (correctKey == null) continue;
      toFix.add((
        id: expense.id,
        localUuid: expense.localUuid,
        correctKey: correctKey,
      ));
    }
    if (toFix.isEmpty) return 0;

    await db.transaction(() async {
      for (final item in toFix) {
        await (db.update(db.expenses)..where((t) => t.id.equals(item.id)))
            .write(ExpensesCompanion(hotelDayKey: d.Value(item.correctKey)));
      }

      await outbox.mergeBatch(
        toFix
            .map(
              (item) => <String, dynamic>{
                'entity': 'expenses',
                'op': 'update',
                'localUuid': item.localUuid,
                'payload': <String, dynamic>{'hotelDayKey': item.correctKey},
                'clientTs': Time.nowEpoch(),
              },
            )
            .toList(),
      );
    });

    return toFix.length;
  }

  /// يشتق مفتاح اليوم الفندقي من وقت العملية متى كان متاحاً.
  static String _hotelDayKeyForExpenseDate({
    required String sourceDate,
    required String calendarDate,
  }) {
    final source = sourceDate.trim();
    final hasTime =
        source.contains('T') ||
        RegExp(r'^\d{4}-\d{2}-\d{2}\s+\d').hasMatch(source);
    if (hasTime) {
      return HotelTimeEngine.getHotelDayKeyFromIso(source);
    }
    return _hotelDayKeyFromCalendarDate(calendarDate);
  }

  /// حساب مفتاح اليوم الفندقي من تاريخ تقويمي (بدون وقت)
  ///
  /// المنتقي يعطي تاريخاً بدون وقت مثل "2026-05-19".
  /// إذا مررناه مباشرة لـ HotelTimeEngine.getHotelDayKeyFromIso،
  /// يُفسَّر كمنتصف الليل (00:00:00) وهو قبل 14:00، فيُعطي اليوم السابق خطأً.
  ///
  /// الحل: نمرّر 14:01:00 لضمان أن التاريخ التقويمي يُعطي نفس اليوم الفندقي.
  /// هذا يطابق منطق _hotelDayKeyFromDate في expenses_list.dart
  static String _hotelDayKeyFromCalendarDate(String calendarDate) {
    try {
      final parts = calendarDate.split('-');
      if (parts.length != 3) {
        return HotelTimeEngine.getHotelDayKey();
      }
      final year = int.tryParse(parts[0]) ?? 1;
      final month = int.tryParse(parts[1]) ?? 1;
      final day = int.tryParse(parts[2]) ?? 1;
      return HotelTimeEngine.getHotelDayKey(
        dateTime: DateTime(year, month, day, 14, 1),
      );
    } catch (_) {
      return HotelTimeEngine.getHotelDayKey();
    }
  }
}
