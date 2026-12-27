// خيارات الزيادة/التخفيض: عيوب مثبتة أُصلحت + مسار دخول
// كامل من قسم إدارة الضيوف (زر بالصلاحية ← حوار ← اختيار
// زيادة/تخفيض ← معاينة ← تأكيد وحفظ ← تحديث التسوية).
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/screens/settings/price_adjustment_settlement_section.dart';
import 'package:marina_hotel_mobile/services/guest_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/guest_settlement_engine.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/utils/hotel_day_ticker.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';
import 'package:shared_preferences/shared_preferences.dart';

DateTime _day(int offset) {
  final today = DateTime.parse(Time.hotelDayKey());
  return DateTime.utc(today.year, today.month, today.day + offset);
}

String _key(int offset) => GuestSettlementEngine.formatDay(_day(offset));

BookingPriceAdjustment _adj({
  required String uuid,
  required int amount,
  required String from,
  String? reason = 'سبب موثق',
  int? appliedAt,
}) => BookingPriceAdjustment(
  localUuid: uuid,
  createdAt: 0,
  updatedAt: 0,
  lastModified: 0,
  createdAtEpoch: 0,
  lastModifiedEpoch: 0,
  version: 1,
  origin: 'local',
  vectorClock: '{}',
  deviceId: '',
  syncTimestamp: 0,
  id: 0,
  bookingLocalUuid: 'booking-uuid',
  bookingLocalId: 1,
  roomNumber: '201',
  amount: amount.toDouble(),
  effectiveHotelDay: from,
  isActive: true,
  reason: reason,
  bookingUuid: 'booking-uuid',
  adjustmentType: 1,
  adjustmentMode: 'per_night',
  appliedAt: appliedAt,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('محرك: تداخل وإقرار جمع', () {
    test('first أسبق سرياناً وsecond لاحق مهما كان ترتيب الإدخال', () {
      final earlier = _adj(uuid: 'earlier', amount: 1000, from: '2026-02-01');
      final later = _adj(uuid: 'later', amount: 500, from: '2026-03-01');
      final overlaps = GuestSettlementEngine.overlaps([later, earlier]);
      expect(overlaps, hasLength(1));
      expect(overlaps.single.firstUuid, 'earlier');
      expect(overlaps.single.secondUuid, 'later');
    });

    test('إقرار جمع على أسبق سرياناً أحدث إنشاءً يجمع فوق القائم', () {
      // زيادة قائمة تبدأ الشهر القادم، وإضافة اليوم بإقرار جمع
      // فوقها: أيام التداخل مجموع الزيادتين لا استبدال.
      final existing = _adj(
        uuid: 'existing',
        amount: 2000,
        from: '2026-03-01',
        appliedAt: 1000,
      );
      final added = _adj(
        uuid: 'added',
        amount: 1000,
        from: '2026-02-01',
        reason: 'زيادة مجمعة [جمع-مقر]',
        appliedAt: 2000,
      );
      final day = GuestSettlementEngine.parseDay('2026-03-10')!;
      expect(
        GuestSettlementEngine.effectiveShareForDay(existing, day, [
          existing,
          added,
        ]),
        2000,
      );
      expect(
        GuestSettlementEngine.effectiveShareForDay(added, day, [
          existing,
          added,
        ]),
        1000,
      );
      // إقرار أقدم من القائم لا يرفع كبت فترة لاحقة بلا إقرارها.
      final oldAck = _adj(
        uuid: 'old-ack',
        amount: 1000,
        from: '2026-02-01',
        reason: 'قديمة [جمع-مقر]',
        appliedAt: 500,
      );
      expect(
        GuestSettlementEngine.effectiveShareForDay(existing, day, [
          existing,
          oldAck,
        ]),
        0,
      );
    });
  });

  group('خدمة وواجهة إدارة الضيوف', () {
    late AppDatabase db;
    late GuestPriceAdjustmentService service;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      db = AppDatabase.forTesting(NativeDatabase.memory());
      service = GuestPriceAdjustmentService(db);
    });

    tearDown(() async {
      await db.close();
    });

    Future<Booking> seed({int nights = 10, int checkinOffset = -9}) async {
      final now = Time.nowEpoch();
      await db
          .into(db.rooms)
          .insert(
            RoomsCompanion(
              localUuid: Value(IdGen.uuid()),
              roomNumber: const Value('201'),
              type: const Value('standard'),
              price: const Value(15000),
              status: const Value('occupied'),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      final bookingUuid = IdGen.uuid();
      await db
          .into(db.bookings)
          .insert(
            BookingsCompanion(
              localUuid: Value(bookingUuid),
              roomNumber: const Value('201'),
              guestName: const Value('نزيل خيارات'),
              guestPhone: const Value('0500000000'),
              guestNationality: const Value('يمني'),
              checkinDate: Value(_key(checkinOffset)),
              status: const Value('checked_in'),
              calculatedNights: Value(nights),
              expectedNights: Value(nights),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.localUuid.equals(bookingUuid))).getSingle();
      for (var i = 0; i < nights; i++) {
        final day = _day(checkinOffset + i);
        await db
            .into(db.bookingNights)
            .insert(
              BookingNightsCompanion(
                localUuid: Value(IdGen.uuid()),
                bookingLocalId: Value(booking.id),
                bookingUuidCache: Value(bookingUuid),
                hotelDayKey: Value(GuestSettlementEngine.formatDay(day)),
                nightStart: Value(
                  '${GuestSettlementEngine.formatDay(day)}T14:01:00',
                ),
                nightEnd: Value(
                  '${GuestSettlementEngine.formatDay(day.add(const Duration(days: 1)))}T12:00:00',
                ),
                nightlyRate: const Value(15000),
                baseRate: const Value(15000),
                adjustment: const Value(0),
                finalRate: const Value(15000),
                sequence: Value(i + 1),
                createdAt: Value(now),
                updatedAt: Value(now),
                lastModified: Value(now),
              ),
            );
      }
      return booking;
    }

    test('تخفيض من الجاري بعد انتهاء الزيادة مرفوض لا صامت', () async {
      final booking = await seed();
      final surcharge = await service.add(
        bookingId: booking.id,
        draft: PriceAdjustmentDraft(
          amount: 2000,
          type: 1,
          mode: 'per_night',
          fromDay: _day(-9),
          toDay: _day(-5),
          reason: 'زيادة منتهية',
        ),
      );
      await expectLater(
        service.reduceFromSurcharge(
          adjustmentUuid: surcharge.localUuid,
          amount: 1000,
          fromDay: _day(0),
          meaning: ReductionMeaning.belowBase,
          reason: 'تخفيض بعد الانتهاء',
        ),
        throwsA(anything),
      );
      expect(await service.activeAdjustments(booking.id), hasLength(1));
    });

    test('تخفيض تفاوضي مكرر خلال 10 ثوانٍ لا يضاعف', () async {
      final booking = await seed();
      final now = DateTime.now();
      final first = await service.negotiateDecrease(
        bookingId: booking.id,
        decreasePerNight: 1000,
        fromDay: _day(0),
        reason: 'تفاوض تخفيض',
        now: now,
      );
      final second = await service.negotiateDecrease(
        bookingId: booking.id,
        decreasePerNight: 1000,
        fromDay: _day(0),
        reason: 'تفاوض تخفيض',
        now: now.add(const Duration(seconds: 3)),
        overlapAcknowledged: true,
      );
      expect(second.localUuid, first.localUuid);
      expect(await service.activeAdjustments(booking.id), hasLength(1));
    });

    test('خصم مقطوع لحجز مستقبلي بلا ليالٍ منقضية مرفوض بوضوح', () async {
      final booking = await seed(nights: 0, checkinOffset: 5);
      await expectLater(
        service.addSettlementDiscount(
          bookingId: booking.id,
          amount: 5000,
          reason: 'خصم مبكر',
        ),
        throwsA(anything),
      );
      expect(await service.activeAdjustments(booking.id), isEmpty);
    });

    testWidgets('مسار كامل: زر صلاحية ← زيادة بمعاينة وحفظ ← تخفيض', (
      tester,
    ) async {
      final booking = await seed();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PriceAdjustmentSettlementSection(
                booking: booking,
                db: db,
                canDiscountPayments: true,
                canViewPriceAdjustments: true,
                canRetroactive: true,
                appliedBy: 'المدير',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final addButton = find.text('إضافة زيادة / تخفيض مؤرخة');
      expect(addButton, findsOneWidget);
      await tester.ensureVisible(addButton);
      await tester.tap(addButton);
      await tester.pumpAndSettle();
      expect(find.text('المبلغ بالريال (صحيح)'), findsOneWidget);

      // زيادة 2,000 من اليوم الفندقي الحالي (الافتراضي).
      await tester.enterText(find.byType(TextField).first, '2000');
      await tester.pumpAndSettle();
      expect(find.textContaining('معاينة التسوية'), findsOneWidget);
      expect(find.textContaining('152,000'), findsWidgets);
      final confirm = find.text('تأكيد المعاينة والحفظ');
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(find.textContaining('تم حفظ تعديل السعر'), findsOneWidget);
      expect(find.textContaining('زيادة'), findsWidgets);
      var settlement = await service.currentSettlement(booking.id);
      expect(settlement.totalDue, 152000);

      // تخفيض 1,000 من اليوم باختيار النوع وسبب إلزامي.
      await tester.ensureVisible(addButton);
      await tester.tap(addButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('زيادة').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('تخفيض').last);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '1000');
      await tester.enterText(find.byType(TextField).last, 'تخفيض متفق عليه');
      await tester.pumpAndSettle();
      expect(find.textContaining('151,000'), findsWidgets);
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      settlement = await service.currentSettlement(booking.id);
      expect(settlement.totalDue, 151000);
      expect(await service.activeAdjustments(booking.id), hasLength(2));
      HotelDayTicker.instance.dispose();
    });
  });
}
