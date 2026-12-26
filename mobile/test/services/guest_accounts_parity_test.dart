// حسابات النزلاء — مطابقة Kotlin 1.0.0.253 / Dart المرجعي:
// نقل مقسّم الإقامة، خصم إداري كلي لا يصنع ليالي مجانية ولا يدمر
// الليلي، خصم مجمّد، ردّ نقدي ذري بلا ازدواج، رصيد دائن سالب،
// تمديد بالسعر الحدي، حسم معلّقة فردي، مبالغ صحيحة بلا كسور.
// قاعدة SQLite حقيقية في الذاكرة، بلا mock.

import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/providers/auth_provider.dart';
import 'package:marina_hotel_mobile/services/booking_derived_fields_service.dart';
import 'package:marina_hotel_mobile/services/booking_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/checkout_refund_service.dart';
import 'package:marina_hotel_mobile/services/enhanced_booking_calculation_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_session_context.dart';
import 'package:marina_hotel_mobile/services/payment_void_service.dart';
import 'package:marina_hotel_mobile/services/stay_balance_calculator.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late EnhancedBookingCalculationService engine;
  late BookingPriceAdjustmentService adjustments;

  // اليوم الفندقي الجاري مرجعاً حتى لا يقلب حدّ 14:01 نتيجة الاختبار.
  late DateTime hotelToday;
  DateTime day(int offset, [int hour = 15]) => DateTime(
    hotelToday.year,
    hotelToday.month,
    hotelToday.day + offset,
    hour,
  );
  String key(DateTime dt) => HotelTimeEngine.getHotelDayKey(dateTime: dt);

  setUp(() {
    hotelToday = DateTime.parse(HotelTimeEngine.getHotelDayKey());
    db = AppDatabase.forTesting(NativeDatabase.memory());
    engine = EnhancedBookingCalculationService(db);
    adjustments = BookingPriceAdjustmentService(db);
    PaymentSessionContext.start(userId: 1, userName: 'اختبار');
  });

  tearDown(() async {
    PaymentSessionContext.clear();
    await db.close();
  });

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

  /// حجز في غرفة 201 (20,000) يومه السادس؛ 5 ليالٍ منقضية مخزّنة
  /// بسعر غرفته الأصلية 10,000.
  Future<Booking> seedTransferred({
    double discount = 0,
    String discountType = 'per_night',
    double totalPaidCached = 0,
    String? checkoutDate,
  }) async {
    await seedRoom('201', 20000);
    final id = await db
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
      final k = key(day(-5 + i));
      await db
          .into(db.bookingNights)
          .insert(
            BookingNightsCompanion(
              localUuid: d.Value('night-transfer-$i'),
              bookingLocalId: d.Value(id),
              bookingUuidCache: const d.Value('booking-transfer-uuid'),
              hotelDayKey: d.Value(k),
              nightStart: d.Value('${k}T14:01:00'),
              nightEnd: d.Value('${key(day(-4 + i))}T14:01:00'),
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
    return (db.select(db.bookings)..where((b) => b.id.equals(id))).getSingle();
  }

  Future<void> seedPayment(
    Booking booking, {
    required String uuid,
    required double amount,
    bool pending = false,
    String? hotelDayKey,
  }) async {
    final now = Time.nowEpoch();
    await db
        .into(db.payments)
        .insert(
          PaymentsCompanion(
            localUuid: d.Value(uuid),
            bookingLocalId: d.Value(booking.id),
            bookingUuidCache: d.Value(booking.localUuid),
            roomNumber: d.Value(booking.roomNumber),
            amount: d.Value(amount),
            paymentDate: d.Value(day(0).toIso8601String()),
            paymentMethod: const d.Value('نقدي'),
            revenueType: const d.Value('room'),
            hotelDayKey: d.Value(hotelDayKey ?? key(day(0))),
            isPendingBalance: d.Value(pending),
            createdAt: d.Value(now),
            updatedAt: d.Value(now),
            lastModified: d.Value(now),
          ),
        );
  }

  test('نقل: 5×10,000 ماضية + ليلة النقل 20,000 = 70,000', () async {
    final booking = await seedTransferred();
    final breakdown = await engine.calculateNightlyBreakdown(
      booking,
      now: day(0),
    );
    expect(breakdown.map((n) => n.baseRate), [
      10000,
      10000,
      10000,
      10000,
      10000,
      20000,
    ]);
    final fin = await engine.calculateFinancials(booking, now: day(0));
    expect(fin.totalDue, 70000);
  });

  test('خصم ليلي قديم 1,000 فوق النقل = 64,000 محركاً وحاسبة', () async {
    final booking = await seedTransferred(
      discount: 1000,
      totalPaidCached: 64000,
    );
    final fin = await engine.calculateFinancials(booking, now: day(0));
    expect(fin.totalDue, 64000);
    final stay = StayBalanceCalculator.calculate(
      booking,
      roomRate: 20000,
      storedNightBaseRates: {
        for (var i = 0; i < 5; i++) key(day(-5 + i)): 10000.0,
      },
      now: day(0),
    );
    expect(stay.consumedCost, 64000);
  });

  test('خصم إداري كلي مستقل: لا يدمر الليلي ولا يرفع المستحق', () async {
    final booking = await seedTransferred(discount: 1000);
    final plan = await adjustments.planAdminTotalDiscount(booking);
    // هوامش: 5×(9,000-1) + (19,000-1) بتوزيع متساوٍ على 6 ليالٍ.
    expect(plan.maxAmount, 53994);
    await adjustments.applyTemporaryAdjustment(
      bookingLocalUuid: booking.localUuid,
      amount: 6000,
      type: AdjustmentType.discount,
      mode: AdjustmentMode.total,
      effectiveHotelDay: plan.effectiveHotelDay,
      endHotelDay: plan.endHotelDay,
      reason: 'خصم إداري كلي من شاشة الدفع',
      // إقرار صريح بجمعه مع الخصم الليلي الإرثي القائم.
      legacyAcknowledged: true,
    );
    final after = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(booking.id))).getSingle();
    expect(after.discount, 1000);
    expect(after.discountType, 'per_night');
    final fin = await engine.calculateFinancials(after, now: day(0));
    expect(fin.totalDue, 58000);
  });

  test('سقف الخصم الكلي يبقي ريالاً/ليلة ويُرفض ما فوقه', () async {
    final booking = await seedTransferred();
    final plan = await adjustments.planAdminTotalDiscount(booking);
    await expectLater(
      adjustments.applyTemporaryAdjustment(
        bookingLocalUuid: booking.localUuid,
        amount: plan.maxAmount + 1,
        type: AdjustmentType.discount,
        mode: AdjustmentMode.total,
        effectiveHotelDay: plan.effectiveHotelDay,
        endHotelDay: plan.endHotelDay,
        reason: 'خصم إداري كلي',
      ),
      throwsStateError,
    );
  });

  test('خصم كلي قديم ضخم لا يصفّر المستحق (ريال/ليلة)', () async {
    final booking = await seedTransferred(
      discount: 999999,
      discountType: 'total',
    );
    final fin = await engine.calculateFinancials(booking, now: day(0));
    // توزيع تناسبي: أصغر ليلة 10,000 من 70,000 فالأرضية
    // ceil(70,000/10,000)=7 حتى تبقى حصتها ريالاً.
    expect(fin.totalDue, 7);
  });

  test('خصم كلي مجمّد عند التمديد: التمديد بالسعر الحدي الكامل', () async {
    final booking = await seedTransferred(
      discount: 6000,
      discountType: 'total',
      checkoutDate: day(0).toIso8601String(),
    );
    // مستحق 6 ليالٍ 70,000 − 6,000 مجمّد = 64,000؛ ليلة سابعة 20,000.
    final charge = await engine.calculateManualExtensionCharge(
      booking,
      currentCheckout: day(0),
      newCheckout: day(1),
      additionalNights: 1,
    );
    expect(charge, 20000);
    final nights = await engine.calculateSurplusExtensionNights(
      booking,
      currentCheckout: day(0),
      surplus: 20001,
    );
    expect(nights, 2);
  });

  test('رصيد دائن تراكمي سالب + ردّ ذري عند المغادرة بلا ازدواج', () async {
    final booking = await seedTransferred();
    await seedPayment(booking, uuid: 'pay-1', amount: 90000);
    final fin = await engine.calculateFinancials(booking, now: day(0));
    expect(fin.remainingBalance, -20000);

    final service = CheckoutRefundService(db);
    final result = await service.completeCheckoutWithCreditRefund(
      bookingId: booking.id,
      actualCheckout: day(0).toIso8601String(),
      calculatedNights: 6,
      refundNote: 'رد نقدي — رصيد دائن عند المغادرة',
    );
    expect(result.refundAmount, 20000);
    final after = await engine.calculateFinancials(
      await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(booking.id))).getSingle(),
      now: day(0),
    );
    expect(after.remainingBalance, 0);

    // إعادة المحاولة: نفس الرد، لا حركة ثانية.
    final again = await db.transaction(
      () => service.refundCreditBalanceInTransaction(
        bookingId: booking.id,
        refundNote: 'رد نقدي — رصيد دائن عند المغادرة',
      ),
    );
    expect(again.refundAmount, 20000);
    final refunds = await (db.select(
      db.payments,
    )..where((p) => p.amount.isSmallerThanValue(0))).get();
    expect(refunds, hasLength(1));
  });

  test('مغادرة مبكرة: الخصم الكلي المجمّد يدخل الرد كاملاً', () async {
    // 6 ليالٍ مستحقة 70,000 − خصم كلي 6,000 = 64,000؛ مدفوع 80,000.
    final booking = await seedTransferred(
      discount: 6000,
      discountType: 'total',
    );
    await seedPayment(booking, uuid: 'pay-early', amount: 80000);
    final result = await CheckoutRefundService(db)
        .completeCheckoutWithCreditRefund(
          bookingId: booking.id,
          actualCheckout: day(0).toIso8601String(),
          calculatedNights: 6,
          refundNote: 'مردود مغادرة مبكرة',
        );
    expect(result.refundAmount, 16000);
  });

  test('معلّقة خارج الاحتساب وحسمها فردي بصلاحية payments.void', () async {
    final booking = await seedTransferred();
    await seedPayment(
      booking,
      uuid: 'pay-pending',
      amount: 5000,
      pending: true,
      hotelDayKey: key(day(-30)),
    );
    var fin = await engine.calculateFinancials(booking, now: day(0));
    expect(fin.totalPaid, 0);

    const user = AuthUser(
      id: 2,
      username: 'موظف',
      fullName: 'موظف',
      userType: 'reception',
      permissions: ['payments.void'],
    );
    expect(user.canVoidPayments, isTrue);

    final voidService = PaymentVoidService(db);
    expect(
      await voidService.confirmPendingBalance(
        paymentUuid: 'pay-pending',
        authorized: false,
      ),
      isFalse,
    );
    // استثناء اليوم الحالي: معلّقة قبل 30 يوماً تُحسم.
    expect(
      await voidService.confirmPendingBalance(
        paymentUuid: 'pay-pending',
        authorized: user.canVoidPayments,
      ),
      isTrue,
    );
    // حسم ثانٍ لا عمل.
    expect(
      await voidService.confirmPendingBalance(
        paymentUuid: 'pay-pending',
        authorized: true,
      ),
      isFalse,
    );
    fin = await engine.calculateFinancials(booking, now: day(0));
    expect(fin.totalPaid, 5000);
  });

  test(
    'إلغاء معلّقة قديمة بالحسم اليدوي مسموح، والعادية القديمة ممنوعة',
    () async {
      final booking = await seedTransferred();
      await seedPayment(
        booking,
        uuid: 'pay-pending-void',
        amount: 3000,
        pending: true,
        hotelDayKey: key(day(-30)),
      );
      await seedPayment(
        booking,
        uuid: 'pay-old',
        amount: 3000,
        hotelDayKey: key(day(-1)),
      );
      final voidService = PaymentVoidService(db);
      expect(
        await voidService.voidPayment(
          paymentUuid: 'pay-old',
          voidReason: 'خطأ',
          voidedBy: 'اختبار',
        ),
        isFalse,
      );
      expect(
        await voidService.voidPayment(
          paymentUuid: 'pay-pending-void',
          voidReason: 'إلغاء دفعة معلّقة عند الحسم اليدوي',
          voidedBy: 'اختبار',
        ),
        isTrue,
      );
    },
  );

  test('مبالغ كسرية إرثية تُقطع نحو الصفر لا تُقرّب', () async {
    final booking = await seedTransferred();
    await seedPayment(booking, uuid: 'pay-frac', amount: 100.9);
    final fin = await engine.calculateFinancials(booking, now: day(0));
    expect(fin.totalPaid, 100);
  });

  test('ليالي مشتقة للعرض بلا outbox والماضي لا يُعاد تسعيره', () async {
    final booking = await seedTransferred();
    await BookingDerivedFieldsService(db).refreshForBookingId(
      booking.id,
      now: day(0),
      forceRebuild: true,
      enqueueOutbox: false,
    );
    final outbox = await db.select(db.outbox).get();
    expect(outbox, isEmpty);
    final nights =
        await (db.select(db.bookingNights)
              ..where((n) => n.bookingLocalId.equals(booking.id))
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => d.OrderingTerm.asc(n.hotelDayKey)]))
            .get();
    expect(nights.map((n) => n.baseRate), [
      10000,
      10000,
      10000,
      10000,
      10000,
      20000,
    ]);
  });

  test('تحقق إدخال التعديل: مبلغ/تاريخ تالف يُرفض', () async {
    final booking = await seedTransferred();
    await expectLater(
      adjustments.applyTemporaryAdjustment(
        bookingLocalUuid: booking.localUuid,
        amount: 0,
        type: AdjustmentType.discount,
        effectiveHotelDay: key(day(0)),
      ),
      throwsArgumentError,
    );
    await expectLater(
      adjustments.applyTemporaryAdjustment(
        bookingLocalUuid: booking.localUuid,
        amount: 100,
        type: AdjustmentType.discount,
        effectiveHotelDay: '2026-02-30',
      ),
      throwsArgumentError,
    );
  });
}
