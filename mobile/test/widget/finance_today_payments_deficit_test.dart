// مسار حرج حديث: بطاقة مدفوعات اليوم → الصندوق والمالية، حيث
// العجز ورد المغادرة الملغي. عقد المستودع مغطى في
// test/unit/list_filter_before_limit_test.dart، لكن طبقة العرض
// (_buildTodayPayments + بطاقة الصندوق في FinanceScreen) تكرر
// مسند الاستبعاد بنفسها ولم تكن مغطاة: انحرافها يعرض ردًا ملغيًا
// في التفاصيل أو يقلب «عجز» إلى «المتبقي» دون أن يلتقطه اختبار.
//
// مبادئ Agentman Webapp Testing مكيّفة لـFlutter:
// - استكشاف ثم فعل: نزرع قاعدة drift حقيقية في الذاكرة ونقرأ
//   الحالة المرسومة فعلًا قبل أي تأكيد، لا نفترضها من الكود.
// - محددات وصفية: نصوص عربية مرئية وأيقونات دلالية، لا مفاتيح
//   داخلية ولا ترتيب عناصر.
// - انتظار حتمي: pumpUntil بحدّ صريح حتى يظهر النص المتوقع
//   (بديل wait_for_selector/networkidle)، لا نوم ثابت ولا
//   pumpAndSettle على بثوث drift التي لا تهدأ.
// - أدلة: takeException() بعد كل رسم + تأكيد غياب ما يجب ألا
//   يظهر (الرد الملغي) كما حضور ما يجب أن يظهر.
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/finance/finance_screen.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/sync_service.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // خط Tajawal الحقيقي كما في اختبارات القوائم: خط الاختبار
    // الافتراضي يضخّم عرض النص العربي ويُنتج فيض تخطيط وهميًا.
    final loader = FontLoader('Tajawal')
      ..addFont(rootBundle.load('assets/fonts/Tajawal-Regular.ttf'))
      ..addFont(rootBundle.load('assets/fonts/Tajawal-Bold.ttf'));
    await loader.load();
  });

  late AppDatabase db;
  late String hotelDay;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    hotelDay = HotelTimeEngine.getHotelDayKey();
  });

  tearDown(() async => db.close());

  Future<int> booking(String uuid, String room, {bool departed = false}) async {
    // مفتاح خارجي: الحجز يشير إلى غرفة موجودة.
    await db
        .into(db.rooms)
        .insert(
          RoomsCompanion.insert(
            localUuid: 'room-$room',
            createdAt: 0,
            updatedAt: 0,
            lastModified: 0,
            roomNumber: room,
            type: 'مزدوجة',
            price: 15000,
            status: departed ? 'شاغرة' : 'محجوزة',
          ),
        );
    return db
        .into(db.bookings)
        .insert(
          BookingsCompanion.insert(
            localUuid: uuid,
            createdAt: 0,
            updatedAt: 0,
            lastModified: 0,
            roomNumber: room,
            guestName: 'نزيل $room',
            guestPhone: '777000000',
            guestNationality: 'يمني',
            checkinDate: hotelDay,
            status: departed ? 'مكتمل' : 'محجوزة',
            actualCheckout: Value(departed ? '$hotelDay 22:45:04' : null),
          ),
        );
  }

  Future<void> payment(
    String uuid,
    double amount, {
    required String room,
    required String notes,
    bool isVoided = false,
    String? referenceNumber,
    String? bookingUuid,
    int? bookingId,
  }) => db
      .into(db.payments)
      .insert(
        PaymentsCompanion.insert(
          localUuid: uuid,
          createdAt: 0,
          updatedAt: 0,
          lastModified: 0,
          amount: amount,
          paymentDate: '$hotelDay 15:00:00',
          paymentMethod: 'نقدي',
          revenueType: 'room',
          hotelDayKey: Value(hotelDay),
          roomNumber: Value(room),
          notes: Value(notes),
          isVoided: Value(isVoided),
          referenceNumber: Value(referenceNumber),
          bookingUuidCache: Value(bookingUuid),
          bookingLocalId: Value(bookingId),
        ),
      );

  Future<void> expense(double amount) => db
      .into(db.expenses)
      .insert(
        ExpensesCompanion.insert(
          localUuid: 'expense-$amount',
          expenseType: 'ديزل',
          description: 'ديزل للمولد',
          amount: amount,
          date: '$hotelDay 15:00:00',
          hotelDayKey: Value(hotelDay),
          createdAt: 0,
          updatedAt: 0,
          lastModified: 0,
        ),
      );

  /// انتظار حتمي بحدّ: زمن حقيقي قصير لبثوث drift ثم pump، حتى
  /// يظهر المحدد الوصفي أو تنفد المحاولات فتفشل بصوت عالٍ.
  Future<void> pumpUntil(WidgetTester tester, Finder finder) async {
    for (var attempt = 0; attempt < 40; attempt++) {
      if (finder.evaluate().isNotEmpty) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 200));
    }
    fail('لم يظهر المحدد خلال الانتظار الحتمي: $finder');
  }

  Future<void> pumpFinance(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          // بثوث ثابتة بدل debounce/SyncService كاملة (نفس نمط
          // اختبارات المصروفات) حتى لا تبقى مؤقتات معلقة.
          simpleNotesUnreadCountProvider.overrideWith(
            (ref) => Stream.value(0),
          ),
          syncStatusProvider.overrideWith(
            (ref) => Stream.value(SyncStatus.idle),
          ),
          // مؤقّت عبور 14:01 (30 ثانية) يبقى معلقًا في زمن الاختبار
          // الوهمي؛ بث ثابت بنفس المفتاح يبقي إجماليات المستودع
          // الحقيقية كما هي دون مؤقّت.
          hotelDayTickerProvider.overrideWith((ref) => Stream.value(hotelDay)),
        ],
        child: MaterialApp(
          theme: buildTheme(),
          home: const Directionality(
            textDirection: TextDirection.rtl,
            child: FinanceScreen(),
          ),
        ),
      ),
    );
    await pumpUntil(tester, find.text('حالة الصندوق'));
  }

  /// فكّ الشجرة صراحة حتى تُغلق اشتراكات drift/debounce قبل
  /// إغلاق القاعدة في tearDown، لا عند إيقاف إطار الاختبار.
  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets(
    'عجز اليوم: الرد الملغي والملغاة خارج التفاصيل والإجمالي، '
    'والرد الصحيح محسوب',
    (tester) async {
      final activeId = await booking('booking-401', '401');
      final departedId = await booking('booking-402', '402', departed: true);
      await payment('today-ok', 15000, room: '401', notes: 'دفعة غرفة 401');
      // رد مغادرة سُجلت بالخطأ ثم عاد الحجز نشطًا بلا مغادرة فعلية.
      await payment(
        'cancelled-refund',
        -134000,
        room: '401',
        notes: 'رد ملغي لا يظهر',
        referenceNumber: 'CHECKOUT_REFUND',
        bookingUuid: 'booking-401',
        bookingId: activeId,
      );
      await payment(
        'voided-payment',
        -9000,
        room: '401',
        notes: 'دفعة ملغاة لا تظهر',
        isVoided: true,
      );
      // رد مغادرة صحيحة: يبقى محسوبًا في إيراد اليوم وتفاصيله.
      await payment(
        'valid-refund',
        -2000,
        room: '402',
        notes: 'رد مغادرة صحيحة',
        referenceNumber: 'CHECKOUT_REFUND',
        bookingUuid: 'booking-402',
        bookingId: departedId,
      );
      await expense(20000);

      await pumpFinance(tester);
      // الإيراد المحسوب 13,000 = 15,000 − 2,000 فقط.
      await pumpUntil(tester, find.text('13,000'));

      expect(tester.takeException(), isNull);
      expect(find.text('الصندوق والمالية'), findsOneWidget);
      expect(find.text('الايراد'), findsOneWidget);
      expect(find.text('13,000'), findsOneWidget);
      expect(find.text('20,000'), findsOneWidget); // مصروفات اليوم
      // 13,000 − 20,000 = عجز 7,000 لا «المتبقي» سالب.
      expect(find.text('عجز'), findsOneWidget);
      expect(find.text('7,000'), findsOneWidget);
      expect(find.text('المتبقي'), findsNothing);
      expect(find.byIcon(Icons.warning_amber), findsOneWidget);

      // التفاصيل: عمليتان محسوبتان فقط، مجمعة بالغرفة.
      expect(find.text('تفاصيل مدفوعات اليوم الفندقي'), findsOneWidget);
      expect(find.text('2 عملية'), findsOneWidget);
      expect(find.text('غرفة 401'), findsOneWidget);
      expect(find.text('15,000'), findsNWidgets(2)); // مجموعة + تفصيل
      expect(find.text('غرفة 402'), findsOneWidget);
      expect(find.text('-2,000'), findsNWidgets(2)); // مجموعة + تفصيل
      expect(find.text('رد مغادرة صحيحة'), findsOneWidget);
      // ما يجب ألا يظهر أبدًا: الرد الملغي والدفعة الملغاة.
      expect(find.text('رد ملغي لا يظهر'), findsNothing);
      expect(find.text('دفعة ملغاة لا تظهر'), findsNothing);
      expect(find.textContaining('134,000'), findsNothing);
      expect(find.textContaining('9,000'), findsNothing);
      await unmount(tester);
    },
  );

  testWidgets('فائض اليوم يعرض «المتبقي» لا «عجز»', (tester) async {
    await booking('booking-101', '101');
    await payment('today-ok', 25000, room: '101', notes: 'دفعة غرفة 101');
    await expense(10000);

    await pumpFinance(tester);
    await pumpUntil(tester, find.text('15,000'));

    expect(tester.takeException(), isNull);
    expect(find.text('25,000'), findsWidgets); // إيراد + مجموعة/تفصيل
    expect(find.text('10,000'), findsOneWidget); // المصروفات
    expect(find.text('المتبقي'), findsOneWidget);
    expect(find.text('15,000'), findsOneWidget);
    expect(find.text('عجز'), findsNothing);
    expect(find.text('1 عملية'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('يوم بلا مدفوعات: تفاصيل فارغة ومتبقٍّ صفر بلا عجز', (
    tester,
  ) async {
    await pumpFinance(tester);
    await pumpUntil(tester, find.text('لا توجد مدفوعات اليوم'));

    expect(tester.takeException(), isNull);
    expect(find.text('0 عملية'), findsOneWidget);
    expect(find.text('المتبقي'), findsOneWidget);
    expect(find.text('عجز'), findsNothing);
    await unmount(tester);
  });
}
