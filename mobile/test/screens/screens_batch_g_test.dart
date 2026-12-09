// اختبارات widget أعمق لشاشة معالجة المدفوعات — دفعة G.
//
// تغطي مساحات لم تغطها دفعة C في BookingPaymentScreen:
// - التبديل بين تبويبَي «دفعة جديدة» و«الإجراءات» ومحتوى بطاقة معلومات الحجز.
// - نافذة كشف الحساب: بطاقة العميل + جدول الدفعات المفصّل + معاينة رسالة
//   واتساب، وحالة غياب رقم الهاتف.
// - نافذة الدفع بتحويل بنكي (حقلا البنك والمرجع) مع الإلغاء دون كتابة.
//   ملاحظة موثّقة: نافذة الدفع بطريقة البطاقة (آخر 4 أرقام) غير قابلة
//   للوصول من الواجهة — شبكة طرق الدفع في الشاشة تُظهر طرقتين فقط
//   (نقدي وتحويل بنكي) على السطر `[PaymentMethod.cash, PaymentMethod.transfer]`،
//   فلا يوجد أي زر يفتح حوار البطاقة؛ تم التحقق من غياب حقل البطاقة في
//   نافذة التحويل بدلاً منها.
// - تحقق المبلغ الفارغ (يرجى إدخال مبلغ صحيح) وتحذير تجاوز المتبقي
//   (حوار معالجة الفائض) والإلغاء دون أي كتابة.
// - تحذير الخصم المتجاوز للمتبقي في حوار «خصم مبلغ».
// - توليد الفاتورة الشاملة وطباعة الإيصال عبر قناة الطباعة المحاكاة
//   net.nfet.printing (نمط payment_models_full_test).
// - شاشة تاريخ المدفوعات عند الضغط على أيقونة السجل.
//
// قواعد الاتصال بالشبكة في هذه الدفعة (نفس قواعد دفعة C):
// - قاعدة بيانات drift في الذاكرة فقط؛ كل حفظ دفعة يكون محلياً عبر
//   PaymentsRepository.create (يتطلب PaymentSessionContext.start).
// - pushLocalChanges بعد الحفظ يُستبدل بمدير مزامنة وهمي بلا شبكة.
// - الطباعة/الإيصال/الفاتورة تُبنى محلياً وتُمرَّر عبر قناة طباعة محاكاة.
import 'dart:async' show unawaited;

import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:marina_hotel_mobile/providers/cloudflare_providers.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/payments/booking_payment_screen.dart';
import 'package:marina_hotel_mobile/services/cloudflare_sync_manager.dart'
    hide SyncStatus; // تعارض الاسم مع SyncStatus في sync_service.dart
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
  Future<int> pushLocalChanges({
    bool retryProcessingImmediately = false,
  }) async {
    return 0;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

const MethodChannel _printingChannel = MethodChannel('net.nfet.printing');

void _mockPrintingChannel() {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(_printingChannel, (call) async {
        if (call.method == 'printPdf') {
          final args = call.arguments as Map<dynamic, dynamic>;
          // المحاكاة تحاكي المنصة: تطلب من المكوّن بناء مستند PDF عبر
          // onLayout ثم تُبلغ اكتمال الطباعة عبر onCompleted.
          unawaited(
            Future<void>.microtask(() async {
              const codec = StandardMethodCodec();
              await TestDefaultBinaryMessengerBinding
                  .instance
                  .defaultBinaryMessenger
                  .handlePlatformMessage(
                    _printingChannel.name,
                    codec.encodeMethodCall(
                      MethodCall('onLayout', <String, dynamic>{
                        'job': args['job'],
                        'width': args['width'],
                        'height': args['height'],
                        'marginLeft': args['marginLeft'],
                        'marginTop': args['marginTop'],
                        'marginRight': args['marginRight'],
                        'marginBottom': args['marginBottom'],
                      }),
                    ),
                    (ByteData? reply) {},
                  );
              await TestDefaultBinaryMessengerBinding
                  .instance
                  .defaultBinaryMessenger
                  .handlePlatformMessage(
                    _printingChannel.name,
                    codec.encodeMethodCall(
                      MethodCall('onCompleted', <String, dynamic>{
                        'job': args['job'],
                        'completed': true,
                      }),
                    ),
                    (ByteData? reply) {},
                  );
            }),
          );
          return null;
        }
        return null;
      });
}

Widget _wrap(List<Override> overrides, Widget child) {
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp(home: child),
  );
}

int _seq = 0;
String _uid() => 'scr-g-${_seq++}';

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
  await db
      .into(db.rooms)
      .insert(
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
  return (db.select(
    db.rooms,
  )..where((t) => t.roomNumber.equals(number))).getSingle();
}

/// حجز نشط دخل قبل يومين — ليالٍ محسوبة > 0 ومتبقٍ > 0 لتدفق الدفع.
Future<Booking> _seedBooking(
  AppDatabase db, {
  required Room room,
  required String guest,
  String phone = '777123456',
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final checkin = _fmtDate(DateTime.now().subtract(const Duration(days: 2)));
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
          guestPhone: phone,
          guestNationality: 'يمني',
          checkinDate: checkin,
          status: 'محجوزة',
        ),
      );
  return (db.select(
    db.bookings,
  )..where((t) => t.guestName.equals(guest))).getSingle();
}

Future<Payment> _seedPayment(
  AppDatabase db, {
  required Booking booking,
  double amount = 5000,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  final today = _hotelDayToday();
  await db
      .into(db.payments)
      .insert(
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
  return (db.select(
    db.payments,
  )..where((p) => p.bookingLocalId.equals(booking.id))).getSingle();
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // تهيئة locale data لـ intl — بطاقة الملخص تنسّق التواريخ بـ
    // DateFormat('dd/MM/yyyy HH:mm') ومستندات الإيصال/الفاتورة تنسّق بالعربية.
    await initializeDateFormatting();
    await initializeDateFormatting('ar');
    _mockPrintingChannel();
  });

  tearDownAll(PaymentSessionContext.clear);

  group('BookingPaymentScreen — تغطية أعمق', () {
    late AppDatabase db;

    setUp(() {
      // تعطيل النسخ التلقائي والمزامنة حتى لا تُنشأ مؤقتات debounce
      // ولا أي اتصال بعد الكتابات المحلية.
      SharedPreferences.setMockInitialValues(<String, Object>{
        'appwrite_sync_enabled': false,
        'auto_backup_enabled': false,
      });
      // flutter_test يفرّغ محاكيات القنوات بين الاختبارات — نعيد تسجيل
      // قناة الطباعة قبل كل اختبار.
      _mockPrintingChannel();
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> pumpScreen(
      WidgetTester tester, {
      required Booking booking,
      required Room room,
      List<Payment> payments = const <Payment>[],
      bool withNoopSyncManager = false,
    }) async {
      await tester.pumpWidget(
        _wrap(
          [
            ..._baseOverrides(db),
            ..._paymentOverrides(
              booking: booking,
              room: room,
              payments: payments,
            ),
            if (withNoopSyncManager)
              appwriteSyncManagerProvider.overrideWithValue(_NoopSyncManager()),
          ],
          BookingPaymentScreen(
            booking: booking,
            refreshDerivedFieldsOnInit: false,
            listenToHotelDayTicker: false,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'التبديل بين تبويبَي دفعة جديدة والإجراءات يعرض محتوى مختلفاً',
      (tester) async {
        final room = await _seedRoom(db, number: '301');
        final booking = await _seedBooking(
          db,
          room: room,
          guest: 'ضيف التبويبات',
        );
        await pumpScreen(tester, booking: booking, room: room);

        // التبويب الافتراضي: نموذج الدفع الجديد
        expect(find.text('معالجة المدفوعات'), findsOneWidget);
        expect(find.text('إضافة دفعة جديدة'), findsOneWidget);
        expect(find.text('دفعات سريعة'), findsOneWidget);
        expect(find.text('نقدي'), findsOneWidget);
        expect(find.text('تحويل بنكي'), findsOneWidget);
        // بطاقات الإجراءات غير مبنية قبل فتح التبويب
        expect(find.text('عرض الفاتورة الشاملة'), findsNothing);
        expect(find.text('معلومات الحجز'), findsNothing);

        await tester.tap(find.text('الإجراءات'));
        await tester.pumpAndSettle();

        // بطاقات الإجراءات
        expect(find.text('عرض الفاتورة الشاملة'), findsOneWidget);
        expect(find.text('سجل المدفوعات'), findsOneWidget);
        expect(find.text('تسجيل المغادرة'), findsOneWidget);
        expect(find.text('مغادرة مبكرة / مردود'), findsOneWidget);
        expect(find.text('إرسال كشف حساب'), findsOneWidget);
        // بطاقة معلومات الحجز داخل نفس التبويب
        expect(find.text('معلومات الحجز'), findsOneWidget);
        expect(find.text('رقم الحجز'), findsOneWidget);
        expect(find.text('تاريخ الوصول'), findsOneWidget);
        expect(find.text('الحالة'), findsOneWidget);
        // شريط المتبقي وأزرار الدين/الخصم (admin + متبقي > 0)
        expect(find.text('إنشاء دين'), findsOneWidget);
        expect(find.text('خصم مبلغ'), findsOneWidget);

        // العودة إلى تبويب الدفع الجديد
        await tester.tap(find.text('دفعة جديدة'));
        await tester.pumpAndSettle();
        expect(find.text('دفعات سريعة'), findsOneWidget);
        expect(find.text('إضافة دفعة جديدة'), findsOneWidget);
        expect(find.text('عرض الفاتورة الشاملة'), findsNothing);

        await _flushTimers(tester);
      },
    );

    testWidgets('بطاقة معلومات الحجز تعرض قيم الحجز المزروع', (tester) async {
      final room = await _seedRoom(db, number: '302');
      final booking = await _seedBooking(
        db,
        room: room,
        guest: 'ضيف المعلومات',
      );
      await pumpScreen(tester, booking: booking, room: room);

      await tester.tap(find.text('الإجراءات'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('معلومات الحجز'));
      await tester.pumpAndSettle();

      // قيم الصفوف: رقم الحجز localUuid وتاريخ الوصول والحالة
      expect(find.text(booking.localUuid), findsOneWidget);
      expect(find.text(booking.checkinDate.split(' ').first), findsOneWidget);
      expect(find.text(booking.status), findsOneWidget);

      await _flushTimers(tester);
    });

    testWidgets(
      'حوار كشف الحساب يعرض بطاقة العميل وجدول الدفعات ومعاينة الرسالة',
      (tester) async {
        final room = await _seedRoom(db, number: '303');
        final booking = await _seedBooking(db, room: room, guest: 'ضيف الكشف');
        final payment = await _seedPayment(db, booking: booking, amount: 20000);
        // الشاشة تبني الملخص من المزوّد المستبدل وليس من قاعدة البيانات مباشرة
        await pumpScreen(
          tester,
          booking: booking,
          room: room,
          payments: [payment],
        );

        await tester.tap(find.text('الإجراءات'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('إرسال كشف حساب'));
        await tester.tap(find.text('إرسال كشف حساب'));
        await tester.pumpAndSettle();

        // بطاقة معلومات العميل والإقامة
        expect(find.text('العميل'), findsOneWidget);
        // الاسم يظهر في بطاقة الملخص خلف الحوار وفي صف العميل داخل الحوار
        expect(find.text('ضيف الكشف'), findsWidgets);
        expect(find.text('الغرفة'), findsOneWidget);
        expect(find.text('الهاتف'), findsOneWidget);
        expect(find.text('الإجمالي'), findsWidgets);
        expect(find.text('المدفوع'), findsWidgets);
        expect(find.text('المتبقي'), findsWidgets);
        // جدول المدفوعات المفصّل يعرض الدفعة المزروعة
        expect(find.textContaining('سجل المدفوعات المفصّل'), findsOneWidget);
        expect(find.text('20,000'), findsWidgets);

        // معاينة رسالة واتساب مخفية افتراضياً — الزر يظهرها مع عدّاد الأحرف
        expect(find.textContaining('/1000 حرف'), findsNothing);
        await tester.ensureVisible(find.text('معاينة رسالة WhatsApp'));
        await tester.tap(find.text('معاينة رسالة WhatsApp'));
        await tester.pumpAndSettle();
        expect(find.textContaining('/1000 حرف'), findsOneWidget);

        // إلغاء يغلق الحوار دون إرسال أي شيء
        await tester.tap(find.text('إلغاء'));
        await tester.pumpAndSettle();
        expect(find.textContaining('سجل المدفوعات المفصّل'), findsNothing);

        await _flushTimers(tester);
      },
    );

    testWidgets('كشف الحساب بلا رقم هاتف يظهر رسالة ولا يفتح الحوار', (
      tester,
    ) async {
      final room = await _seedRoom(db, number: '304');
      final booking = await _seedBooking(
        db,
        room: room,
        guest: 'ضيف بلا هاتف',
        phone: '',
      );
      await pumpScreen(tester, booking: booking, room: room);

      await tester.tap(find.text('الإجراءات'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('إرسال كشف حساب'));
      await tester.tap(find.text('إرسال كشف حساب'));
      await tester.pumpAndSettle();

      expect(find.text('لا يوجد رقم هاتف للعميل'), findsOneWidget);
      // لم يُفتح حوار الكشف
      expect(find.textContaining('سجل المدفوعات المفصّل'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets(
      'نافذة الدفع بتحويل بنكي تعرض حقلي البنك والمرجع وتُلغى دون كتابة',
      (tester) async {
        final room = await _seedRoom(db, number: '305');
        final booking = await _seedBooking(
          db,
          room: room,
          guest: 'ضيف التحويل',
        );
        await pumpScreen(tester, booking: booking, room: room);

        await tester.ensureVisible(find.text('تحويل بنكي'));
        await tester.tap(find.text('تحويل بنكي'));
        await tester.pumpAndSettle();

        expect(find.text('دفع تحويل بنكي'), findsOneWidget);
        expect(find.widgetWithText(TextField, 'المبلغ*'), findsOneWidget);
        expect(find.widgetWithText(TextField, 'اسم البنك'), findsOneWidget);
        expect(
          find.widgetWithText(TextField, 'رقم المرجع/الشيك'),
          findsOneWidget,
        );
        expect(
          find.widgetWithText(TextField, 'ملاحظات (اختياري)'),
          findsOneWidget,
        );
        // حقل آخر 4 أرقام خاص بطريقة البطاقة — لا يظهر في نافذة التحويل
        // (نافذة البطاقة نفسها غير قابلة للوصول من الواجهة — انظر ترويسة الملف)
        expect(find.text('آخر 4 أرقام من البطاقة'), findsNothing);

        // تعبئة الحقول ثم الإلغاء — لا كتابة
        await tester.enterText(
          find.widgetWithText(TextField, 'المبلغ*'),
          '7000',
        );
        await tester.enterText(
          find.widgetWithText(TextField, 'اسم البنك'),
          'بنك التنمية',
        );
        await tester.enterText(
          find.widgetWithText(TextField, 'رقم المرجع/الشيك'),
          'TRF-90',
        );
        // إلغاء تركيز الحقل الأخير قبل الإغلاق — وميض المؤشر أثناء أنيميشن
        // الخروج يعيد بناء الحقول بعد dispose المتحكمات (نمط .then(dispose)
        // في الشاشة — خلل debug في الوضع التجريبي فقط)
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await tester.tap(find.text('إلغاء'));
        await tester.pumpAndSettle();
        expect(find.text('دفع تحويل بنكي'), findsNothing);

        final rows =
            await tester.runAsync(() => db.select(db.payments).get()) ??
            <Payment>[];
        expect(rows, isEmpty);

        await _flushTimers(tester);
      },
    );

    testWidgets('المبلغ الفارغ يعرض رسالة تحقق ولا يسجل دفعة', (tester) async {
      final room = await _seedRoom(db, number: '306');
      final booking = await _seedBooking(db, room: room, guest: 'ضيف التحقق');
      await pumpScreen(tester, booking: booking, room: room);

      await tester.ensureVisible(find.text('نقدي'));
      await tester.tap(find.text('نقدي'));
      await tester.pumpAndSettle();
      expect(find.text('دفع نقدي'), findsOneWidget);

      // المبلغ فارغ — لا يُقبل حفظ
      await tester.tap(find.text('تسجيل الدفعة'));
      await tester.pumpAndSettle();

      expect(find.text('يرجى إدخال مبلغ صحيح'), findsOneWidget);
      // الحوار ما يزال مفتوحاً
      expect(find.text('دفع نقدي'), findsOneWidget);

      final rows =
          await tester.runAsync(() => db.select(db.payments).get()) ??
          <Payment>[];
      expect(rows, isEmpty);

      await tester.tap(find.text('إلغاء'));
      await tester.pumpAndSettle();
      expect(find.text('دفع نقدي'), findsNothing);

      await _flushTimers(tester);
    });

    testWidgets(
      'الدفعة الأكبر من المتبقي تفتح حوار معالجة الفائض والإلغاء يمنع الكتابة',
      (tester) async {
        final room = await _seedRoom(db, number: '307');
        final booking = await _seedBooking(db, room: room, guest: 'ضيف الفائض');
        await pumpScreen(
          tester,
          booking: booking,
          room: room,
          withNoopSyncManager: true,
        );

        await tester.ensureVisible(find.text('نقدي'));
        await tester.tap(find.text('نقدي'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextField, 'المبلغ*'),
          '999999',
        );
        await tester.tap(find.text('تسجيل الدفعة'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 700)),
        );
        await tester.pumpAndSettle();

        // حوار اختيار معالجة الفائض فوق نافذة الدفع
        expect(find.text('المبلغ يتجاوز المتبقي'), findsOneWidget);
        // قيمة الفائض (السطر المنتهي بنقطتين) — النص العام يظهر أيضاً في
        // سؤال «كيف تريد معالجة المبلغ الفائض؟»
        expect(find.textContaining('المبلغ الفائض:'), findsOneWidget);
        expect(find.text('تمديد الإقامة'), findsOneWidget);
        expect(find.text('التفاوض على سعر الغرفة'), findsOneWidget);

        // إلغاء حوار الفائض (فوق حوار الدفع) ثم إلغاء نافذة الدفع — بلا كتابة
        await tester.tap(find.text('إلغاء').last);
        await tester.pumpAndSettle();
        expect(find.text('دفع نقدي'), findsOneWidget);
        // إلغاء تركيز حقل المبلغ قبل إغلاق النافذة — وميض المؤشر أثناء
        // أنيميشن الخروج يعيد بناء الحقول بعد dispose المتحكمات
        // (نمط .then(dispose) في الشاشة — خلل debug في الوضع التجريبي فقط)
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await tester.tap(find.text('إلغاء'));
        await tester.pumpAndSettle();
        expect(find.text('دفع نقدي'), findsNothing);

        final rows =
            await tester.runAsync(() => db.select(db.payments).get()) ??
            <Payment>[];
        expect(rows, isEmpty);

        await _flushTimers(tester);
      },
    );

    testWidgets('عرض الفاتورة الشاملة يبني PDF عبر قناة الطباعة المحاكاة', (
      tester,
    ) async {
      final room = await _seedRoom(db, number: '308');
      final booking = await _seedBooking(db, room: room, guest: 'ضيف الفاتورة');
      await _seedPayment(db, booking: booking, amount: 10000);
      await pumpScreen(tester, booking: booking, room: room);

      await tester.tap(find.text('الإجراءات'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('عرض الفاتورة الشاملة'));
      await tester.tap(find.text('عرض الفاتورة الشاملة'));

      // بناء الفاتورة (خطوط عربية + PDF + قناة الطباعة) — دورة أحداث حقيقية
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1200)),
      );
      await tester.pumpAndSettle();

      // بلا أي خطأ: لا رسالة «خطأ في إنشاء الفاتورة» والشاشة ما تزال معروضة
      expect(find.textContaining('خطأ في إنشاء الفاتورة'), findsNothing);
      expect(find.text('معالجة المدفوعات'), findsOneWidget);

      await _flushTimers(tester);
    });

    testWidgets('حفظ دفعة سريعة ثم طباعة الإيصال عبر القناة المحاكاة', (
      tester,
    ) async {
      final room = await _seedRoom(db, number: '309');
      // بلا هاتف: يتخطى مسار رسالة واتساب بعد الحفظ المحلي.
      final booking = await _seedBooking(
        db,
        room: room,
        guest: 'ضيف الإيصال',
        phone: '',
      );
      PaymentSessionContext.start(
        userId: 1,
        userName: 'admin',
        sessionUuid: 'test-session',
      );
      await pumpScreen(
        tester,
        booking: booking,
        room: room,
        withNoopSyncManager: true,
      );

      // زر الدفع السريع يفتح نافذة الدفع بمبلغ جاهز (25% من المتبقي)
      await tester.ensureVisible(find.text('25%'));
      await tester.tap(find.text('25%'));
      await tester.pumpAndSettle();

      expect(find.text('دفع نقدي'), findsOneWidget);
      final amountField = tester.widget<TextField>(
        find.widgetWithText(TextField, 'المبلغ*'),
      );
      final enteredAmount = double.parse(amountField.controller!.text);
      expect(enteredAmount, greaterThan(0));

      await tester.tap(find.text('تسجيل الدفعة'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 700)),
      );
      await tester.pumpAndSettle();

      // نافذة إيصال الحفظ الناجح
      expect(find.text('تم تسجيل الدفعة بنجاح'), findsOneWidget);

      // طباعة الإيصال — تمر بقناة net.nfet.printing المحاكاة دون أخطاء
      await tester.tap(find.text('طباعة إيصال'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1200)),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('خطأ في إنشاء الإيصال'), findsNothing);

      // التحقق المحلي: الدفعة مكتوبة فعلاً في قاعدة البيانات في الذاكرة
      final rows =
          await tester.runAsync(() => db.select(db.payments).get()) ??
          <Payment>[];
      expect(rows, hasLength(1));
      expect(rows.first.amount, enteredAmount);
      expect(rows.first.bookingLocalId, booking.id);
      expect(rows.first.paymentMethod, 'نقدي');

      await _flushTimers(tester);
    });

    testWidgets(
      'أيقونة سجل المدفوعات تفتح شاشة تاريخ المدفوعات بمحتوى الدفعة',
      (tester) async {
        final room = await _seedRoom(db, number: '310');
        final booking = await _seedBooking(db, room: room, guest: 'ضيف السجل');
        await _seedPayment(db, booking: booking, amount: 8000);
        await pumpScreen(tester, booking: booking, room: room);

        // أيقونة السجل في شريط التطبيق أعلى الشاشة
        await tester.tap(
          find.descendant(
            of: find.byType(AppBar),
            matching: find.byIcon(Icons.history),
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 500)),
        );
        await tester.pumpAndSettle();

        expect(find.text('تاريخ المدفوعات'), findsOneWidget);
        expect(find.text('إجمالي المدفوعات'), findsOneWidget);
        expect(find.text('8,000'), findsWidgets);
        expect(find.textContaining('عدد المدفوعات'), findsOneWidget);

        await _flushTimers(tester);
      },
    );

    testWidgets('خصم يتجاوز المتبقي يظهر تحذيراً ولا يعدل الحجز', (
      tester,
    ) async {
      final room = await _seedRoom(db, number: '311');
      final booking = await _seedBooking(db, room: room, guest: 'ضيف الخصم');
      // منفذ اختبار أعرض — حوار الخصم يفيض 8px في عرض 800 مع الخط التجريبي
      // العريض جدّاً للعربية (نمط دفعة C في CloudflareD1Tab)
      tester.view.physicalSize = const Size(1200, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await pumpScreen(tester, booking: booking, room: room);

      await tester.tap(find.text('الإجراءات'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('خصم مبلغ'));
      await tester.tap(find.text('خصم مبلغ'));
      await tester.pumpAndSettle();

      expect(find.text('خصم مبلغ من الليالي الفعلية'), findsOneWidget);
      expect(find.text('إجمالي الفاتورة'), findsOneWidget);
      expect(find.text('المدفوع'), findsWidgets);
      expect(find.text('المتبقي'), findsWidgets);

      // حقل المبلغ داخل الحوار — أدخل قيمة تتجاوز المتبقي
      final dialogField = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(dialogField.first, '999999');
      await tester.tap(find.text('تطبيق الخصم'));
      await tester.pumpAndSettle();

      expect(find.textContaining('مبلغ الخصم يتجاوز المتبقي'), findsOneWidget);

      // الحجز لم يتغير: الخصم ما يزال صفراً
      final updated = await tester.runAsync(
        () => (db.select(
          db.bookings,
        )..where((b) => b.id.equals(booking.id))).getSingle(),
      );
      expect(updated, isNotNull);
      expect(updated!.discount, 0);

      await _flushTimers(tester);
    });
  });
}
