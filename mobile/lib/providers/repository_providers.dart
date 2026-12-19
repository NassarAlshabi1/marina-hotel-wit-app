import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../services/adapters/adapter_registry.dart';
import '../services/auth_local_store.dart';
import 'appwrite_providers.dart' as ap;
import 'auth_provider.dart';
import '../services/daos/bookings_dao.dart';
import '../services/device_secrets.dart';
import '../services/daos/debts_dao.dart';
import '../services/daos/employees_dao.dart';
import '../services/daos/expenses_dao.dart';
import '../services/daos/outbox_dao.dart';
// ✅ P2 Performance Fix (2026-08-10): استيراد WeakDeviceOptimizer
// لاستخدام maxListItemsBeforePagination في تقييد القوائم على الأجهزة الضعيفة.
import '../utils/weak_device_optimizer.dart';
import '../services/daos/payments_dao.dart';
import '../services/diagnostics/diagnostics_logger.dart';
import '../services/local_db.dart';
import '../repositories/blacklist_repository.dart';
import '../repositories/bookings_repository.dart';
import '../repositories/cash_repository.dart';
import '../repositories/debts_repository.dart';
import '../repositories/employees_repository.dart';
import '../repositories/expenses_repository.dart';
import '../repositories/guest_infos_repository.dart';
import '../repositories/inventory_repository.dart';
import '../repositories/notes_repository.dart';
import '../repositories/payments_repository.dart';
import '../services/payment_session_context.dart';
import '../repositories/rooms_repository.dart';
import '../repositories/salary_withdrawals_repository.dart';
import '../repositories/shift_notes_repository.dart';
import '../repositories/simple_notes_repository.dart';
import '../services/salary_advance_installments_service.dart';
import '../services/salary_expense_service.dart';
import '../services/shift_receipts_cloud_service.dart';
import '../services/sync_guardian.dart';
import '../services/whatsapp_service.dart';
import '../utils/env.dart';
import '../utils/debug_log.dart';
import '../utils/dashboard_provider_timing.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/status_utils.dart';
import '../utils/stream_helpers.dart';

// إضافة Auto Backup Providers
export '../providers/auto_backup_provider.dart';
// إضافة Backup Providers
export '../providers/backup_provider.dart';
// إضافة Smart Sync Providers
export '../providers/smart_sync_provider.dart';

final syncGuardianProvider = Provider<SyncGuardian>(
  (ref) => SyncGuardian.instance,
);
final syncHealthProvider = StreamProvider<SyncHealthSnapshot>(
  (ref) => ref.watch(syncGuardianProvider).watchHealth(),
);

final diagnosticsLoggerProvider = ChangeNotifierProvider<DiagnosticsLogger>(
  (ref) => DiagnosticsLogger.instance,
);

final databaseProvider = Provider<AppDatabase>(
  (ref) => DatabaseManager.instance,
);
final adapterRegistryProvider = Provider<AdapterRegistry>(
  (ref) => AdapterRegistry.instance,
);

final outboxDaoProvider = Provider<OutboxDao>(
  (ref) =>
      OutboxDao(ref.read(databaseProvider), ref.read(adapterRegistryProvider)),
);
final bookingsDaoProvider = Provider<BookingsDao>(
  (ref) => BookingsDao(
    ref.read(databaseProvider),
    ref.read(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);
final paymentsDaoProvider = Provider<PaymentsDao>(
  (ref) => PaymentsDao(
    ref.read(databaseProvider),
    ref.read(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);
final expensesDaoProvider = Provider<ExpensesDao>(
  (ref) => ExpensesDao(
    ref.read(databaseProvider),
    ref.read(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);
final debtsDaoProvider = Provider<DebtsDao>(
  (ref) => DebtsDao(
    ref.read(databaseProvider),
    ref.read(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);
final employeesDaoProvider = Provider<EmployeesDao>(
  (ref) => EmployeesDao(
    ref.read(databaseProvider),
    ref.read(outboxDaoProvider),
    ref.read(adapterRegistryProvider),
  ),
);

final roomsRepoProvider = Provider<RoomsRepository>(
  (ref) => RoomsRepository(ref.read(databaseProvider)),
);
final bookingsRepoProvider = Provider<BookingsRepository>(
  (ref) => BookingsRepository(ref.read(databaseProvider)),
);
final employeesRepoProvider = Provider<EmployeesRepository>(
  (ref) => EmployeesRepository(ref.read(databaseProvider)),
);
final guestInfoRepoProvider = Provider<GuestInfosRepository>(
  (ref) => GuestInfosRepository(ref.read(databaseProvider)),
);
final expensesRepoProvider = Provider<ExpensesRepository>(
  (ref) => ExpensesRepository(ref.read(databaseProvider)),
);
final cashRepoProvider = Provider<CashRepository>(
  (ref) => CashRepository(ref.read(databaseProvider)),
);
final paymentsRepoProvider = Provider<PaymentsRepository>(
  (ref) => PaymentsRepository(ref.read(databaseProvider)),
);
final debtsRepoProvider = Provider<DebtsRepository>(
  (ref) => DebtsRepository(ref.read(databaseProvider)),
);
final inventoryRepoProvider = Provider<InventoryRepository>(
  (ref) => InventoryRepository(ref.read(databaseProvider)),
);

final inventoryItemsProvider = StreamProvider.autoDispose<List<InventoryItem>>(
  (ref) => ref.watch(inventoryRepoProvider).watchActiveItems(),
);

final notesRepoProvider = Provider<NotesRepository>(
  (ref) => NotesRepository(ref.read(databaseProvider)),
);
final salaryWithdrawalsRepoProvider = Provider<SalaryWithdrawalsRepository>(
  (ref) => SalaryWithdrawalsRepository(ref.read(databaseProvider)),
);

/// ✅ (وثيقة §6.1) SalaryExpenseService — المسار الوحيد الذري لعمليات
/// مصروفات عائلة الرواتب (حفظ/تعديل/حذف/إعادة إسناد: مصروف + مرآة
/// في transaction واحدة).
final salaryExpenseServiceProvider = Provider<SalaryExpenseService>(
  (ref) => SalaryExpenseService(
    ref.read(databaseProvider),
    expensesRepo: ref.read(expensesRepoProvider),
    salaryRepo: ref.read(salaryWithdrawalsRepoProvider),
  ),
);
final salaryAdvanceInstallmentsServiceProvider =
    Provider<SalaryAdvanceInstallmentsService>(
      (ref) => SalaryAdvanceInstallmentsService(
        ref.read(databaseProvider),
        ref.read(expensesRepoProvider),
        ref.read(salaryWithdrawalsRepoProvider),
      ),
    );
final simpleNotesRepoProvider = Provider<SimpleNotesRepository>(
  (ref) => SimpleNotesRepository(ref.read(databaseProvider)),
);
final shiftNotesRepoProvider = Provider<ShiftNotesRepository>(
  (ref) => ShiftNotesRepository(ref.read(databaseProvider)),
);
final blacklistRepoProvider = Provider<BlacklistRepository>(
  (ref) => BlacklistRepository(ref.read(databaseProvider)),
);

final blacklistEntriesProvider =
    StreamProvider.autoDispose<List<BlacklistEntry>>(
      (ref) => ref.watch(blacklistRepoProvider).watchAll(),
    );

/// مؤشر تنبيه Blacklist القائم: UUIDs الحجوزات النشطة ذات تطابق
/// قابل للتنبيه (بلا أي بيانات حساسة — أيقونة فقط في القائمة).
/// يُعاد حسابه عند تغيّر الحجوزات أو القائمة، والمرشحون محصورون
/// بفهرس الحرف الأول داخل المستودع.
final blacklistFlaggedBookingUuidsProvider = Provider.autoDispose<Set<String>>((
  ref,
) {
  final bookings = ref.watch(bookingsListProvider).valueOrNull ?? const [];
  final entries = ref.watch(blacklistEntriesProvider).valueOrNull ?? const [];
  if (bookings.isEmpty || entries.isEmpty) return const {};
  final guests =
      <({String uuid, String name, String? nationalId, String? phone})>[
        for (final b in bookings)
          if (!_isClosedBookingStatus(b.status))
            (
              uuid: b.localUuid,
              name: b.guestName,
              nationalId: b.guestIdNumber,
              phone: b.guestPhone,
            ),
      ];
  return ref.watch(blacklistRepoProvider).flaggedBookingUuids(entries, guests);
});

bool _isClosedBookingStatus(String status) {
  final s = status.toLowerCase();
  return s == 'مكتمل' ||
      s == 'completed' ||
      s == 'غادر' ||
      s == 'departed' ||
      s == 'ملغي' ||
      s == 'cancelled' ||
      s == 'canceled';
}

final whatsappSettingsProvider = FutureProvider<Map<String, String>>((
  ref,
) async {
  final prefs = await SharedPreferences.getInstance();
  return {
    'apiType': prefs.getString('wa_api_type') ?? 'custom',
    'baseUrl':
        prefs.getString('wa_api_base_url') ?? 'https://7103.api.greenapi.com',
    'instanceId':
        prefs.getString('wa_api_instance_id') ?? Env.whatsappInstanceId,
    'token': await DeviceSecrets.read(
      DeviceSecrets.waApiToken,
    ).then((t) => t.isEmpty ? Env.whatsappApiToken : t),
    'customUrlTemplate': prefs.getString('wa_custom_url_template') ?? '',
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
    const Duration(milliseconds: 150),
  ),
);
final availableRoomsProvider = StreamProvider.autoDispose(
  (ref) =>
      debounceStream(
        ref
            .watch(roomsRepoProvider)
            .watchAll(
              limit: WeakDeviceOptimizer.instance.maxListItemsBeforePagination,
            ),
        const Duration(milliseconds: 150),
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
    const Duration(milliseconds: 150),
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
        const Duration(milliseconds: 150),
      ),
    );
final activeNotesProvider = FutureProvider.autoDispose(
  (ref) => ref.watch(notesRepoProvider).listAllActive(),
);

// Simple Notes Providers
final simpleNotesListProvider = StreamProvider.autoDispose(
  (ref) => debounceStream(
    ref.watch(simpleNotesRepoProvider).watchAllNotes(),
    const Duration(milliseconds: 150),
  ),
);
final simpleNotesUnreadCountProvider = StreamProvider.autoDispose(
  (ref) => debounceStream(
    ref.watch(simpleNotesRepoProvider).watchUnreadCount(),
    const Duration(milliseconds: 150),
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
    const Duration(milliseconds: 150),
  ),
);

// ✅ إصلاح (2026-09-13): إزالة حد SQL من قائمة guest infos.
// الحد القديم (maxListItemsBeforePagination = 15/20/50/100 حسب مستوى الجهاز)
// كان يقصّ السجلات بصمت على مستوى SQLite — بعد سحب ناجح كان المستخدم يرى
// أول 15 سجلاً فقط (أجهزة 1GB) وتبدو باقي البيانات "مفقودة" رغم أنها
// موجودة كاملة في القاعدة. سجلات guest infos نصية صغيرة (~1KB)، وتحميل
// الكل آمن ذاكرياً؛ حماية الأداء انتقلت للشاشة عبر PaginatedDataTable
// (يبني صفوف الصفحة المرئية فقط).
final guestInfoListProvider = StreamProvider.autoDispose(
  (ref) => debounceStream(
    ref.watch(guestInfoRepoProvider).watchAll(),
    const Duration(milliseconds: 150),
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
    const Duration(milliseconds: 150),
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
    const Duration(milliseconds: 150),
  ),
);

// Users count based on AuthLocalStore (fixed accounts + saved users)
final usersCountProvider = FutureProvider.autoDispose<int>((ref) async {
  final store = AuthLocalStore();
  return store.getUsersCount();
});

/// يبث مفتاح اليوم الفندقي عند عبور وقت بداية اليوم الفندقي.
/// يستخدم فقط لإعادة بناء مؤشرات Dashboard التي تعتمد على اليوم الحالي.
final hotelDayTickerProvider = StreamProvider<String>((ref) {
  final controller = StreamController<String>.broadcast();
  var lastEmitted = HotelTimeEngine.getHotelDayKey();
  final timer = Timer.periodic(const Duration(seconds: 30), (_) {
    final current = HotelTimeEngine.getHotelDayKey();
    if (current != lastEmitted) {
      lastEmitted = current;
      controller.add(current);
    }
  });

  ref.onDispose(() {
    timer.cancel();
    controller.close();
  });

  return controller.stream;
});

// Daily Statistics Providers — تحديث فوري عبر Stream من قاعدة البيانات
final todayPaymentsProvider = StreamProvider.autoDispose<double>((ref) {
  final paymentsRepo = ref.watch(paymentsRepoProvider);
  // ✅ إعادة البناء عند عبور بداية اليوم الفندقي (14:01) — بدون هذا
  // الاستماع تبقى البطاقة على إجمالي اليوم الفندقي السابق إذا بقي
  // الداشبورد مفتوحاً عند انقلاب اليوم الفندقي.
  ref.watch(hotelDayTickerProvider);
  // ✅ استخدام HotelTimeEngine للتوافق مع البيانات المُخزنة
  final hotelDay = HotelTimeEngine.getHotelDayKey();
  // الفلتر على مستوى قاعدة البيانات بدلاً من تحميل كل المدفوعات
  return measureDashboardProvider(
    'todayPaymentsProvider',
    paymentsRepo.watchTotalByHotelDayKey(hotelDay),
  );
});

/// إجمالي ما استلمه المستخدم الحالي منذ بداية جلسة تسجيل الدخول
/// ضمن اليوم الفندقي الحالي. السجلات القديمة التي لا تحمل session UUID
/// لا تُنسب للمستخدم بأثر رجعي.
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

final employeeShiftPaymentSummariesProvider =
    StreamProvider.autoDispose<List<PaymentShiftSummary>>((ref) {
      final user = ref.watch(authProvider).currentUser;
      // كل مستخدم مسجل يرى استلامات المستخدمين الآخرين في النوبات.
      // لا نعرض إجمالي جلسة المستخدم الحالي هنا؛ المدير يرى بقية المستخدمين
      // والموظفين بالطريقة نفسها، دون بطاقة منفصلة لاستلامه الشخصي.
      if (user == null) {
        return Stream.value(const <PaymentShiftSummary>[]);
      }

      ref.watch(hotelDayTickerProvider);
      final hotelDay = HotelTimeEngine.getHotelDayKey();
      return ref
          .watch(paymentsRepoProvider)
          .watchPaymentShiftSummaries(
            hotelDay,
            excludedUserName: user.name,
            excludedUserCloudId: user.cloudUserId,
          );
    });

/// عدّاد التحديث اليدوي لبطاقة الاستلامات السحابية — يزيده زر التحديث
/// في البطاقة لإعادة السحب الفوري من Appwrite.
final shiftReceiptsManualRefreshProvider = StateProvider<int>((ref) => 0);

/// ✅ الاستلامات السحابية للمستخدمين الآخرين في النوبات — قراءة مباشرة
/// من Appwrite (وليس من القاعدة المحلية فقط).
///
/// السلوك:
/// - بوابة أدوار: لا بيانات إلا للمدير/المشرف/الأدمن (حماية مزدوجة مع
///   البوابة في شاشة الداشبورد — المبالغ لا تُعرض لمستخدمين آخرين).
/// - لا يسحب تلقائياً عند فتح Dashboard أو تبديل المسارات؛ يعرض ملخصات
///   قاعدة البيانات المحلية، ولا ينفذ قراءة Appwrite إلا بطلب يدوي صريح.
/// - عند فشل السحاب (انقطاع شبكة) يتحول تلقائياً إلى آخر القيم
///   المحلية حتى لا تظهر البطاقة فارغة.
final cloudEmployeeShiftPaymentSummariesProvider =
    StreamProvider.autoDispose<List<PaymentShiftSummary>>((ref) {
      final user = ref.watch(authProvider).currentUser;
      final canViewOthers =
          user != null &&
          (user.isAdmin ||
              user.userType == 'manager' ||
              user.userType == 'supervisor');
      if (!canViewOthers) {
        return Stream.value(const <PaymentShiftSummary>[]);
      }

      ref.watch(hotelDayTickerProvider);
      final hotelDay = HotelTimeEngine.getHotelDayKey();

      final cloud = ShiftReceiptsCloudService(
        fetcher: ShiftReceiptsCloudService.fetcherOf(
          ref.watch(ap.appwriteServiceProvider),
        ),
      );
      final localStream = ref
          .watch(paymentsRepoProvider)
          .watchPaymentShiftSummaries(
            hotelDay,
            excludedUserName: user.name,
            excludedUserCloudId: user.cloudUserId,
          );

      final controller =
          StreamController<List<PaymentShiftSummary>>.broadcast();
      var lastEmitted = const <PaymentShiftSummary>[];
      var lastLocal = const <PaymentShiftSummary>[];

      Future<void> pullCloud() async {
        try {
          final rows = await cloud.fetchTodaySummaries(
            hotelDayKey: hotelDay,
            excludedUserName: user.name,
            excludedUserCloudId: user.cloudUserId,
          );
          // بعض سجلات Cloud القديمة (أو التي رُفعت قبل إضافة حقول المستلم)
          // تحتوي payments صحيحة لكن حقول receivedBy* فيها null. عندها
          // تكون نتيجة التجميع السحابية فارغة رغم أن القاعدة المحلية تحمل
          // إجمالي الاستلام الحقيقي، لذلك لا نمسح البطاقة بقيمة فارغة.
          final effectiveRows = rows.isEmpty && lastLocal.isNotEmpty
              ? lastLocal
              : rows;
          lastEmitted = effectiveRows;
          if (!controller.isClosed) {
            controller.add(effectiveRows);
          }
        } catch (e) {
          dlog(() => '☁️ [ShiftReceipts] فشل السحب السحابي: $e — احتياط محلي');
          // عند غياب أي قيمة سحابية سابقة نعرض المحلي؛ أما إن وُجدت
          // فنُبقي آخر قيمة سحابية (أصدق من قديمة محلية).
          if (lastEmitted.isEmpty && !controller.isClosed) {
            controller.add(lastLocal);
          }
        }
      }

      final localSub = localStream.listen((rows) {
        lastLocal = rows;
        lastEmitted = rows;
        if (!controller.isClosed) {
          controller.add(rows);
        }
      });

      // Appwrite read يحدث فقط نتيجة ضغط المستخدم على زر التحديث؛ لا نربط
      // قراءة السحابة بإنشاء Dashboard أو بالبث المحلي الأولي من Drift.
      ref.listen<int>(shiftReceiptsManualRefreshProvider, (previous, next) {
        if (previous != null && next != previous) {
          unawaited(pullCloud());
        }
      });

      ref.onDispose(() {
        unawaited(localSub.cancel());
        unawaited(controller.close());
      });

      return measureDashboardProvider(
        'cloudEmployeeShiftPaymentSummariesProvider',
        controller.stream,
        itemCount: (items) => items.length,
      );
    });

/// ✅ ربط البطاقة بـ Outbox: عدد دفعات هذا الجهاز التي لم تُرفع إلى
/// السحابة بعد (pending/failed لكيان 'payments').
///
/// يتحدّث لحظياً عبر drift stream — يظهر على البطاقة كمؤشر «بانتظار
/// الرفع التلقائي» ويختفي بمجرد أن يستلم AutoOutboxSyncWatcher الرفع
/// (debounce ثانيتين + إعادة محاولة فورية عند عودة الشبكة).
final paymentsOutboxPendingProvider = StreamProvider.autoDispose<int>((ref) {
  final repo = ref.watch(paymentsRepoProvider);
  return measureDashboardProvider(
    'paymentsOutboxPendingProvider',
    repo.outbox.watchEntityCount('payments'),
  );
});

final todayExpensesProvider = StreamProvider.autoDispose<double>((ref) {
  final expensesRepo = ref.watch(expensesRepoProvider);
  // ✅ إعادة البناء عند عبور بداية اليوم الفندقي (14:01) — مطابق
  // لسلوك todayPaymentsProvider لتفادي عرض يوم فندقي قديم.
  ref.watch(hotelDayTickerProvider);
  // ✅ استخدام HotelTimeEngine للتوافق مع البيانات المُخزنة
  final hotelDay = HotelTimeEngine.getHotelDayKey();
  // ✅ SQL SUM() على مستوى قاعدة البيانات بدلاً من تحميل جميع المصروفات
  // وجمعها في Dart. أداء أفضل بشكل ملحوظ خاصةً مع نمو البيانات.
  return measureDashboardProvider(
    'todayExpensesProvider',
    expensesRepo.watchTotalByHotelDayKey(hotelDay),
  );
});

final todayExpensesSummaryProvider = FutureProvider.autoDispose((ref) async {
  // ✅ إعادة البناء عند عبور بداية اليوم الفندقي (14:01)
  ref.watch(hotelDayTickerProvider);
  // ✅ استخدام HotelTimeEngine للتوافق مع البيانات المُخزنة
  final hotelDay = HotelTimeEngine.getHotelDayKey();
  final repo = ref.watch(expensesRepoProvider);
  // ✅ استبعاد السلفة — تسبب تكرار بيانات
  final expenses = await repo.listFilteredByHotelDay(
    fromHotelDay: hotelDay,
    toHotelDay: hotelDay,
    excludeAdvance: true,
  );
  final total = expenses.fold<double>(0, (sum, e) => sum + e.amount);
  return (count: expenses.length, total: total);
});
final bookingPaymentsProvider = StreamProvider.family
    .autoDispose<List<Payment>, int>((ref, bookingId) {
      final paymentsRepo = ref.watch(paymentsRepoProvider);
      return debounceStream(
        paymentsRepo.paymentsByBooking(bookingId),
        const Duration(milliseconds: 150),
      );
    });

/// إجمالي المدفوع لحجز محدد عبر SQL SUM() — بديل خفيف الوزن لـ [bookingPaymentsProvider]
/// عندما يحتاج المستهلك فقط للمجموع (مثل بطاقة الحجز في القائمة). يتجنب تحميل
/// جميع صفوف المدفوعات (38 عمود لكل صف) وفك تشفيرها فقط لجمع `amount`.
/// استخدم [bookingPaymentsProvider] إذا كنت تحتاج لتفاصيل كل دفعة.
final bookingPaidAmountProvider = StreamProvider.family
    .autoDispose<double, int>((ref, bookingId) {
      final paymentsRepo = ref.watch(paymentsRepoProvider);
      return paymentsRepo.watchTotalPaidForBooking(bookingId);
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
    const Duration(milliseconds: 150),
  ),
);
final pendingDebtsProvider = Provider.autoDispose<List<Debt>>((ref) {
  final allDebts = ref.watch(debtsListProvider).valueOrNull ?? [];
  return allDebts
      .where((debt) => debt.isSettled == 0 && debt.remainingAmount > 0)
      .toList();
});
final settledDebtsProvider = Provider.autoDispose<List<Debt>>((ref) {
  final allDebts = ref.watch(debtsListProvider).valueOrNull ?? [];
  return allDebts
      .where((debt) => debt.isSettled == 1 || debt.remainingAmount <= 0)
      .toList();
});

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

/// تعديلات الأسعار النشطة لحجز محدد (بديل StreamBuilder<List<BookingPriceAdjustment>>).
final bookingPriceAdjustmentsProvider = StreamProvider.autoDispose
    .family<List<BookingPriceAdjustment>, int>((ref, bookingId) {
      final db = ref.watch(databaseProvider);
      return (db.select(db.bookingPriceAdjustments)
            ..where((a) => a.bookingLocalId.equals(bookingId))
            ..where((a) => a.isActive.equals(true))
            ..where((a) => a.deletedAt.isNull()))
          .watch();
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
