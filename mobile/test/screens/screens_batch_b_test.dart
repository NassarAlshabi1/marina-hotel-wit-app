// اختبارات widget مجمّعة — دفعة B.
//
// تغطي: تقرير المصروفات (الافتراضي/المكيف/الرواتب التفصيلية)، تقرير مدفوعات
// النزلاء التفصيلي، تذكير الحجوزات النشطة، صيانة النظام، تنبيه تأخر الدفع
// (واتساب)، وتعديل حجز — مع قاعدة بيانات في الذاكرة ومزوّدات مُستبدلة
// بقيم ثابتة لتجنّب المؤقتات المعلّقة (نفس أنماط دفعة A).
import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/bookings/booking_edit.dart';
import 'package:marina_hotel_mobile/screens/reports/expenses_report_screen.dart';
import 'package:marina_hotel_mobile/screens/reports/guest_payments_detail_report_screen.dart';
import 'package:marina_hotel_mobile/screens/settings/active_bookings_reminder_screen.dart';
import 'package:marina_hotel_mobile/screens/settings/late_payment_whatsapp_screen.dart';
import 'package:marina_hotel_mobile/screens/settings/settings_maintenance.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_service.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';

class _AdminAuthNotifier extends AuthNotifier {
  _AdminAuthNotifier() : super() {
    state = const AuthState(
      isAuthenticated: true,
      currentUser: AuthUser(
        id: 1,
        username: 'admin',
        fullName: 'مدير',
        userType: 'admin',
        permissions: ['all'],
      ),
    );
  }

  @override
  Future<void> restoreSession() async {}
}

Widget _wrap(List<Override> overrides, Widget child) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(home: child),
  );
}

int _seq = 0;
String _uid() => 'scr-b-${_seq++}';

String _hotelDayToday() => HotelTimeEngine.getHotelDayKey();

Future<Employee> _seedEmployee(
  AppDatabase db, {
  String name = 'سالم علي',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db
      .into(db.employees)
      .insert(
        EmployeesCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          name: name,
          basicSalary: 150000,
          status: 'active',
        ),
      );
  return (db.select(
    db.employees,
  )..where((t) => t.name.equals(name))).getSingle();
}

Future<Room> _seedRoom(
  AppDatabase db, {
  required String number,
  String status = 'occupied',
  String type = 'double',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db
      .into(db.rooms)
      .insert(
        RoomsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          roomNumber: number,
          type: type,
          price: 15000,
          status: status,
        ),
      );
  return (db.select(
    db.rooms,
  )..where((t) => t.roomNumber.equals(number))).getSingle();
}

Future<Booking> _seedBooking(
  AppDatabase db, {
  required Room room,
  String guest = 'ضيف حجز قابل للتعديل',
  String status = 'محجوزة',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db
      .into(db.bookings)
      .insert(
        BookingsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          roomNumber: room.roomNumber,
          guestName: guest,
          guestPhone: '777123456',
          guestNationality: 'يمني',
          checkinDate: '2026-12-01',
          status: status,
          // قيم مالية مخزّنة تُظهر الحجز في شاشة تذكير المتبقي
          // (الفلتر: isBookingActive && remainingBalanceCached > 0)
          totalDueCached: const d.Value(90000),
          totalPaidCached: const d.Value(20000),
          remainingBalanceCached: const d.Value(70000),
        ),
      );
  return (db.select(
    db.bookings,
  )..where((t) => t.guestName.equals(guest))).getSingle();
}

/// مصروف مزروع في اليوم الفندقي الحالي — نفس النطاق الافتراضي للتقرير
/// (توقيت الفندق عبر HotelTimeEngine لا ساعة الجهاز).
Future<void> _seedExpense(
  AppDatabase db, {
  required String type,
  required String desc,
  double amount = 5000,
  int? relatedId,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final today = _hotelDayToday();
  await db
      .into(db.expenses)
      .insert(
        ExpensesCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          expenseType: type,
          description: desc,
          amount: amount,
          date: '$today 10:00:00',
          hotelDayKey: d.Value(today),
          relatedId: relatedId == null
              ? const d.Value.absent()
              : d.Value(relatedId),
        ),
      );
}

Future<Debt> _seedDebt(
  AppDatabase db, {
  String guest = 'ضيف متأخر',
  int daysRecordedAgo = 40,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final recorded = DateTime.now().subtract(Duration(days: daysRecordedAgo));
  final recordedStr =
      '${recorded.year.toString().padLeft(4, '0')}-'
      '${recorded.month.toString().padLeft(2, '0')}-'
      '${recorded.day.toString().padLeft(2, '0')}';
  await db
      .into(db.debts)
      .insert(
        DebtsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          guestName: guest,
          checkinDate: '2026-01-01',
          checkoutDate: '2026-01-03',
          totalAmount: 50000,
          paidAmount: 10000,
          remainingAmount: 40000,
          paymentDate: '2026-01-01',
          isSettled: const d.Value(0),
          dateRecorded: d.Value(recordedStr),
          guestPhone: const d.Value('777123456'),
        ),
      );
  return (db.select(
    db.debts,
  )..where((t) => t.guestName.equals(guest))).getSingle();
}

List<Override> _baseOverrides(AppDatabase db) {
  return [
    authProvider.overrideWith((ref) => _AdminAuthNotifier()),
    databaseProvider.overrideWithValue(db),
    // مؤقتات الـ debounce تُستبدل بتيارات ثابتة
    syncStatusProvider.overrideWith((ref) => Stream.value(SyncStatus.idle)),
    // AppScaffold يراقب عدّاد الملاحظات عبر debounceStream (Timer 150ms
    // معلّق يفشل الاختبار) — نستبدله بقيمة ثابتة
    simpleNotesUnreadCountProvider.overrideWith((ref) => Stream.value(0)),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ExpensesReportScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض التقرير الافتراضي مع مصروف مزروع في اليوم الفندقي', (
      tester,
    ) async {
      await _seedExpense(
        db,
        type: 'صيانة',
        desc: 'كهرباء الدور الأول',
        amount: 5000,
      );
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const ExpensesReportScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('تقرير المصروفات'), findsOneWidget);
      expect(find.text('إجمالي المصروفات'), findsOneWidget);
      // رأس المجموعة حسب النوع + بطاقة المصروف بالوصف
      expect(find.text('صيانة'), findsWidgets);
      expect(find.text('كهرباء الدور الأول'), findsOneWidget);
    });

    testWidgets('يعرض مصروف المكيف المزروع في التقرير', (tester) async {
      await _seedExpense(
        db,
        type: 'مكيف',
        desc: 'مكيف صالة الاستقبال',
        amount: 120000,
      );
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const ExpensesReportScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('تقرير المصروفات'), findsOneWidget);
      expect(find.text('مكيف'), findsWidgets);
      expect(find.text('مكيف صالة الاستقبال'), findsOneWidget);
    });

    testWidgets('النسخة التفصيلية للرواتب تعرض الموظف المرتبط بالمصروف', (
      tester,
    ) async {
      final emp = await _seedEmployee(db, name: 'سالم علي');
      await _seedExpense(
        db,
        type: 'رواتب',
        desc: 'راتب شهر ديسمبر',
        amount: 300000,
        relatedId: emp.id,
      );
      await tester.pumpWidget(
        _wrap(
          _baseOverrides(db),
          const ExpensesReportScreen(
            title: 'تقرير رواتب الموظفين',
            typeLabel: 'نوع مصروف الراتب',
            includeEmployeeDetails: true,
            allowedTypes: {'رواتب'},
            initialType: 'رواتب',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('تقرير رواتب الموظفين'), findsOneWidget);
      expect(find.text('رواتب'), findsWidgets);
      expect(find.text('راتب شهر ديسمبر'), findsOneWidget);
      expect(find.text('سالم علي'), findsOneWidget);
    });
  });

  group('GuestPaymentsDetailReportScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض تقرير المدفوعات التفصيلي مع حجز نشط وتعديل سعر', (
      tester,
    ) async {
      final room = await _seedRoom(db, number: '101', status: 'occupied');
      final booking = await _seedBooking(
        db,
        room: room,
        guest: 'ضيف مدفوعات تفصيلي',
      );
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      await db
          .into(db.bookingPriceAdjustments)
          .insert(
            BookingPriceAdjustmentsCompanion.insert(
              localUuid: _uid(),
              createdAt: nowMs,
              updatedAt: nowMs,
              lastModified: nowMs,
              bookingLocalUuid: booking.localUuid,
              effectiveHotelDay: _hotelDayToday(),
              amount: const d.Value(150),
              reason: const d.Value('خصم موسمي'),
              isActive: const d.Value(true),
            ),
          );

      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          bookingsListProvider.overrideWith((ref) => Stream.value([booking])),
        ], const GuestPaymentsDetailReportScreen()),
      );
      // مسار _refreshData يقرأ تيار watch() من drift — يحتاج دورة أحداث
      // حقيقية (runAsync) حتى يكتمل داخل FakeAsync قبل pumpAndSettle.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 600)),
      );
      await tester.pumpAndSettle();

      expect(find.text('مارينا هوتيل'), findsOneWidget);
      expect(find.text('تقرير مدفوعات النزلاء التفصيلي'), findsOneWidget);
    });
  });

  group('ActiveBookingsReminderScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض شاشة تذكير المتبقي للحجوزات النشطة', (tester) async {
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          bookingsListProvider.overrideWith((ref) => Stream.value([])),
        ], const ActiveBookingsReminderScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('تذكير المتبقي - حجوزات نشطة'), findsOneWidget);
    });

    testWidgets('يعرض حجزاً نشطاً في قائمة التذكير', (tester) async {
      final room = await _seedRoom(db, number: '102', status: 'occupied');
      final booking = await _seedBooking(
        db,
        room: room,
        guest: 'ضيف تذكير نشط',
      );
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          bookingsListProvider.overrideWith((ref) => Stream.value([booking])),
        ], const ActiveBookingsReminderScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('تذكير المتبقي - حجوزات نشطة'), findsOneWidget);
      expect(find.textContaining('ضيف تذكير نشط'), findsWidgets);
    });
  });

  group('SettingsMaintenanceScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      SharedPreferences.setMockInitialValues({});
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض شاشة صيانة النظام وبطاقات الأدوات', (tester) async {
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const SettingsMaintenanceScreen()),
      );
      // ضخ ثابت بدل pumpAndSettle: بطاقة «معلومات النظام» تُحمّل عبر
      // sqflite_ffi الذي لا يكتمل داخل FakeAsync — بطاقة الأدوات والعنوان
      // يُبنَيان بمعزل عن ذلك (وفق هيكل الشاشة نفسه).
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('صيانة النظام'), findsOneWidget);
      expect(find.text('أدوات الصيانة'), findsOneWidget);
      expect(find.text('تنظيف البيانات المؤقتة'), findsOneWidget);

      // إزالة الشجرة لإيقاف أي مؤشر تحميل متحرك متبقٍ
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 100));
    });
  });

  group('LatePaymentWhatsAppScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض تنبيه تأخر الدفع مع دين متأخر', (tester) async {
      final debt = await _seedDebt(db, guest: 'ضيف متأخر');
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          debtsListProvider.overrideWith((ref) => Stream.value([debt])),
          bookingsListProvider.overrideWith((ref) => Stream.value([])),
        ], const LatePaymentWhatsAppScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('تنبيه تأخر الدفع'), findsOneWidget);
      expect(find.text('ديون معلقة'), findsOneWidget);
      expect(find.text('متأخرة (+30 يوم)'), findsOneWidget);
    });

    testWidgets('يعرض حالة عدم وجود ديون متأخرة', (tester) async {
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          debtsListProvider.overrideWith((ref) => Stream.value([])),
          bookingsListProvider.overrideWith((ref) => Stream.value([])),
        ], const LatePaymentWhatsAppScreen()),
      );
      await tester.pumpAndSettle();

      expect(find.text('تنبيه تأخر الدفع'), findsOneWidget);
      expect(find.text('لا توجد ديون متأخرة'), findsOneWidget);
    });
  });

  group('BookingEditScreen', () {
    late AppDatabase db;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يملأ بيانات الحجز الموجود للتعديل', (tester) async {
      final room = await _seedRoom(db, number: '101', status: 'occupied');
      final booking = await _seedBooking(db, room: room);
      await tester.pumpWidget(
        _wrap([
          ..._baseOverrides(db),
          roomsListProvider.overrideWith((ref) => Stream.value([room])),
        ], BookingEditScreen(existing: booking)),
      );
      await tester.pumpAndSettle();

      expect(find.text('تعديل حجز'), findsOneWidget);
      expect(find.text('اسم النزيل *'), findsOneWidget);
      expect(find.text('ضيف حجز قابل للتعديل'), findsOneWidget);

      // إزالة الشجرة ثم تفريغ مؤقت الـ SyncOnExit (dispose يُلغيه فعلياً
      // — الضخّ الإضافي تفريغ للمهام الصغيرة المتبقية)
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
    });
  });
}
