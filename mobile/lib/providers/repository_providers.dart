import 'dart:async';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/adapters/adapter_registry.dart';
import '../services/auth_local_store.dart';
import '../services/daos/bookings_dao.dart';
import '../services/daos/debts_dao.dart';
import '../services/daos/employees_dao.dart';
import '../services/daos/expenses_dao.dart';
import '../services/daos/outbox_dao.dart';
import '../services/daos/payments_dao.dart';
import '../services/diagnostics/diagnostics_logger.dart';
import '../services/local_db.dart';
import '../services/payment_session_context.dart';
import '../services/repositories/blacklist_repository.dart';
import '../services/repositories/bookings_repository.dart';
import '../services/repositories/cash_repository.dart';
import '../services/repositories/debts_repository.dart';
import '../services/repositories/employees_repository.dart';
import '../services/repositories/expenses_repository.dart';
import '../services/repositories/guest_infos_repository.dart';
import '../services/repositories/inventory_repository.dart';
import '../services/repositories/notes_repository.dart';
import '../services/repositories/payments_repository.dart';
import '../services/repositories/rooms_repository.dart';
import '../services/repositories/salary_withdrawals_repository.dart';
import '../services/repositories/shift_notes_repository.dart';
import '../services/repositories/simple_notes_repository.dart';
import '../services/salary_advance_installments_service.dart';
import '../services/salary_expense_service.dart';
import '../services/sync_guardian.dart';
import '../services/whatsapp_service.dart';
import '../utils/env.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/safe_prefs.dart';
import '../utils/status_utils.dart';
import '../utils/stream_helpers.dart';
// ✅ P2 Performance Fix (2026-08-10): استيراد WeakDeviceOptimizer
// لاستخدام maxListItemsBeforePagination في تقييد القوائم على الأجهزة الضعيفة.
import '../utils/weak_device_optimizer.dart';
import 'auth_provider.dart';

// إضافة Auto Backup Providers
// إضافة Backup Providers
export '../providers/backup_provider.dart';
// ✅ (2026-09-17) أُزيلت تصديرات auto_backup_provider و smart_sync_provider
// — نظام Google Drive محذوف بالكامل بطلب المستخدم.

final syncGuardianProvider = Provider<SyncGuardian>(
  (ref) => SyncGuardian.instance,
);
final syncHealthProvider = StreamProvider<SyncHealthSnapshot>(
  (ref) => ref.watch(syncGuardianProvider).watchHealth(),
);

final diagnosticsLoggerProvider = ChangeNotifierProvider<DiagnosticsLogger>(
  (ref) => DiagnosticsLogger.instance,
);

/// يُستخدم بعد إعادة فتح قاعدة البيانات لبناء كل المزودات المرتبطة بها من جديد.
final databaseGenerationProvider = StateProvider<int>((_) => 0);

final databaseProvider = Provider<AppDatabase>((ref) {
  ref.watch(databaseGenerationProvider);
  return DatabaseManager.instance;
});
final adapterRegistryProvider = Provider<AdapterRegistry>(
  (ref) => AdapterRegistry.instance,
);

final outboxDaoProvider = Provider<OutboxDao>(
  (ref) =>
      OutboxDao(ref.watch(databaseProvider), ref.read(adapterRegistryProvider)),
);
final bookingsDaoProvider = Provider<BookingsDao>(
  (ref) => BookingsDao(
    ref.watch(databaseProvider),
    ref.watch(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);
final paymentsDaoProvider = Provider<PaymentsDao>(
  (ref) => PaymentsDao(
    ref.watch(databaseProvider),
    ref.watch(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);
final expensesDaoProvider = Provider<ExpensesDao>(
  (ref) => ExpensesDao(
    ref.watch(databaseProvider),
    ref.watch(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);
final debtsDaoProvider = Provider<DebtsDao>(
  (ref) => DebtsDao(
    ref.watch(databaseProvider),
    ref.watch(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);
final employeesDaoProvider = Provider<EmployeesDao>(
  (ref) => EmployeesDao(
    ref.watch(databaseProvider),
    ref.watch(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);

final roomsRepoProvider = Provider<RoomsRepository>(
  (ref) => RoomsRepository(ref.watch(databaseProvider)),
);
final bookingsRepoProvider = Provider<BookingsRepository>(
  (ref) => BookingsRepository(ref.watch(databaseProvider)),
);
final employeesRepoProvider = Provider<EmployeesRepository>(
  (ref) => EmployeesRepository(ref.watch(databaseProvider)),
);
final guestInfoRepoProvider = Provider<GuestInfosRepository>(
  (ref) => GuestInfosRepository(ref.watch(databaseProvider)),
);
final expensesRepoProvider = Provider<ExpensesRepository>(
  (ref) => ExpensesRepository(ref.watch(databaseProvider)),
);
final cashRepoProvider = Provider<CashRepository>(
  (ref) => CashRepository(ref.watch(databaseProvider)),
);
final paymentsRepoProvider = Provider<PaymentsRepository>(
  (ref) => PaymentsRepository(ref.watch(databaseProvider)),
);
final debtsRepoProvider = Provider<DebtsRepository>(
  (ref) => DebtsRepository(ref.watch(databaseProvider)),
);
final inventoryRepoProvider = Provider<InventoryRepository>(
  (ref) => InventoryRepository(ref.watch(databaseProvider)),
);

final inventoryItemsProvider = StreamProvider.autoDispose<List<InventoryItem>>(
  (ref) => ref.watch(inventoryRepoProvider).watchActiveItems(),
);

final notesRepoProvider = Provider<NotesRepository>(
  (ref) => NotesRepository(ref.watch(databaseProvider)),
);
final salaryWithdrawalsRepoProvider = Provider<SalaryWithdrawalsRepository>(
  (ref) => SalaryWithdrawalsRepository(ref.watch(databaseProvider)),
);

/// ✅ الخدمة الذرية لمصروفات عائلة الرواتب (§6.1) — المسار الوحيد
/// لعمليات مصروف + مرآة في transaction واحدة
/// (منطق refactor/performance-fixes-v2).
final salaryExpenseServiceProvider = Provider<SalaryExpenseService>(
  (ref) => SalaryExpenseService(
    ref.watch(databaseProvider),
    expensesRepo: ref.watch(expensesRepoProvider),
    salaryRepo: ref.watch(salaryWithdrawalsRepoProvider),
  ),
);
final salaryAdvanceInstallmentsServiceProvider =
    Provider<SalaryAdvanceInstallmentsService>(
      (ref) => SalaryAdvanceInstallmentsService(
        ref.watch(databaseProvider),
        ref.watch(expensesRepoProvider),
        ref.watch(salaryWithdrawalsRepoProvider),
      ),
    );
final simpleNotesRepoProvider = Provider<SimpleNotesRepository>(
  (ref) => SimpleNotesRepository(ref.watch(databaseProvider)),
);
final shiftNotesRepoProvider = Provider<ShiftNotesRepository>(
  (ref) => ShiftNotesRepository(ref.watch(databaseProvider)),
);
final blacklistRepoProvider = Provider<BlacklistRepository>(
  (ref) => BlacklistRepository(ref.watch(databaseProvider)),
);
final whatsappSettingsProvider = FutureProvider<Map<String, String>>((
  ref,
) async {
  final prefs = await SharedPreferences.getInstance();
  return {
    'apiType': prefs.safeString('wa_api_type') ?? 'custom',
    'baseUrl':
        prefs.safeString('wa_api_base_url') ?? 'https://7103.api.greenapi.com',
    'instanceId':
        prefs.safeString('wa_api_instance_id') ?? Env.whatsappInstanceId,
    'token': prefs.safeString('wa_api_token') ?? Env.whatsappApiToken,
    'customUrlTemplate': prefs.safeString('wa_custom_url_template') ?? '',
  };
});

WhatsAppApiType _parseApiType(String? type) {
  switch (type) {
    case 'custom':
      return WhatsAppApiType.custom;
    default:
      return WhatsAppApiType.custom;
  }
}

final whatsappServiceProvider = Provider<WhatsAppService>((ref) {
  final settingsAsync = ref.watch(whatsappSettingsProvider);
  final settings =
      settingsAsync.valueOrNull ??
      const {
        'apiType': 'custom',
        'baseUrl': 'https://7103.api.greenapi.com',
        'instanceId': Env.whatsappInstanceId,
        'token': Env.whatsappApiToken,
        'customUrlTemplate': '',
      };
  return WhatsAppService(
    apiType: _parseApiType(settings['apiType']),
    baseUrl: settings['baseUrl'],
    instanceId: settings['instanceId'],
    token: settings['token'],
    customUrlTemplate: settings['customUrlTemplate'],
  );
});

final roomsListProvider = StreamProvider.autoDispose<List<Room>>(
  (ref) => debounceStream(
    ref
        .watch(roomsRepoProvider)
        .watchAll(
          limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
        ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);
final availableRoomsProvider = StreamProvider.autoDispose(
  (ref) =>
      debounceStream(
        ref
            .watch(roomsRepoProvider)
            .watchAll(
              // فلترة الشاغرة في SQL قبل LIMIT — كان الحد يقطع كل
              // الغرف أولاً فتختفي شاغرة خلف محجوزة/صيانة أحدث.
              statuses: StatusUtils.availableRoomStatuses,
              limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
            ),
        WeakDeviceOptimizer.instance.debounceDuration,
      ).map(
        (rooms) => rooms
            .where((room) => StatusUtils.isRoomAvailable(room.status))
            .toList(),
      ),
);

final bookingsListProvider = StreamProvider.autoDispose<List<Booking>>(
  (ref) => debounceStream(
    // ✅ P2 Performance Fix (2026-08-10): تقييد عدد الحجوزات على الأجهزة الضعيفة.
    // نستخدم BookingsDao مباشرة لتطبيق LIMIT في SQL.
    BookingsDao(
      ref.watch(databaseProvider),
      ref.watch(outboxDaoProvider),
    ).watchList(
      limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
    ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);

/// كل الحجوزات النشطة بلا LIMIT — لشاشة إدارة الضيوف حتى لا يختفي
/// ضيوف الغرف المحجوزة الأقدم عند تجاوز سقف القائمة على الأجهزة الضعيفة
/// (قاعدة المستودع: لا قصّ SQL في مسارات عرض البيانات).
final activeBookingsForGuestsProvider =
    StreamProvider.autoDispose<List<Booking>>(
      (ref) => debounceStream(
        BookingsDao(
          ref.watch(databaseProvider),
          ref.watch(outboxDaoProvider),
        ).watchList(statuses: StatusUtils.activeBookingStatuses),
        WeakDeviceOptimizer.instance.debounceDuration,
      ),
    );

/// حجوزات قائمة العرض: استبعاد المكتمل/المغادر في SQL قبل LIMIT —
/// كان bookingsListProvider يقطع بالحد أولاً ثم تُفلتر الشاشة،
/// فتختفي حجوزات نشطة أقدم خلف مكتملة أحدث.
final visibleBookingsProvider = StreamProvider.autoDispose<List<Booking>>(
  (ref) => debounceStream(
    BookingsDao(
      ref.watch(databaseProvider),
      ref.watch(outboxDaoProvider),
    ).watchList(
      excludedStatuses: StatusUtils.departedBookingStatuses,
      limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
    ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);

/// اسم عام لنفس مصدر الحجوزات النشطة المفلترة في SQL بلا LIMIT.
final activeBookingsProvider = activeBookingsForGuestsProvider;

/// حجوزات نشطة لاختيار إنشاء دين — بنفس مرادفات فلتر الشاشة،
/// مفلترة في SQL بلا LIMIT حتى لا يختفي حجز نشط أقدم.
final activeBookingsForDebtProvider = StreamProvider.autoDispose<List<Booking>>(
  (ref) => debounceStream(
    BookingsDao(
      ref.watch(databaseProvider),
      ref.watch(outboxDaoProvider),
    ).watchList(
      statuses: StatusUtils.activeBookingStatusesWithAliases,
    ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);
final activeNotesProvider = FutureProvider.autoDispose(
  (ref) => ref.watch(notesRepoProvider).listAllActive(),
);

// Simple Notes Providers
final simpleNotesListProvider = StreamProvider.autoDispose(
  (ref) => debounceStream(
    ref.watch(simpleNotesRepoProvider).watchAllNotes(),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);
final simpleNotesUnreadCountProvider = StreamProvider.autoDispose(
  (ref) => debounceStream(
    ref.watch(simpleNotesRepoProvider).watchUnreadCount(),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);
final allSimpleNotesProvider = FutureProvider.autoDispose(
  (ref) => ref.watch(simpleNotesRepoProvider).getAllNotes(),
);
final unreadSimpleNotesProvider = FutureProvider.autoDispose(
  (ref) => ref.watch(simpleNotesRepoProvider).getUnreadNotes(),
);
final highPrioritySimpleNotesProvider = FutureProvider.autoDispose(
  (ref) => ref.watch(simpleNotesRepoProvider).getHighPriorityNotes(),
);

final employeesListProvider = StreamProvider.autoDispose<List<Employee>>(
  (ref) => debounceStream(
    ref
        .watch(employeesRepoProvider)
        .watchAll(
          limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
        ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);

final guestInfoListProvider = StreamProvider.autoDispose(
  (ref) => debounceStream(
    ref
        .watch(guestInfoRepoProvider)
        .watchAll(
          limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
        ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);

final expensesListProvider = StreamProvider.autoDispose(
  (ref) => debounceStream(
    // ✅ P2 Performance Fix: LIMIT في SQL على الأجهزة الضعيفة.
    ExpensesDao(
      ref.watch(databaseProvider),
      ref.watch(outboxDaoProvider),
    ).watchList(
      limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
    ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);

final salaryWithdrawalsListProvider = FutureProvider.autoDispose((ref) {
  return ref
      .watch(salaryWithdrawalsRepoProvider)
      .listActive(
        limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
      );
});

final cashTransactionsListProvider = StreamProvider.autoDispose(
  (ref) => debounceStream(
    ref
        .watch(cashRepoProvider)
        .watchAll(
          limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
        ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);

// Users count based on AuthLocalStore (fixed accounts + saved users)
final usersCountProvider = FutureProvider.autoDispose<int>((ref) async {
  final store = AuthLocalStore();
  return store.getUsersCount();
});

// ═══════════════════════════════════════════════════════════════
// ✅ (2026-09-17) عدّادات صحيحة لبطاقة «إحصائيات سريعة» في الإعدادات
//
// كانت البطاقة تعدّ عناصر القوائم المعروضة (roomsListProvider /
// bookingsListProvider / employeesListProvider) — وهذه مقيّدة بحد
// الترقيم maxListItemsBeforePagination (150..500 حسب قوة الجهاز بعد
// رفعه في 2026-09-30 — كان 15..100 فيبتُر العرض نفسه لا العدّادات فقط).
// هذه الـ providers تعدّ في SQL مباشرة (COUNT) وتتفاعل
// مع أي تغيير في الجداول عبر readsFrom — بدون تحميل أي صفوف، وبدون
// تجاهل الحذف الناعم (deleted_at IS NULL) مثل قوائم العرض تماماً.
// ═══════════════════════════════════════════════════════════════

/// عدد الغرف الكلي — COUNT تفاعلي من جدول rooms.
final roomsCountProvider = StreamProvider.autoDispose<int>((ref) {
  final db = ref.watch(databaseProvider);
  return db
      .customSelect(
        'SELECT COUNT(*) AS c FROM rooms WHERE deleted_at IS NULL',
        readsFrom: {db.rooms},
      )
      .watchSingle()
      .map((row) => row.read<int>('c'));
});

/// عدد الحجوزات النشطة — بنفس تعريف StatusUtils.isActiveBooking
/// (القائمة الخام activeBookingStatuses مُعدّة أصلاً للاستخدام في SQL).
final activeBookingsCountProvider = StreamProvider.autoDispose<int>((ref) {
  final db = ref.watch(databaseProvider);
  // قيم ثابتة من StatusUtils — تُهرَّب دفاعياً فقط (لا مدخلات مستخدم).
  final statuses = StatusUtils.activeBookingStatuses
      .map((s) => "'${s.replaceAll("'", "''")}'")
      .join(',');
  return db
      .customSelect(
        'SELECT COUNT(*) AS c FROM bookings '
        'WHERE deleted_at IS NULL AND status IN ($statuses)',
        readsFrom: {db.bookings},
      )
      .watchSingle()
      .map((row) => row.read<int>('c'));
});

/// عدد الموظفين الكلي — COUNT تفاعلي من جدول employees.
final employeesCountProvider = StreamProvider.autoDispose<int>((ref) {
  final db = ref.watch(databaseProvider);
  return db
      .customSelect(
        'SELECT COUNT(*) AS c FROM employees WHERE deleted_at IS NULL',
        readsFrom: {db.employees},
      )
      .watchSingle()
      .map((row) => row.read<int>('c'));
});

/// يبث مفتاح اليوم الفندقي الحالي فوراً ثم عند عبور وقت بداية
/// اليوم الفندقي. يستخدم فقط لإعادة بناء مؤشرات Dashboard التي
/// تعتمد على اليوم الحالي. autoDispose: المؤقّت يعيش ما دام
/// مستهلك حيّاً فقط، بدل مؤقّت 30 ثانية طوال عمر التطبيق.
final hotelDayTickerProvider = StreamProvider.autoDispose<String>((
  ref,
) async* {
  var lastEmitted = HotelTimeEngine.getHotelDayKey();
  yield lastEmitted;
  while (true) {
    await Future<void>.delayed(const Duration(seconds: 30));
    final current = HotelTimeEngine.getHotelDayKey();
    if (current != lastEmitted) {
      lastEmitted = current;
      yield current;
    }
  }
});

// Daily Statistics Providers — تحديث فوري عبر Stream من قاعدة البيانات
final todayPaymentsProvider = StreamProvider.autoDispose<double>((ref) {
  // إعادة بناء الاستعلام عند عبور 14:01 — بلا هذا تتجمد إحصائية
  // Dashboard على مفتاح اليوم السابق حتى إعادة فتح الشاشة.
  ref.watch(hotelDayTickerProvider);
  final paymentsRepo = ref.watch(paymentsRepoProvider);
  // ✅ استخدام HotelTimeEngine للتوافق مع البيانات المُخزنة
  final hotelDay = HotelTimeEngine.getHotelDayKey();
  // الفلتر على مستوى قاعدة البيانات بدلاً من تحميل كل المدفوعات
  return paymentsRepo.watchTotalByHotelDayKey(hotelDay);
});

/// ✅ (2026-09-05) إجمالي ما استلمه المستخدم الحالي في نوبته الحالية
/// (جلسة الدخول — الخيار A) بلا فلتر يوم فندقي: النوبة قد تعبر حد
/// 14:01 والإجمالي الصحيح = كل ما استُلم في الجلسة منذ بدايتها.
/// السجلات القديمة التي لا تحمل session UUID لا تُنسب بأثر رجعي.
final currentUserSessionPaymentsProvider = StreamProvider.autoDispose<double>((
  ref,
) {
  ref.watch(authProvider.select((state) => state.currentUser?.id));
  // إعادة بناء الاستعلام عند انتقال الفندق إلى يوم جديد.
  ref.watch(hotelDayTickerProvider);
  final paymentsRepo = ref.watch(paymentsRepoProvider);
  final hotelDay = HotelTimeEngine.getHotelDayKey();
  if (!PaymentSessionContext.isActive) {
    return Stream<double>.value(0);
  }
  return paymentsRepo.watchTotalByCurrentPaymentSession(hotelDay);
});

final otherUsersHotelDayReceiptsProvider =
    StreamProvider.autoDispose<List<PaymentUserHotelDaySummary>>((ref) {
      final user = ref.watch(authProvider).currentUser;
      // مطابقة Kotlin: كل مستخدم مستلِم يظهر لليوم الفندقي الحالي،
      // بما فيه المستخدم الحالي نفسه، دون استبعاد.
      if (user == null) {
        return Stream.value(const <PaymentUserHotelDaySummary>[]);
      }

      ref.watch(hotelDayTickerProvider);
      final hotelDay = HotelTimeEngine.getHotelDayKey();
      return ref
          .watch(paymentsRepoProvider)
          .watchPaymentUserHotelDaySummaries(hotelDay);
    });

final todayExpensesProvider = StreamProvider.autoDispose<double>((ref) {
  ref.watch(hotelDayTickerProvider);
  final expensesRepo = ref.watch(expensesRepoProvider);
  // ✅ استخدام HotelTimeEngine للتوافق مع البيانات المُخزنة
  final hotelDay = HotelTimeEngine.getHotelDayKey();
  // ✅ SQL SUM() على مستوى قاعدة البيانات بدلاً من تحميل جميع المصروفات
  // وجمعها في Dart. أداء أفضل بشكل ملحوظ خاصةً مع نمو البيانات.
  return expensesRepo.watchTotalByHotelDayKey(hotelDay);
});

final todayExpensesSummaryProvider = FutureProvider.autoDispose((ref) async {
  ref.watch(hotelDayTickerProvider);
  // ✅ استخدام HotelTimeEngine للتوافق مع البيانات المُخزنة
  final hotelDay = HotelTimeEngine.getHotelDayKey();
  final repo = ref.watch(expensesRepoProvider);
  // ✅ (2026-09-14) العقد النقدي: السلفة نقد خرج فعلاً — تُحسب ضمن
  // مصروفات اليوم بدلاً من استبعادها (يتطابق سلوكها هنا مع
  // todayExpensesProvider). ملاحظة: أقساط «خصم من الراتب» المؤرخة بمستقبل
  // تُحسب عند استحقاقها كسجلات — هي خارج نطاق هذا المزود التاريخي.
  final expenses = await repo.listFilteredByHotelDay(
    fromHotelDay: hotelDay,
    toHotelDay: hotelDay,
  );
  final total = expenses.fold<double>(0, (sum, e) => sum + e.amount);
  return (count: expenses.length, total: total);
});
final bookingPaymentsProvider = StreamProvider.family
    .autoDispose<List<Payment>, int>((ref, bookingId) {
      final paymentsRepo = ref.watch(paymentsRepoProvider);
      return debounceStream(
        paymentsRepo.paymentsByBooking(bookingId),
        WeakDeviceOptimizer.instance.debounceDuration,
      );
    });

/// إجمالي المدفوع لحجز محدد عبر SQL SUM() — بديل خفيف الوزن لـ [bookingPaymentsProvider]
/// عندما يحتاج المستهلك فقط للمجموع (مثل بطاقة الحجز في القائمة). يتجنب تحميل
/// جميع صفوف المدفوعات (38 عمود لكل صف) وفك تشفيرها فقط لجمع `amount`.
/// استخدم [bookingPaymentsProvider] إذا كنت تحتاج لتفاصيل كل دفعة.
final bookingPaidAmountProvider = StreamProvider.family
    .autoDispose<double, ({int bookingId, String bookingUuid})>((ref, booking) {
      final paymentsRepo = ref.watch(paymentsRepoProvider);
      return paymentsRepo.watchTotalPaidForBooking(
        booking.bookingId,
        bookingUuid: booking.bookingUuid,
      );
    });

final debtsListProvider = StreamProvider.autoDispose(
  (ref) => debounceStream(
    // ✅ P2 Performance Fix: LIMIT في SQL على الأجهزة الضعيفة.
    DebtsDao(
      ref.watch(databaseProvider),
      ref.watch(outboxDaoProvider),
    ).watchList(
      limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
    ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);
// فلترة التسوية في SQL قبل LIMIT — كانت تُشتق من debtsListProvider
// المقطوعة بالحد أولاً فتختفي ديون نشطة أقدم خلف مسدّدة أحدث.
final pendingDebtsProvider = StreamProvider.autoDispose<List<Debt>>(
  (ref) => debounceStream(
    DebtsDao(
      ref.watch(databaseProvider),
      ref.watch(outboxDaoProvider),
    ).watchList(
      settled: false,
      limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
    ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);
final settledDebtsProvider = StreamProvider.autoDispose<List<Debt>>(
  (ref) => debounceStream(
    DebtsDao(
      ref.watch(databaseProvider),
      ref.watch(outboxDaoProvider),
    ).watchList(
      settled: true,
      limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
    ),
    WeakDeviceOptimizer.instance.debounceDuration,
  ),
);

// دالة للحصول على Database instance (singleton)
AppDatabase getDatabase() => DatabaseManager.instance;

// ═══════════════════════════════════════════════════════════════════════════
// Providers لـ BookingPaymentScreen — بديل Riverpod للـ StreamBuilders
// ═══════════════════════════════════════════════════════════════════════════
// قبل الإصلاح: كانت الشاشة تستخدم 5 StreamBuilders متداخلة (pyramid of doom):
//   StreamBuilder<Booking?> → StreamBuilder<Room?> → StreamBuilder<...Adjustment>
//     → StreamBuilder<...Night> → StreamBuilder<...Payment>
// كل stream يُعيد بناء كل الـ children عند أي تغيير → أداء سيء.
//
// بعد الإصلاح: كل stream يُدار عبر Riverpod provider مستقل. الشاشة تستخدم
// ref.watch لقراءة AsyncValue لكل provider بشكل مسطح (flat) — لا تداخل.

/// بيانات الحجز المباشرة (بديل StreamBuilder<Booking?>).
final liveBookingProvider = StreamProvider.autoDispose.family<Booking?, int>((
  ref,
  bookingId,
) {
  final repo = ref.watch(bookingsRepoProvider);
  return repo.watchOne(bookingId);
});

/// بيانات الغرفة بالرقم (بديل StreamBuilder<Room?>).
final liveRoomByNumberProvider = StreamProvider.autoDispose
    .family<Room?, String>((ref, roomNumber) {
      final repo = ref.watch(roomsRepoProvider);
      return repo.watchByNumber(roomNumber);
    });

/// تعديلات الأسعار النشطة لحجز محدد باتحاد روابط UUID
/// (bookingLocalId | bookingLocalUuid | bookingUuid) بلا
/// فلتر غرفة — تعديل متزامن بلا معرّف محلي محلول لا يسقط.
final bookingPriceAdjustmentsProvider = StreamProvider.autoDispose
    .family<List<BookingPriceAdjustment>, int>((ref, bookingId) {
      final db = ref.watch(databaseProvider);
      return db
          .customSelect(
            'SELECT a.* FROM booking_price_adjustments a '
            'JOIN bookings b ON b.id = ? '
            'WHERE a.is_active = 1 AND a.deleted_at IS NULL '
            'AND (a.booking_local_id = b.id '
            'OR a.booking_local_uuid = b.local_uuid '
            'OR a.booking_uuid = b.local_uuid)',
            variables: [Variable.withInt(bookingId)],
            readsFrom: {db.bookingPriceAdjustments, db.bookings},
          )
          .watch()
          .map(
            (rows) => [
              for (final row in rows) db.bookingPriceAdjustments.map(row.data),
            ],
          );
    });

/// ليالي الحجز (بديل StreamBuilder<List<BookingNight>>).
final bookingNightsProvider = StreamProvider.autoDispose
    .family<List<BookingNight>, int>((ref, bookingId) {
      final db = ref.watch(databaseProvider);
      return (db.select(db.bookingNights)
            ..where((n) => n.bookingLocalId.equals(bookingId))
            ..where((n) => n.deletedAt.isNull()))
          .watch();
    });

/// مدفوعات الحجز (بديل StreamBuilder<List<Payment>>).
/// ملاحظة: bookingPaymentsProvider موجود بالفعل (line 220) لكنه يستخدم
/// debounceStream. هذا الـ provider بديل مباشر بدون debounce.
final bookingPaymentsDirectProvider = StreamProvider.autoDispose
    .family<List<Payment>, int>((ref, bookingId) {
      final repo = ref.watch(paymentsRepoProvider);
      return repo.paymentsByBooking(bookingId);
    });
