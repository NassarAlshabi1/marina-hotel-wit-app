// ============================================================================
//  Marina Hotel — تقسيم الإقامة عند النقل + الخصم الإداري الكلي
// ============================================================================
//  قرار المالك: الماضي بسعر غرفته الأصلية (baseRate المخزّن في دفتر
//  الليالي) وليلة يوم النقل بالغرفة الجديدة.
//   ① نقل: 5 ليالٍ × 10,000 + ليلة سادسة 20,000 = 70,000.
//   ② مع خصم ليلي 1,000 (سجل تعديل أو خصم إداري قديم) = 64,000
//      في المحرك وStayBalanceCalculator معاً.
//   ③ خصم إداري كلي فوق خصم ليلي: سجل مستقل لا يقلب النوع ولا يرفع
//      المستحق، وبسقف يبقي ريالاً على الأقل لكل ليلة.
//   ④ تغيير سعر الغرفة من تاريخ سريانه فقط (ماضٍ ومستقبلي).
//   ⑤ تحقق applyTemporaryAdjustment + خصم كلي مستقبلي على نطاقه المخطط.
//  لا mock — قاعدة SQLite حقيقية في الذاكرة. مبالغ صحيحة بلا كسور.
// ============================================================================

import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/booking_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/enhanced_booking_calculation_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/stay_balance_calculator.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late EnhancedBookingCalculationService engine;
  late BookingPriceAdjustmentService adjustmentService;

  // «اليوم» هنا هو اليوم الفندقي الجاري لا اليوم التقويمي: خدمات
  // التطبيق (خصم/سعر) تحدّث دفتر الليالي بلحظة الآن الحقيقية، فقبل
  // 14:01 يكون اليوم الفندقي أمس، ولو بُنيت البذرة على اليوم التقويمي
  // لعامل التحديث ليلة أمس المخزّنة (10,000) كليلة نقل جارية وأعاد
  // كتابتها بسعر الغرفة الجديدة (20,000) — +10,000 وهمية.
  late DateTime hotelToday;
  DateTime day(int offset, [int hour = 15]) => DateTime(
        hotelToday.year,
        hotelToday.month,
        hotelToday.day + offset,
        hour,
      );
  String hotelKey(DateTime dt) => HotelTimeEngine.getHotelDayKey(dateTime: dt);

  setUp(() {
    hotelToday = DateTime.parse(HotelTimeEngine.getHotelDayKey());
    db = AppDatabase.forTesting(NativeDatabase.memory());
    engine = EnhancedBookingCalculationService(db);
    adjustmentService = BookingPriceAdjustmentService(db);
  });

  tearDown(() => db.close());

  Future<void> seedRoom(String number, double price) async {
    await db
        .into(db.rooms)
        .insert(
          RoomsCompanion(
            localUuid: d.Value('room-$number-uuid'),
            roomNumber: d.Value(number),
            type: const d.Value('عادية'),
            price: d.Value(price),
            status: const d.Value('محجوزة'),
            createdAt: d.Value(Time.nowEpoch()),
            updatedAt: d.Value(Time.nowEpoch()),
            lastModified: d.Value(Time.nowEpoch()),
          ),
        );
  }

  /// حجز منقول إلى الغرفة 201 (20,000) في يومه السادس؛ دفتر الليالي
  /// يحمل 5 ليالٍ منقضية بسعر الغرفة الأصلية 10,000.
  Future<Booking> seedTransferredBooking({
    double discount = 0,
    String discountType = 'per_night',
    String? checkoutDate,
    double totalPaidCached = 0,
  }) async {
    await seedRoom('201', 20000);
    final bookingId = await db
        .into(db.bookings)
        .insert(
          BookingsCompanion(
            localUuid: const d.Value('booking-transfer-uuid'),
            roomNumber: const d.Value('201'),
            guestName: const d.Value('نزيل منقول'),
            guestPhone: const d.Value('0500000000'),
            guestNationality: const d.Value('يمني'),
            checkinDate: d.Value(day(-5).toIso8601String()),
            checkoutDate: d.Value(checkoutDate),
            status: const d.Value('نشط'),
            discount: d.Value(discount),
            discountType: d.Value(discountType),
            totalPaidCached: d.Value(totalPaidCached),
            createdAt: d.Value(Time.nowEpoch()),
            updatedAt: d.Value(Time.nowEpoch()),
            lastModified: d.Value(Time.nowEpoch()),
          ),
        );
    for (var i = 0; i < 5; i++) {
      final key = hotelKey(day(-5 + i));
      await db
          .into(db.bookingNights)
          .insert(
            BookingNightsCompanion(
              localUuid: d.Value('night-transfer-$i'),
              bookingLocalId: d.Value(bookingId),
              bookingUuidCache: const d.Value('booking-transfer-uuid'),
              hotelDayKey: d.Value(key),
              nightStart: d.Value('${key}T14:01:00'),
              nightEnd: d.Value('${hotelKey(day(-4 + i))}T14:01:00'),
              nightlyRate: const d.Value(10000),
              baseRate: const d.Value(10000),
              adjustment: const d.Value(0),
              finalRate: const d.Value(10000),
              sequence: d.Value(i + 1),
              createdAt: d.Value(Time.nowEpoch()),
              updatedAt: d.Value(Time.nowEpoch()),
              lastModified: d.Value(Time.nowEpoch()),
            ),
          );
    }
    return (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingle();
  }

  Future<void> seedAdjustment(
    Booking booking, {
    required double amount,
    required int type,
    required String mode,
    required String effectiveHotelDay,
    String? endHotelDay,
  }) async {
    final now = Time.nowEpoch();
    await db
        .into(db.bookingPriceAdjustments)
        .insert(
          BookingPriceAdjustmentsCompanion.insert(
            localUuid: 'adj-seed-$now-$amount-$type',
            bookingLocalUuid: booking.localUuid,
            createdAt: now,
            updatedAt: now,
            lastModified: now,
            bookingLocalId: d.Value(booking.id),
            roomNumber: d.Value(booking.roomNumber),
            amount: d.Value(amount),
            effectiveHotelDay: effectiveHotelDay,
            endHotelDay: d.Value(endHotelDay),
            reason: const d.Value('تخفيض موثق للاختبار'),
            adjustmentType: d.Value(type),
            adjustmentMode: d.Value(mode),
          ),
        );
  }

  Map<String, double> storedMap() => {
    for (var i = 0; i < 5; i++) hotelKey(day(-5 + i)): 10000.0,
  };

  group('① تقسيم الإقامة عند النقل', () {
    test('5×10,000 ماضية + ليلة النقل 20,000 = 70,000', () async {
      final booking = await seedTransferredBooking();
      final breakdown = await engine.calculateNightlyBreakdown(
        booking,
        now: day(0),
      );
      expect(breakdown.length, 6);
      expect(
        breakdown.map((n) => n.baseRate).toList(),
        [10000, 10000, 10000, 10000, 10000, 20000],
      );
      final financials = await engine.calculateFinancials(
        booking,
        now: day(0),
      );
      expect(financials.totalDue, 70000);
    });

    test('خصم ليلي 1,000 بسجل تعديل = 64,000 محركاً وحاسبة', () async {
      final booking = await seedTransferredBooking(totalPaidCached: 64000);
      await seedAdjustment(
        booking,
        amount: 1000,
        type: 0,
        mode: 'per_night',
        effectiveHotelDay: hotelKey(day(-5)),
      );
      final financials = await engine.calculateFinancials(
        booking,
        now: day(0),
      );
      expect(financials.totalDue, 64000);

      final adjustments = await adjustmentService.getActiveAdjustments(
        booking.localUuid,
      );
      final stay = StayBalanceCalculator.calculate(
        booking,
        roomRate: 20000,
        priceAdjustments: adjustments,
        storedNightBaseRates: storedMap(),
        now: day(0),
      );
      expect(stay.actualNightsSpent, 6);
      expect(stay.consumedCost, 64000);
      expect(stay.totalPaidNights, 6);
      expect(stay.hasAnomaly, isFalse);
    });

    test('خصم إداري ليلي قديم 1,000 = 64,000 محركاً وحاسبة', () async {
      final booking = await seedTransferredBooking(
        discount: 1000,
        totalPaidCached: 64000,
      );
      final financials = await engine.calculateFinancials(
        booking,
        now: day(0),
      );
      expect(financials.totalDue, 64000);

      final stay = StayBalanceCalculator.calculate(
        booking,
        roomRate: 20000,
        storedNightBaseRates: storedMap(),
        now: day(0),
      );
      expect(stay.consumedCost, 64000);
      expect(stay.totalPaidNights, 6);
    });
  });

  group('③ الخصم الإداري الكلي فوق الخصم الليلي', () {
    test('سجل مستقل: لا قلب للنوع ولا رفع للمستحق', () async {
      final booking = await seedTransferredBooking(discount: 1000);
      final plan = await adjustmentService.planAdminTotalDiscount(booking);
      expect(plan.maxAmount, greaterThan(6000));

      await adjustmentService.applyTemporaryAdjustment(
        bookingLocalUuid: booking.localUuid,
        amount: 6000,
        type: AdjustmentType.discount,
        mode: AdjustmentMode.total,
        effectiveHotelDay: plan.effectiveHotelDay,
        endHotelDay: plan.endHotelDay,
        reason: 'خصم إداري كلي من شاشة الدفع',
        appliedBy: 'admin',
      );

      final after = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(booking.id))).getSingle();
      // الخصم الليلي باقٍ كما هو — لم يُجمع فوقه ولم يُقلب كلياً.
      expect(after.discount, 1000);
      expect(after.discountType, 'per_night');

      final financials = await engine.calculateFinancials(
        after,
        now: day(0),
      );
      // 64,000 − 6,000 = 58,000 (لا زيادة ولا تصفير).
      expect(financials.totalDue, 58000);
    });

    test('السقف يبقي ريالاً لكل ليلة ويُرفض ما فوقه', () async {
      expect(
        BookingPriceAdjustmentService.maxTotalDiscountForNightHeadrooms([
          9,
          9,
        ]),
        18,
      );
      expect(
        BookingPriceAdjustmentService.maxTotalDiscountForNightHeadrooms([
          1,
          100,
        ]),
        2,
      );
      expect(
        BookingPriceAdjustmentService.maxTotalDiscountForNightHeadrooms([
          0,
          100,
        ]),
        0,
      );

      final booking = await seedTransferredBooking(discount: 1000);
      final plan = await adjustmentService.planAdminTotalDiscount(booking);
      await expectLater(
        adjustmentService.applyTemporaryAdjustment(
          bookingLocalUuid: booking.localUuid,
          amount: plan.maxAmount + 1,
          type: AdjustmentType.discount,
          mode: AdjustmentMode.total,
          effectiveHotelDay: plan.effectiveHotelDay,
          endHotelDay: plan.endHotelDay,
          reason: 'خصم إداري كلي من شاشة الدفع',
          appliedBy: 'admin',
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('خصم كلي قديم ضخم لا يصفّر المستحق في المحرك', () async {
      final booking = await seedTransferredBooking(
        discount: 999999,
        discountType: 'total',
      );
      final financials = await engine.calculateFinancials(
        booking,
        now: day(0),
      );
      // ريال واحد لكل ليلة من الليالي الست.
      expect(financials.totalDue, 6);
    });

    test('الخصم الكلي القائم يدخل حارس التعديلات', () async {
      final booking = await seedTransferredBooking(
        discount: 60000,
        discountType: 'total',
      );
      await expectLater(
        adjustmentService.applyTemporaryAdjustment(
          bookingLocalUuid: booking.localUuid,
          amount: 100,
          type: AdjustmentType.discount,
          mode: AdjustmentMode.perNight,
          effectiveHotelDay: hotelKey(day(0)),
          reason: 'تخفيض إضافي',
          appliedBy: 'admin',
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('لا ليالٍ مجانية'),
          ),
        ),
      );
    });

    test('حارس الخصم القديم يستخدم سعر الماضي المخزّن لا غرفة النقل',
        () async {
      final booking = await seedTransferredBooking();
      // 10,000/ليلة تصفّر الليالي الماضية (10,000) رغم أن غرفة
      // النقل الحالية 20,000.
      await expectLater(
        adjustmentService.assertLegacyDiscountNoFreeNights(
          booking: booking,
          discount: 10000,
          discountType: 'per_night',
        ),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        adjustmentService.assertLegacyDiscountNoFreeNights(
          booking: booking,
          discount: 999999,
          discountType: 'total',
        ),
        throwsA(isA<ArgumentError>()),
      );
      // خصم سليم يمر.
      await adjustmentService.assertLegacyDiscountNoFreeNights(
        booking: booking,
        discount: 1000,
        discountType: 'per_night',
      );
    });
  });

  group('④ تغيير سعر الغرفة من تاريخ سريانه فقط', () {
    test('سريان ماضٍ: ما قبله بالقديم ومنه بالجديد', () async {
      await seedRoom('101', 10000);
      final bookingId = await db
          .into(db.bookings)
          .insert(
            BookingsCompanion(
              localUuid: const d.Value('booking-price-uuid'),
              roomNumber: const d.Value('101'),
              guestName: const d.Value('نزيل سعر'),
              guestPhone: const d.Value('0500000000'),
              guestNationality: const d.Value('يمني'),
              checkinDate: d.Value(day(-5).toIso8601String()),
              status: const d.Value('نشط'),
              discount: const d.Value(0),
              discountType: const d.Value('per_night'),
              createdAt: d.Value(Time.nowEpoch()),
              updatedAt: d.Value(Time.nowEpoch()),
              lastModified: d.Value(Time.nowEpoch()),
            ),
          );
      for (var i = 0; i < 5; i++) {
        final key = hotelKey(day(-5 + i));
        await db
            .into(db.bookingNights)
            .insert(
              BookingNightsCompanion(
                localUuid: d.Value('night-price-$i'),
                bookingLocalId: d.Value(bookingId),
                bookingUuidCache: const d.Value('booking-price-uuid'),
                hotelDayKey: d.Value(key),
                nightStart: d.Value('${key}T14:01:00'),
                nightEnd: d.Value('${hotelKey(day(-4 + i))}T14:01:00'),
                nightlyRate: const d.Value(10000),
                baseRate: const d.Value(10000),
                adjustment: const d.Value(0),
                finalRate: const d.Value(10000),
                sequence: d.Value(i + 1),
                createdAt: d.Value(Time.nowEpoch()),
                updatedAt: d.Value(Time.nowEpoch()),
                lastModified: d.Value(Time.nowEpoch()),
              ),
            );
      }

      final result = await PriceAdjustmentService(db).applyRoomPriceChange(
        roomNumber: '101',
        oldPrice: 10000,
        newPrice: 12000,
        appliedBy: 'admin',
        effectiveFrom: day(-2, 15),
      );
      expect(result.success, isTrue);

      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(bookingId))).getSingle();
      final financials = await engine.calculateFinancials(
        booking,
        now: day(0),
      );
      // 3 ليالٍ قبل السريان × 10,000 + 3 من السريان × 12,000.
      expect(financials.totalDue, 66000);
    });

    test('سريان مستقبلي: ليلة اليوم بالسعر السابق', () async {
      final booking = await seedTransferredBooking();
      // الغرفة الحالية 20,000؛ تغيير مجدول بعد يومين إلى 25,000.
      final result = await PriceAdjustmentService(db).applyRoomPriceChange(
        roomNumber: '201',
        oldPrice: 20000,
        newPrice: 25000,
        appliedBy: 'admin',
        effectiveFrom: day(2, 15),
      );
      expect(result.success, isTrue);

      final financials = await engine.calculateFinancials(
        booking,
        now: day(0),
      );
      // الماضي 5×10,000 + ليلة اليوم بالسابق 20,000 (لا 25,000).
      expect(financials.totalDue, 70000);
    });
  });

  group('⑤ تحقق الإدخال والخصم الكلي المستقبلي', () {
    test('مبلغ غير موجب أو تاريخ تالف يُرفض قبل الإدراج', () async {
      final booking = await seedTransferredBooking();
      final todayKey = hotelKey(day(0));
      for (final amount in [0, -5000]) {
        await expectLater(
          adjustmentService.applyTemporaryAdjustment(
            bookingLocalUuid: booking.localUuid,
            amount: amount,
            type: AdjustmentType.discount,
            effectiveHotelDay: todayKey,
          ),
          throwsA(isA<ArgumentError>()),
        );
      }
      for (final badDate in ['2026-02-30', 'ليس-تاريخاً', '2026/01/01']) {
        await expectLater(
          adjustmentService.applyTemporaryAdjustment(
            bookingLocalUuid: booking.localUuid,
            amount: 1000,
            type: AdjustmentType.discount,
            effectiveHotelDay: badDate,
          ),
          throwsA(isA<ArgumentError>()),
        );
      }
      await expectLater(
        adjustmentService.applyTemporaryAdjustment(
          bookingLocalUuid: booking.localUuid,
          amount: 1000,
          type: AdjustmentType.discount,
          mode: AdjustmentMode.total,
          effectiveHotelDay: hotelKey(day(2)),
          endHotelDay: hotelKey(day(1)),
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        await adjustmentService.getActiveAdjustments(booking.localUuid),
        isEmpty,
      );
    });

    test('خصم كلي مستقبلي ضخم يُفحص على نطاقه المخطط', () async {
      final booking = await seedTransferredBooking(
        checkoutDate: day(10).toIso8601String(),
      );
      // نطاق مخطط 3 ليالٍ مستقبلية × 20,000: 60,000 تصفّرها.
      await expectLater(
        adjustmentService.applyTemporaryAdjustment(
          bookingLocalUuid: booking.localUuid,
          amount: 60000,
          type: AdjustmentType.discount,
          mode: AdjustmentMode.total,
          effectiveHotelDay: hotelKey(day(2)),
          endHotelDay: hotelKey(day(4)),
          reason: 'خصم مستقبلي',
          appliedBy: 'admin',
        ),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('لا ليالٍ مجانية'),
          ),
        ),
      );
      // 57,000 على 3 ليالٍ = 19,000/ليلة، يبقى 1,000 — يُقبل.
      final accepted = await adjustmentService.applyTemporaryAdjustment(
        bookingLocalUuid: booking.localUuid,
        amount: 57000,
        type: AdjustmentType.discount,
        mode: AdjustmentMode.total,
        effectiveHotelDay: hotelKey(day(2)),
        endHotelDay: hotelKey(day(4)),
        reason: 'خصم مستقبلي',
        appliedBy: 'admin',
      );
      expect(accepted.amount, 57000);

      // مفتوح بلا نهاية حتى المغادرة المخططة (+2..+10 = 9 ليالٍ):
      // 180,000 = 20,000/ليلة تصفّرها رغم أن بدايته مستقبلية.
      await expectLater(
        adjustmentService.applyTemporaryAdjustment(
          bookingLocalUuid: booking.localUuid,
          amount: 180000,
          type: AdjustmentType.discount,
          mode: AdjustmentMode.total,
          effectiveHotelDay: hotelKey(day(2)),
          reason: 'خصم مستقبلي مفتوح',
          appliedBy: 'admin',
        ),
        throwsA(isA<ArgumentError>()),
      );
    });
  });
}
