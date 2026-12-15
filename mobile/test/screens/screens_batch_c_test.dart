// اختبارات widget مجمّعة — دفعة C.
//
// تغطي: شاشة معالجة المدفوعات للحجز (الأثقل في المشروع)، تقرير سحبيات
// الرواتب، وتبويب رفع البيانات إلى Cloudflare D1 في النسخ الاحتياطي —
// مع قاعدة بيانات في الذاكرة ومزوّدات مُستبدلة بقيم ثابتة لتجنّب المؤقتات
// المعلّقة (نفس أنماط دفعتَي A و B).
//
// قواعد الاتصال بالشبكة في هذه الدفعة:
// - حفظ الدفعة يكتب محلياً فقط عبر PaymentsRepository.create (يتطلب
//   PaymentSessionContext.start قبل الكتابة) — نداء pushLocalChanges
//   بعد الحفظ يُستبدل بمدير مزامنة وهمي بلا شبكة (_NoopSyncManager).
// - زر الرفع في تبويب D1 معطّل افتراضياً (يتطلب فحص اتصال شبكي ناجحاً)
//   ويُتحقق من تعطيله في الاختبار — لا يُضغط إطلاقاً.
import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/providers/appwrite_providers.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/payments/booking_payment_screen.dart';
import 'package:marina_hotel_mobile/screens/reports/salary_withdrawals_report_screen.dart';
import 'package:marina_hotel_mobile/screens/settings/backup/tabs/cloudflare_d1_tab.dart';
import 'package:marina_hotel_mobile/services/appwrite_sync_manager.dart'
    hide SyncStatus; // تعارض الاسم مع SyncStatus في sync_service.dart
import 'package:marina_hotel_mobile/services/auth_local_store.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_session_context.dart';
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

/// مدير مزامنة وهمي: يجعل نداء pushLocalChanges بعد حفظ الدفعة محلياً
/// عمليّة بلا أي أثر شبكي (المسار الحقيقي يتصل بـ Appwrite).
class _NoopSyncManager implements AppwriteSyncManager {
  @override
  Future<int> pushLocalChanges({bool retryProcessingImmediately = false}) async {
    return 0;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _NoopAuthAccountCache implements AuthAccountCache {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String value) async {}
}

AuthLocalStore _offlineAuthLocalStore() => AuthLocalStore(
  accountCache: _NoopAuthAccountCache(),
  cloudAccountsLoader: ({bool includeInactive = false}) async => {},
);

Widget _wrap(List<Override> overrides, Widget child) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(home: child),
  );
}

int _seq = 0;
String _uid() => 'scr-c-${_seq++}';

String _hotelDayToday() => HotelTimeEngine.getHotelDayKey();

String _fmtDate(DateTime dt) =>
    '${dt.year.toString().padLeft(4, '0')}-'
    '${dt.month.toString().padLeft(2, '0')}-'
    '${dt.day.toString().padLeft(2, '0')}';

Future<Room> _seedRoom(
  AppDatabase db, {
  required String number,
  String status = 'occupied',
  double price = 15000,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db.into(db.rooms).insert(
        RoomsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          roomNumber: number,
          type: 'double',
          price: price,
          status: status,
        ),
      );
  return (db.select(db.rooms)..where((t) => t.roomNumber.equals(number)))
      .getSingle();
}

/// حجز نشط دخل قبل يومين — ليالٍ محسوبة > 0 ومتبقٍ > 0 لتدفق الدفع.
Future<Booking> _seedBooking(
  AppDatabase db, {
  required Room room,
  String guest = 'ضيف دفعات',
  String phone = '777123456',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final checkin = _fmtDate(DateTime.now().subtract(const Duration(days: 2)));
  await db.into(db.bookings).insert(
        BookingsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          roomNumber: room.roomNumber,
          guestName: guest,
          guestPhone: phone,
          guestNationality: 'يمني',
          checkinDate: checkin,
          status: 'محجوزة',
        ),
      );
  return (db.select(db.bookings)..where((t) => t.guestName.equals(guest)))
      .getSingle();
}

Future<Payment> _seedPayment(
  AppDatabase db, {
  required Booking booking,
  double amount = 5000,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final today = _hotelDayToday();
  await db.into(db.payments).insert(
        PaymentsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          bookingLocalId: d.Value(booking.id),
          roomNumber: d.Value(booking.roomNumber),
          amount: amount,
          paymentDate: '$today 10:00:00',
          paymentMethod: 'نقدي',
          revenueType: 'room',
          hotelDayKey: d.Value(today),
        ),
      );
  return (db.select(db.payments)
        ..where((p) => p.bookingLocalId.equals(booking.id)))
      .getSingle();
}

Future<Employee> _seedEmployee(AppDatabase db, {required String name}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await db.into(db.employees).insert(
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
  return (db.select(db.employees)..where((t) => t.name.equals(name)))
      .getSingle();
}

/// سحبة راتب مزروعة في اليوم الفندقي الحالي (النطاق الافتراضي للتقرير).
Future<void> _seedWithdrawal(
  AppDatabase db, {
  required Employee employee,
  double amount = 25000,
  String reason = 'سلفة من الراتب',
  String description = 'سحب نقدي تجريبي من الراتب',
  String recorderName = 'admin',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final today = _hotelDayToday();
  await db.into(db.salaryWithdrawals).insert(
        SalaryWithdrawalsCompanion.insert(
          localUuid: _uid(),
          createdAt: nowMs,
          updatedAt: nowMs,
          lastModified: nowMs,
          employeeId: employee.id,
          employeeUuid: d.Value(employee.localUuid.toLowerCase()),
          amount: amount,
          withdrawDate: today,
          reason: d.Value(reason),
          hotelDayKey: d.Value(today),
          withdrawalType: const d.Value('سحب نقدي'),
          description: d.Value(description),
          recorderName: d.Value(recorderName),
        ),
      );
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

/// مزوّدات شاشة الدفع الحية (كانت StreamBuilders) — تُستبدل بتيارات ثابتة
/// مبنية من صفوف مزروعة حتى لا تعتمد الاختبارات على تيارات drift الحية.
List<Override> _paymentOverrides({
  required Booking booking,
  required Room room,
  List<Payment> payments = const <Payment>[],
}) {
  return [
    liveBookingProvider.overrideWith((ref, _) => Stream.value(booking)),
    liveRoomByNumberProvider.overrideWith((ref, _) => Stream.value(room)),
    bookingPriceAdjustmentsProvider.overrideWith(
      (ref, _) => Stream.value(const <BookingPriceAdjustment>[]),
    ),
    bookingNightsProvider.overrideWith(
      (ref, _) => Stream.value(const <BookingNight>[]),
    ),
    bookingPaymentsDirectProvider.overrideWith(
      (ref, _) => Stream.value(payments),
    ),
  ];
}

/// إزالة الشجرة ثم تفريغ كل مؤقتات الـ debounce المعلّقة (نمط دفعة B).
Future<void> _flushTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

class _PaymentRouteHost extends StatelessWidget {
  const _PaymentRouteHost({required this.booking});

  final Booking booking;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: ElevatedButton(
          key: const ValueKey<String>('open-payment-screen'),
          onPressed: () {
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => BookingPaymentScreen(
                  booking: booking,
                  refreshDerivedFieldsOnInit: false,
                  listenToHotelDayTicker: false,
                ),
              ),
            );
          },
          child: const Text('فتح شاشة الدفع'),
        ),
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // تهيئة locale data لـ intl — بطاقة ملخص الدفع تنسّق التواريخ بـ
    // DateFormat('dd/MM/yyyy HH:mm', 'en') وترمي LocaleDataException بدونه.
    await initializeDateFormatting();
  });

  tearDownAll(PaymentSessionContext.clear);

  // تخزين إعدادات D1 الآمن يستدعي قناة flutter_secure_storage — بلا محاكي
  // يرمي MissingPluginException عند فتح التبويب. القراءة تعيد null (توكن فارغ).
  const MethodChannel secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(secureStorageChannel, (call) async => null);

  group('BookingPaymentScreen', () {
    late AppDatabase db;

    setUp(() {
      // تعطيل النسخ التلقائي حتى لا يبدأ onDataChange مؤقتات debounce
      // بعد الكتابة المحلية للدفعة.
      SharedPreferences.setMockInitialValues(<String, Object>{
        'auto_backup_enabled': false,
      });
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    testWidgets('يعرض عنوان معالجة المدفوعات وبيانات النزيل والحجز',
        (tester) async {
      final room = await _seedRoom(db, number: '101');
      final booking =
          await _seedBooking(db, room: room, guest: 'ضيف دفعات تجريبي');
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          ..._paymentOverrides(booking: booking, room: room),
        ],
        BookingPaymentScreen(
          booking: booking,
          refreshDerivedFieldsOnInit: false,
          listenToHotelDayTicker: false,
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('معالجة المدفوعات'), findsOneWidget);
      expect(find.text('ضيف دفعات تجريبي'), findsOneWidget);
      // بطاقة الملخص: رقم الغرفة والهاتف ورقاقات المبالغ
      expect(find.textContaining('غرفة 101'), findsWidgets);
      expect(find.text('الإجمالي'), findsWidgets);
      expect(find.text('المدفوع'), findsWidgets);
      expect(find.text('المتبقي'), findsWidgets);
      // نقطة إدخال إضافة دفعة: شريط التبويبات ورأس نموذج الدفع
      expect(find.text('دفعة جديدة'), findsOneWidget);
      expect(find.text('الإجراءات'), findsOneWidget);
      expect(find.text('إضافة دفعة جديدة'), findsOneWidget);
    });

    testWidgets('يعرض آخر مبلغ مدفوع مع دفعة مزروعة', (tester) async {
      final room = await _seedRoom(db, number: '102');
      final booking = await _seedBooking(db, room: room, guest: 'ضيف دفعة سابقة');
      final payment =
          await _seedPayment(db, booking: booking, amount: 5000);
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          ..._paymentOverrides(booking: booking, room: room, payments: [payment]),
        ],
        BookingPaymentScreen(
          booking: booking,
          refreshDerivedFieldsOnInit: false,
          listenToHotelDayTicker: false,
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('آخر مبلغ مدفوع'), findsOneWidget);
      // المبلغ المنسّق يظهر في بطاقة آخر دفعة ورقاقة «المدفوع»
      expect(find.text('5,000'), findsWidgets);
      // القيمة المتبقية تعكس خصم الدفعة المزروعة من الإجمالي
      expect(find.text('المتبقي'), findsWidgets);

      await _flushTimers(tester);
    });

    testWidgets('يفتح نافذة إضافة دفعة نقدي ويغلقها بالإلغاء', (tester) async {
      final room = await _seedRoom(db, number: '103');
      final booking = await _seedBooking(db, room: room, guest: 'ضيف نافذة الدفع');
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          ..._paymentOverrides(booking: booking, room: room),
        ],
        BookingPaymentScreen(
          booking: booking,
          refreshDerivedFieldsOnInit: false,
          listenToHotelDayTicker: false,
        ),
      ));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('نقدي'));
      await tester.tap(find.text('نقدي'));
      await tester.pumpAndSettle();

      expect(find.text('دفع نقدي'), findsOneWidget);
      expect(find.text('المبلغ*'), findsOneWidget);
      expect(find.text('ملاحظات (اختياري)'), findsOneWidget);
      expect(find.text('تسجيل الدفعة'), findsOneWidget);

      // إلغاء يغلق النافذة دون أي كتابة
      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('دفع نقدي'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets('يسجل دفعة محلياً عبر زر الدفع السريع ويكتبها في قاعدة البيانات',
        (tester) async {
      final room = await _seedRoom(db, number: '104');
      // بلا هاتف: يتخطى مسار رسالة واتساب بعد الحفظ المحلي.
      final booking =
          await _seedBooking(db, room: room, guest: 'ضيف دفعة محلية', phone: '');
      PaymentSessionContext.start(
        userId: 1,
        userName: 'admin',
        sessionUuid: 'test-session',
      );
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          ..._paymentOverrides(booking: booking, room: room),
          // حفظ الدفعة يشغّل pushLocalChanges — بديل وهمي بلا شبكة
          appwriteSyncManagerProvider.overrideWithValue(_NoopSyncManager()),
        ],
        BookingPaymentScreen(
          booking: booking,
          refreshDerivedFieldsOnInit: false,
          listenToHotelDayTicker: false,
        ),
      ));
      await tester.pumpAndSettle();

      // زر الدفع السريع يفتح نافذة الدفع بمبلغ جاهز (25% من المتبقي)
      await tester.ensureVisible(find.text('25%'));
      await tester.tap(find.text('25%'));
      await tester.pumpAndSettle();

      expect(find.text('دفع نقدي'), findsOneWidget);
      // حقل المبلغ معبأ مسبقاً بالقيمة المحسوبة من المتبقي
      final amountField = tester.widget<TextField>(
        find.widgetWithText(TextField, 'المبلغ*'),
      );
      final enteredAmount = double.parse(amountField.controller!.text);
      expect(enteredAmount, greaterThan(0));

      await tester.tap(find.text('تسجيل الدفعة'));
      // السماح بمعاملة drift المحلية بالاكتمال داخل دورة أحداث حقيقية
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 600)),
      );
      await tester.pumpAndSettle();

      // نافذة إيصال الحفظ الناجح
      expect(find.text('تم تسجيل الدفعة بنجاح'), findsOneWidget);

      // التحقق المحلي: الدفعة مكتوبة فعلاً في قاعدة البيانات في الذاكرة
      final rows = await db.select(db.payments).get();
      expect(rows, hasLength(1));
      expect(rows.first.amount, enteredAmount);
      expect(rows.first.bookingLocalId, booking.id);
      expect(rows.first.revenueType, 'room');

      // إغلاق نافذة الإيصال
      await tester.tap(find.text('إغلاق'));
      await tester.pumpAndSettle();
      // يجب العودة إلى شاشة معالجة المدفوعات، لا إعادة إظهار حوار «دفع نقدي»
      // الذي كان أسفل نافذة الإيصال.
      expect(find.text('دفع نقدي'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets('زر إغلاق إيصال الدفع يغلق شاشة تسجيل الدفع ولا يعيد فتح النموذج',
        (tester) async {
      final room = await _seedRoom(db, number: '106');
      final booking =
          await _seedBooking(db, room: room, guest: 'اختبار إغلاق إيصال الدفع');
      PaymentSessionContext.start(
        userId: 1,
        userName: 'admin',
        sessionUuid: 'test-session-close-receipt',
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ..._baseOverrides(db),
            ..._paymentOverrides(booking: booking, room: room),
            appwriteSyncManagerProvider.overrideWithValue(_NoopSyncManager()),
          ],
          child: MaterialApp(home: _PaymentRouteHost(booking: booking)),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey<String>('open-payment-screen')));
      await tester.pumpAndSettle();
      expect(find.byType(BookingPaymentScreen), findsOneWidget);

      await tester.ensureVisible(find.text('25%'));
      await tester.tap(find.text('25%'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('تسجيل الدفعة'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 600)),
      );
      await tester.pumpAndSettle();

      expect(find.text('تم تسجيل الدفعة بنجاح'), findsOneWidget);
      await tester.tap(find.text('إغلاق'));
      await tester.pumpAndSettle();

      expect(find.byType(BookingPaymentScreen), findsNothing);
      expect(find.byKey(const ValueKey<String>('open-payment-screen')),
          findsOneWidget);

      await _flushTimers(tester);
    });

    testWidgets('تبويب الإجراءات يعرض كشف الحساب مع جدول المدفوعات',
        (tester) async {
      final room = await _seedRoom(db, number: '105');
      final booking =
          await _seedBooking(db, room: room, guest: 'ضيف كشف الحساب');
      final payment =
          await _seedPayment(db, booking: booking, amount: 20000);
      await tester.pumpWidget(_wrap(
        [
          ..._baseOverrides(db),
          ..._paymentOverrides(booking: booking, room: room, payments: [payment]),
        ],
        BookingPaymentScreen(
          booking: booking,
          refreshDerivedFieldsOnInit: false,
          listenToHotelDayTicker: false,
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('الإجراءات'));
      await tester.pumpAndSettle();

      expect(find.text('سجل المدفوعات'), findsOneWidget);
      expect(find.text('إرسال كشف حساب'), findsOneWidget);
      expect(find.text('معلومات الحجز'), findsOneWidget);

      // كشف الحساب يعرض جدول الدفعات المفصّل (يحتاج هاتف النزيل)
      // البطاقة أسفل الشاشة — نمرّر تبويب الإجراءات قبل الضغط
      await tester.ensureVisible(find.text('إرسال كشف حساب'));
      await tester.tap(find.text('إرسال كشف حساب'));
      await tester.pumpAndSettle();
      expect(find.text('العميل'), findsOneWidget);
      expect(find.textContaining('سجل المدفوعات المفصّل'), findsOneWidget);

      // إغلاق الحوار دون إرسال أي شيء
      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.textContaining('سجل المدفوعات المفصّل'), findsNothing);

      await _flushTimers(tester);
    });
  });

  group('SalaryWithdrawalsReportScreen', () {
    late AppDatabase db;

    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> pumpReport(WidgetTester tester) async {
      await tester.pumpWidget(
        _wrap(_baseOverrides(db), const SalaryWithdrawalsReportScreen()),
      );
      // التحميل يقرأ من drift عبر استعلامات متتالية — دورة أحداث حقيقية
      // حتى تكتمل داخل FakeAsync قبل pumpAndSettle (نمط دفعة B).
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 400)),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('يعرض حالة عدم وجود سحبيات ضمن النطاق', (tester) async {
      await pumpReport(tester);

      expect(find.text('تقرير سحبيات الرواتب'), findsOneWidget);
      expect(find.text('لا توجد بيانات'), findsOneWidget);
      // القائمة المنسدلة تعرض خيار «الكل» الافتراضي (قيمة null مطابقة له)
      expect(find.text('الكل'), findsOneWidget);
    });

    testWidgets('يعرض سحبة مزروعة مجمعة تحت اسم الموظف', (tester) async {
      final emp = await _seedEmployee(db, name: 'سالم سحبيات');
      await _seedWithdrawal(
        db,
        employee: emp,
        amount: 25000,
        reason: 'سلفة شهر يناير',
        description: 'سحب نقدي تجريبي من الراتب',
        recorderName: 'admin',
      );
      await pumpReport(tester);

      expect(find.text('تقرير سحبيات الرواتب'), findsOneWidget);
      // بطاقة الموظف الأولى موسّعة افتراضياً (rank <= 3)
      expect(find.text('سالم سحبيات'), findsOneWidget);
      expect(find.textContaining('جميع الموظفين'), findsOneWidget);
      expect(find.text('25,000'), findsWidgets);
      expect(find.text('سلفة شهر يناير'), findsOneWidget);
      expect(find.text('سحب نقدي تجريبي من الراتب'), findsOneWidget);
      expect(find.text('سجّله: admin'), findsOneWidget);
    });

    testWidgets('شريحة فلترة الأسبوع تعيد تحميل التقرير', (tester) async {
      final emp = await _seedEmployee(db, name: 'سالم أسبوع');
      await _seedWithdrawal(db, employee: emp, amount: 10000);
      await pumpReport(tester);

      await tester.tap(find.text('الأسبوع'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 400)),
      );
      await tester.pumpAndSettle();

      // نطاق الأسبوع يشمل اليوم الفندقي → السحبة المزروعة ما تزال ظاهرة
      expect(find.text('تقرير سحبيات الرواتب'), findsOneWidget);
      expect(find.text('سالم أسبوع'), findsOneWidget);
      expect(find.textContaining('جميع الموظفين'), findsOneWidget);
    });

    testWidgets('تصفية التقرير بحسب الموظف من القائمة المنسدلة',
        (tester) async {
      final empA = await _seedEmployee(db, name: 'موظف أ');
      final empB = await _seedEmployee(db, name: 'موظف ب');
      await _seedWithdrawal(
        db,
        employee: empA,
        amount: 10000,
        reason: 'سلفة الموظف أ',
      );
      await _seedWithdrawal(
        db,
        employee: empB,
        amount: 30000,
        reason: 'سلفة الموظف ب',
      );
      await pumpReport(tester);

      expect(find.textContaining('جميع الموظفين'), findsOneWidget);

      await tester.tap(find.text('الكل'));
      await tester.pumpAndSettle();
      // عنصر القائمة (وليس رأس البطاقة خلفها)
      await tester.tap(find.text('موظف أ').last);
      await tester.pumpAndSettle();

      // الشريط الإجمالي يتحول إلى نطاق الموظف المحدد بعملية واحدة
      expect(find.textContaining('سحبيات: موظف أ'), findsOneWidget);
      expect(find.textContaining('جميع الموظفين'), findsNothing);
      // صف السحبة المفلتر فقط ظاهر (سلفة الموظف ب استُبعدت)
      expect(find.text('سلفة الموظف أ'), findsOneWidget);
      expect(find.text('سلفة الموظف ب'), findsNothing);
    });
  });

  group('CloudflareD1Tab', () {
    late AppDatabase db;

    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> pumpTab(WidgetTester tester) async {
      // خط الاختبار يجعل الحروف العربية عريضة جداً فيتفعّم النص الطويل ويصبح
      // أعلى بكثير من شاشة الاختبار (600px) — ListView لا يبني ما دون
      // النطاق فلا نجد الحقول. نستخدم منفذ اختبار عالياً لبناء كل المحتوى.
      tester.view.physicalSize = const Size(800, 8000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        // Scaffold يوفر Material اللازم لـ SwitchListTile/CheckboxListTile
        // (في التطبيق الحقيقي يُستضاف التبويب داخل شاشة إعدادات بـ Scaffold).
        _wrap(
          _baseOverrides(db),
          Scaffold(
            body: CloudflareD1Tab(authLocalStore: _offlineAuthLocalStore()),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 500)),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('يعرض إعدادات الاتصال ويبقي زر الرفع معطلاً قبل الفحص',
        (tester) async {
      await pumpTab(tester);

      expect(find.text('رفع البيانات إلى Cloudflare D1'), findsOneWidget);
      expect(find.text('Account ID'), findsOneWidget);
      expect(find.text('Database ID (uuid)'), findsOneWidget);
      expect(find.text('API Token (صلاحية D1 Edit يُنصح بها)'), findsOneWidget);
      expect(find.text('حفظ'), findsOneWidget);
      expect(find.text('فحص الاتصال والصلاحيات'), findsOneWidget);

      // زر الرفع يتطلب فحص اتصال ناجحاً (dmlAllowed) — بلا شبكة يبقى معطلاً
      final uploadButton = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'رفع البيانات المحددة الآن'),
      );
      expect(uploadButton.onPressed, isNull);
    });

    testWidgets('يعرض الجداول المتزامنة المزروعة مع أعداد الصفوف',
        (tester) async {
      final room = await _seedRoom(db, number: '201');
      await _seedBooking(db, room: room, guest: 'ضيف جداول D1');
      await pumpTab(tester);

      // رأس قائمة الجداول: كل الجداول المتزامنة محددة افتراضياً. إضافة
      // الغرفة والحجز المزروعين إلى صف admin التركيبي في app_users = 3.
      final header =
          tester.widget<Text>(find.textContaining('الجداول (')).data!;
      expect(header.contains('محددة — 3 صف'), isTrue);

      // القائمة الداخلية مصغّرة (200px) — انتقل حتى يتأكد الاختبار من بناء
      // صف الغرف فعلياً، بدلاً من تخمين مسافة سحب ثابتة.
      await tester.scrollUntilVisible(
        find.text('rooms'),
        100,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.text('rooms'), findsOneWidget);
    });

    testWidgets('إظهار كل الجداول يستثني جداول البنية التحتية ويسمح بتفريغ التحديد',
        (tester) async {
      await pumpTab(tester);

      // في الوضع الافتراضي: جداول مزامنة Appwrite فقط
      expect(find.text('app_sessions'), findsNothing);

      await tester.tap(find.text('جداول مزامنة Appwrite Cloud فقط'));
      await tester.pumpAndSettle();

      // وضع «كل الجداول»: جدول محلي غير متزامن يظهر
      expect(find.text('app_sessions'), findsOneWidget);
      // جداول البنية التحتية (outbox / sync_*) تبقى مستثناة
      expect(find.text('outbox'), findsNothing);
      expect(find.text('sync_remote_meta'), findsNothing);

      // زر «لا شيء» يفرّغ التحديد بالكامل (الرأس يعرض صفر صفوف محددة)
      await tester.tap(find.text('لا شيء'));
      await tester.pumpAndSettle();
      expect(find.textContaining('محددة — 0 صف'), findsOneWidget);
    });
  });
}
