// ignore_for_file: comment_references
import 'dart:async';

import 'package:drift/drift.dart';

import '../../utils/expense_search.dart';
import '../../utils/hotel_time_engine.dart';
import '../../utils/id.dart';
import '../../utils/time.dart';
import '../adapters/adapter_registry.dart';
import '../adapters/source.dart';
import '../appwrite_sync_manager.dart';
import '../fcm_sender.dart';
import '../local_db.dart';
import '../sync_core/optimistic_lock_helper.dart';
import 'outbox_dao.dart';

part 'expenses_dao.g.dart';

@DriftAccessor(tables: [Expenses])
class ExpensesDao extends DatabaseAccessor<AppDatabase>
    with _$ExpensesDaoMixin, OptimisticLockDaoMixin<Expenses, Expense> {
  ExpensesDao(super.db, this.outboxDao, [AdapterRegistry? a])
    : adapters = a ?? AdapterRegistry.instance;
  final OutboxDao outboxDao;
  final AdapterRegistry adapters;

  Future<List<Expense>> list({
    String? search,
    String? from,
    String? to,
    bool includeDeleted = false,
    int? limit,
    int? offset,
  }) async {
    final q = select(expenses);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    if (from != null && to != null) {
      q.where(
        (t) =>
            t.date.isBiggerOrEqualValue(from) &
            t.date.isSmallerOrEqualValue(to),
      );
    }
    final rows = (await q.get())
        .where((e) => _matchesSearch(e, search))
        .toList(growable: false);
    if (limit == null) return rows;
    final start = (offset ?? 0).clamp(0, rows.length);
    return rows.skip(start).take(limit).toList(growable: false);
  }

  /// بحث المصروفات بعقده الموحّد (utils/expense_search.dart) — نفس
  /// العقد الذي يطبّقه تقرير المصروفات على صفوفه المعروضة/المصدَّرة.
  static bool _matchesSearch(Expense e, String? search) =>
      ExpenseSearchQuery.parse(search).matches(
        text: '${e.description} ${e.expenseType}',
        dateText: '${e.date} ${e.hotelDayKey ?? ''}',
        amount: e.amount,
      );

  Future<List<Expense>> listFiltered({
    String? from,
    String? to,
    String? expenseType,
    bool includeDeleted = false,
    int? limit,
    int? offset,
  }) async {
    final q = select(expenses);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }

    if (from != null) {
      q.where((t) => t.date.isBiggerOrEqualValue(from));
    }
    if (to != null) {
      q.where((t) => t.date.isSmallerOrEqualValue(to));
    }
    if (expenseType != null && expenseType.isNotEmpty) {
      // ✅ إصلاح: توسيع فلتر 'رواتب' ليشمل أنواع الرواتب المشتقة
      // 'رواتب' → أيضاً 'سحب راتب' و 'خصم من الراتب'
      // لأن المستخدم يختار 'رواتب' لكن البيانات تُحفظ بأنواع مختلفة
      if (expenseType == 'رواتب') {
        q.where(
          (t) => t.expenseType.isIn([
            'رواتب',
            'سحب راتب',
            'سحب من الراتب',
            'خصم راتب',
            'خصم من الراتب',
          ]),
        );
      } else {
        q.where((t) => t.expenseType.equals(expenseType));
      }
    }

    q.orderBy([(t) => OrderingTerm.desc(t.date)]);
    if (limit != null) {
      q.limit(limit, offset: offset);
    }
    return q.get();
  }

  /// فلترة حسب نطاق الأيام الفندقية — الطريقة الصحيحة للتقارير
  ///
  /// على عكس [listFiltered] التي تفلتر بحقل [date] التقويمي
  /// (وتشمل مصروفات الصباح التي تنتمي لليوم الفندقي السابق)،
  /// هذه الدالة تفلتر بحقل [hotelDayKey] وهو المفتاح الصحيح.
  ///
  /// مثال: إذا كان اليوم الفندقي "2026-05-18" والوقت 10:00 صباحاً
  /// فإن listFiltered(from:"2026-05-18") تجلب مصروفات صباح 18 مايو
  /// التي تنتمي لليوم الفندقي 17 مايو — بينما هذه الدالة تجلب فقط
  /// المصروفات التي hotelDayKey فيها بين fromHotelDay و toHotelDay.
  Future<List<Expense>> listFilteredByHotelDay({
    String? fromHotelDay,
    String? toHotelDay,
    String? expenseType,
    String? search,
    bool includeDeleted = false,
    bool excludeAdvance = false,
  }) async {
    final q = select(expenses);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }

    if (fromHotelDay != null) {
      // قيم ISO الزمنية ترتب زمنياً كنص، لذلك شرط النطاق يستوعب أيضاً
      // الصفوف القديمة ذات الساعة مثل "2026-05-19 14:30" بلا LIKE إضافي.
      q.where(
        (t) =>
            (t.hotelDayKey.isNotNull() &
                t.hotelDayKey.equals('').not() &
                t.hotelDayKey.isBiggerOrEqualValue(fromHotelDay)) |
            ((t.hotelDayKey.isNull() | t.hotelDayKey.equals('')) &
                t.date.isBiggerOrEqualValue(fromHotelDay)),
      );
    }
    if (toHotelDay != null) {
      // حد SQL واسع حتى نهاية اليوم الفندقي (14:01 اليوم التالي) حتى
      // لا يسقط مصروف صباح اليوم التالي المنتمي لليوم الفندقي الأخير؛
      // الحسم النهائي في Dart أدناه عبر resolveHotelDayKey.
      q.where(
        (t) =>
            (t.hotelDayKey.isNotNull() &
                t.hotelDayKey.equals('').not() &
                t.hotelDayKey.isSmallerOrEqualValue(toHotelDay)) |
            ((t.hotelDayKey.isNull() | t.hotelDayKey.equals('')) &
                t.date.isSmallerThanValue(Time.hotelDayEndIso(toHotelDay))),
      );
    }
    if (expenseType != null && expenseType.isNotEmpty) {
      // ✅ إصلاح: توسيع فلتر 'رواتب' ليشمل أنواع الرواتب المشتقة
      if (expenseType == 'رواتب') {
        q.where(
          (t) => t.expenseType.isIn([
            'رواتب',
            'سحب راتب',
            'سحب من الراتب',
            'خصم راتب',
            'خصم من الراتب',
          ]),
        );
      } else {
        q.where((t) => t.expenseType.equals(expenseType));
      }
    }
    // البحث يُحسم في الذاكرة بتطبيع عربي فوق مرشحي النطاق (_matchesSearch).
    // ✅ استبعاد السلفة — تسبب تكرار بيانات لأن مبالغها تظهر أيضاً كأقساط خصم
    if (excludeAdvance) {
      q.where((t) => t.expenseType.equals('سلفة').not());
    }

    q.orderBy([(t) => OrderingTerm.desc(t.date)]);
    final rows = (await q.get())
        .where((e) => _matchesSearch(e, search))
        .toList(growable: false);
    if (fromHotelDay == null && toHotelDay == null) return rows;
    // حسم نهائي باليوم الفندقي المحلول: المخزّن يغلب، والقديم بلا
    // مفتاح يُشتق من وقت التسجيل بحدّ 14:01 (صباح اليوم التالي ينتمي
    // لليوم السابق، وصباح يوم البداية ينتمي لما قبله فيُستبعد).
    return rows
        .where((expense) {
          final key = HotelTimeEngine.resolveHotelDayKey(
            storedHotelDayKey: expense.hotelDayKey,
            date: expense.date,
          );
          if (key == null) return false;
          return (fromHotelDay == null || key.compareTo(fromHotelDay) >= 0) &&
              (toHotelDay == null || key.compareTo(toHotelDay) <= 0);
        })
        .toList(growable: false);
  }

  Stream<List<Expense>> watchList({
    bool includeDeleted = false,
    int? limit,
    int offset = 0,
  }) {
    final q = select(expenses);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }
    // ✅ إصلاح PR review: ترتيب deterministic قبل LIMIT
    q.orderBy([
      (t) => OrderingTerm(expression: t.date, mode: OrderingMode.desc),
      (t) => OrderingTerm(expression: t.id, mode: OrderingMode.desc),
    ]);
    if (limit != null) {
      q.limit(limit, offset: offset);
    }
    return q.watch();
  }

  /// مراقبة المصروفات ليوم فندقي محدد (يتحدث فوراً عند الإضافة/التعديل)
  Stream<List<Expense>> watchByHotelDayKey(String hotelDayKey) {
    final q = select(expenses);
    q.where((t) => t.deletedAt.isNull());
    q.where((t) => _hotelDayPredicate(t, hotelDayKey));
    return q.watch().map(
      (rows) => rows
          .where(
            (expense) => HotelTimeEngine.belongsToHotelDay(
              storedHotelDayKey: expense.hotelDayKey,
              date: expense.date,
              hotelDayKey: hotelDayKey,
            ),
          )
          .toList(growable: false),
    );
  }

  /// مسند SQL واسع ليوم فندقي واحد (نظير PaymentsDao): الحسم النهائي
  /// في Dart عبر resolveHotelDayKey.
  Expression<bool> _hotelDayPredicate($ExpensesTable t, String hotelDayKey) {
    final legacyDateMatch =
        t.date.isBiggerOrEqualValue(hotelDayKey) &
        t.date.isSmallerThanValue(Time.hotelDayEndIso(hotelDayKey));
    return t.hotelDayKey.equals(hotelDayKey) |
        ((t.hotelDayKey.isNull() | t.hotelDayKey.equals('')) & legacyDateMatch);
  }

  /// جلب مصروفات يوم فندقي محدد ([date] مفتاح يوم فندقي yyyy-MM-dd).
  Future<List<Expense>> listByDate(
    String date, {
    bool includeDeleted = false,
  }) {
    return listByHotelDayKey(date, includeDeleted: includeDeleted);
  }

  Future<List<Expense>> listByHotelDayKey(
    String hotelDayKey, {
    bool includeDeleted = false,
  }) async {
    final q = select(expenses);
    if (!includeDeleted) {
      q.where((t) => t.deletedAt.isNull());
    }

    q.where((t) => _hotelDayPredicate(t, hotelDayKey));
    final rows = await q.get();
    return rows
        .where(
          (expense) => HotelTimeEngine.belongsToHotelDay(
            storedHotelDayKey: expense.hotelDayKey,
            date: expense.date,
            hotelDayKey: hotelDayKey,
          ),
        )
        .toList(growable: false);
  }

  Future<Expense?> getById(int id) =>
      (select(expenses)..where((t) => t.id.equals(id))).getSingleOrNull();
  Stream<Expense?> watchById(int id) =>
      (select(expenses)..where((t) => t.id.equals(id))).watchSingleOrNull();
  Future<Expense?> getByLocalUuid(String localUuid) => (select(
    expenses,
  )..where((t) => t.localUuid.equals(localUuid))).getSingleOrNull();
  Future<Expense?> getByServerId(String serverId) {
    final parsedServerId = _parseServerId(serverId);
    if (parsedServerId == null) {
      return Future.value();
    }
    return (select(
      expenses,
    )..where((t) => t.serverId.equals(parsedServerId))).getSingleOrNull();
  }

  Future<int> insertOne(
    ExpensesCompanion data, {
    bool originIsServer = false,
  }) async {
    final now = Time.nowEpoch();
    final uu = data.localUuid.present ? data.localUuid.value : IdGen.uuid();
    final comp = data.copyWith(
      localUuid: Value(uu),
      createdAt: Value(now),
      updatedAt: Value(now),
      lastModified: Value(now),
      origin: Value(originIsServer ? 'server' : 'local'),
      deviceId: originIsServer
          ? const Value.absent()
          : Value(AppwriteSyncManager.currentDeviceIdStatic ?? ''),
    );

    // ✅ إصلاح PR review: إخراج FCM خارج transaction
    final id = await db.transaction(() async {
      // ✅ insertReturning: الصف الكامل (بالافتراضيات) من نفس
      // عبارة الإدراج — حمولة outbox بلا SELECT إعادة قراءة.
      final insertedRow = await into(expenses).insertReturning(comp);
      if (!originIsServer) {
        await _mergeOutbox(
          op: 'create',
          localUuid: uu,
          serverId: comp.serverId.present ? comp.serverId.value : null,
          clientTs: now,
          payloadOverride: adapters.expenses.toJsonForSource(
            insertedRow,
            src: Source.appwrite,
          ),
        );
      }
      return insertedRow.id;
    });

    // ✅ FCM: إشعار الأجهزة الأخرى بمصروف جديد (fire-and-forget)
    // بعد نجاح الـ transaction.
    if (!originIsServer && comp.amount.present) {
      unawaited(
        FcmSender().notifyExpenseAdded(
          amount: comp.amount.value,
          expenseType: comp.expenseType.present
              ? comp.expenseType.value
              : 'مصروف',
        ),
      );
    }
    return id;
  }

  Future<int> updateById(
    int id,
    ExpensesCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getById(id);
      if (existing == null) {
        return 0;
      }
      // ✅ إصلاح: عند originIsServer=true، نستخدم lastModified من البيانات الواردة
      // بدلاً من تعيين now، لمنع إعادة رفع البيانات المسحوبة من السيرفر
      final effectiveLastModified = originIsServer
          ? (data.lastModified.present
                ? data.lastModified
                : Value(existing.lastModified))
          : Value(now);
      final comp = data.copyWith(
        updatedAt: Value(now),
        lastModified: effectiveLastModified,
        version: Value(
          originIsServer ? existing.version : existing.version + 1,
        ),
      );
      final rows = await (update(
        expenses,
      )..where((t) => t.id.equals(id))).write(comp);
      if (rows > 0 && !originIsServer) {
        await _mergeOutbox(
          op: 'update',
          localUuid: existing.localUuid,
          serverId: existing.serverId,
          clientTs: now,
          basePayload: existing.toJson(),
        );
      }
      return rows;
    });
  }

  Future<int> updateByLocalUuid(
    String localUuid,
    ExpensesCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getByLocalUuid(localUuid);
      if (existing == null) {
        return 0;
      }
      // ✅ إصلاح: عند originIsServer=true، نستخدم lastModified من البيانات الواردة
      // بدلاً من تعيين now، لمنع إعادة رفع البيانات المسحوبة من السيرفر
      final effectiveLastModified = originIsServer
          ? (data.lastModified.present
                ? data.lastModified
                : Value(existing.lastModified))
          : Value(now);
      final comp = data.copyWith(
        updatedAt: Value(now),
        lastModified: effectiveLastModified,
        version: Value(
          originIsServer ? existing.version : existing.version + 1,
        ),
      );
      final rows = await (update(
        expenses,
      )..where((t) => t.localUuid.equals(localUuid))).write(comp);
      if (rows > 0 && !originIsServer) {
        await _mergeOutbox(
          op: 'update',
          localUuid: existing.localUuid,
          serverId: existing.serverId,
          clientTs: now,
          basePayload: existing.toJson(),
        );
      }
      return rows;
    });
  }

  Future<int> updateByServerId(
    String? serverId,
    ExpensesCompanion data, {
    bool originIsServer = false,
  }) async {
    return db.transaction(() async {
      final parsedServerId = _parseServerId(serverId);
      if (parsedServerId == null) {
        return 0;
      }
      final now = Time.nowEpoch();
      final existing = await (select(
        expenses,
      )..where((t) => t.serverId.equals(parsedServerId))).getSingleOrNull();
      if (existing == null) {
        return 0;
      }
      // ✅ إصلاح: عند originIsServer=true، نستخدم lastModified من البيانات الواردة
      // بدلاً من تعيين now، لمنع إعادة رفع البيانات المسحوبة من السيرفر
      final effectiveLastModified = originIsServer
          ? (data.lastModified.present
                ? data.lastModified
                : Value(existing.lastModified))
          : Value(now);
      final comp = data.copyWith(
        updatedAt: Value(now),
        lastModified: effectiveLastModified,
        version: Value(
          originIsServer ? existing.version : existing.version + 1,
        ),
      );
      final rows = await (update(
        expenses,
      )..where((t) => t.serverId.equals(parsedServerId))).write(comp);
      if (rows > 0 && !originIsServer) {
        await _mergeOutbox(
          op: 'update',
          localUuid: existing.localUuid,
          serverId: existing.serverId,
          clientTs: now,
          basePayload: existing.toJson(),
        );
      }
      return rows;
    });
  }

  Future<int> hardDelete(int id) async {
    return (delete(expenses)..where((t) => t.id.equals(id))).go();
  }

  Future<int> softDelete(int id, {bool originIsServer = false}) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final existing = await getById(id);
      if (existing == null) {
        return 0;
      }
      final rows = await (update(expenses)..where((t) => t.id.equals(id)))
          .write(
            ExpensesCompanion(
              deletedAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      if (rows > 0 && !originIsServer) {
        // ✅ نستخدم 'update' بدلاً من 'delete' لأن softDelete يحدّث deletedAt
        // ولا يحذف المستند من Appwrite — الجهاز الآخر يحتاج رؤية deletedAt
        await _mergeOutbox(
          op: 'update',
          localUuid: existing.localUuid,
          serverId: existing.serverId,
          clientTs: now,
        );
      }
      return rows;
    });
  }

  Future<Map<String, dynamic>?> _payloadForLocalUuid(String localUuid) async {
    final row =
        await (select(expenses)
              ..where((t) => t.localUuid.equals(localUuid))
              ..limit(1))
            .getSingleOrNull();
    if (row == null) {
      return null;
    }
    return adapters.expenses.toJsonForSource(row, src: Source.appwrite);
  }

  Future<void> _mergeOutbox({
    required String op,
    required String localUuid,
    required int clientTs,
    int? serverId,
    Map<String, dynamic>? basePayload,
    Map<String, dynamic>? payloadOverride,
  }) async {
    // ✅ أداء: حمولة جاهزة من صف insertReturning تغني عن إعادة
    // قراءة الصف الذي أُدخل للتو (SELECT لكل insertOne).
    final payload = payloadOverride ?? await _payloadForLocalUuid(localUuid);
    if (payload == null) {
      return;
    }
    await outboxDao.merge(
      entity: 'expenses',
      op: op,
      localUuid: localUuid,
      serverId: serverId,
      payload: payload,
      clientTs: clientTs,
      basePayload: basePayload,
    );
  }

  int? _parseServerId(String? value) {
    if (value == null) {
      return null;
    }
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    return int.tryParse(trimmed);
  }

  // دوال النسخ الاحتياطي

  /// تصدير جميع المصروفات إلى JSON
  Future<List<Map<String, dynamic>>> exportToJson() async {
    final expensesList = await list();
    return expensesList.map((expense) => expense.toJson()).toList();
  }

  /// استيراد المصروفات من JSON
  /// ✅ إصلاح حرج: تغليف العملية بالكامل في transaction لمنع فقدان البيانات
  /// إذا تعطل التطبيق أثناء الاستيراد، البيانات القديمة لا تُحذف إلا بعد
  /// نجاح إدراج جميع البيانات الجديدة
  Future<void> importFromJson(
    List<Map<String, dynamic>> data, {
    bool clearExisting = false,
  }) async {
    await transaction(() async {
      if (clearExisting) {
        await delete(expenses).go();
      }

      for (final expenseJson in data) {
        final expense = Expense.fromJson(expenseJson);
        await into(expenses).insertOnConflictUpdate(
          ExpensesCompanion(
            expenseType: Value(expense.expenseType),
            relatedId: Value(expense.relatedId),
            description: Value(expense.description),
            amount: Value(expense.amount),
            date: Value(expense.date),
            cashTransactionId: Value(expense.cashTransactionId),
            localUuid: Value(expense.localUuid),
            serverId: Value(expense.serverId),
            createdAt: Value(expense.createdAt),
            updatedAt: Value(expense.updatedAt),
            deletedAt: Value(expense.deletedAt),
            lastModified: Value(expense.lastModified),
            version: Value(expense.version),
            origin: Value(expense.origin),
          ),
        );
      }
    });
  }

  /// الحصول على عدد السجلات
  Future<int> getRecordCount() async {
    final query = selectOnly(expenses)..addColumns([expenses.id.count()]);
    final result = await query.getSingle();
    return result.read(expenses.id.count()) ?? 0;
  }

  /// مسح جميع البيانات
  Future<void> clearAllData() async {
    await delete(expenses).go();
  }

  @override
  TableInfo<Expenses, Expense> get optimisticTable => expenses;

  @override
  String get optimisticTableName => 'expenses';

  @override
  GeneratedColumn<String> get optimisticLocalUuid => expenses.localUuid;

  @override
  GeneratedColumn<int> get optimisticVersion => expenses.version;
}
