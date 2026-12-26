// عرض المتبقي صفراً مع رصيد دائن موجب في شاشة معالجة المدفوعات
// وملخصها، وحساب booking_price_adjustments في احتياطي المغادرة عند
// غياب الليالي المخزنة أو عدم نظافتها.

import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:intl/intl.dart';
import 'package:marina_hotel_mobile/models/payment_models.dart';
import 'package:marina_hotel_mobile/screens/payments/booking_checkout_screen.dart';
import 'package:marina_hotel_mobile/screens/payments/widgets/payment_summary_card.dart';
import 'package:marina_hotel_mobile/services/auth_local_store.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';

Booking _booking({
  double discount = 0,
  String discountType = 'per_night',
  String? checkoutDate = '2026-12-16T12:00:00.000Z',
}) {
  return Booking(
    localUuid: 'booking-uuid-1',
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
    id: 1,
    roomNumber: '103',
    guestName: 'نزيل اختبار',
    guestPhone: '',
    guestIdType: 'بطاقة شخصية',
    guestIdNumber: '',
    guestNationality: 'يمني',
    checkinDate: '2026-12-13T12:00:00.000Z',
    checkoutDate: checkoutDate,
    status: 'نشط',
    discount: discount,
    discountType: discountType,
    expectedNights: 3,
    calculatedNights: 3,
    totalNightsCached: 3,
    isOverdue: false,
    needsCheckoutReview: false,
    totalDueCached: 0,
    totalPaidCached: 0,
    remainingBalanceCached: 0,
    isFullyPaid: false,
  );
}

BookingPriceAdjustment _adjustment({
  required double amount,
  required String effectiveHotelDay,
  String? endHotelDay,
  int adjustmentType = 0,
  String adjustmentMode = 'per_night',
  String? reason = 'اختبار',
  String roomNumber = '103',
}) {
  return BookingPriceAdjustment(
    localUuid: 'adj-$amount-$effectiveHotelDay-$adjustmentMode',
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
    id: 1,
    bookingLocalUuid: 'booking-uuid-1',
    bookingLocalId: 1,
    roomNumber: roomNumber,
    amount: amount,
    effectiveHotelDay: effectiveHotelDay,
    endHotelDay: endHotelDay,
    isActive: true,
    reason: reason,
    adjustmentType: adjustmentType,
    adjustmentMode: adjustmentMode,
  );
}

BookingPaymentSummary _summary(double remaining) {
  return BookingPaymentSummary(
    bookingId: 'booking-uuid-1',
    totalAmount: 48000,
    paidAmount: 48000 - remaining,
    remainingAmount: remaining,
    payments: const [],
    overallStatus: remaining <= 0
        ? PaymentStatus.completed
        : PaymentStatus.pending,
  );
}

void main() {
  setUpAll(() async {
    await initializeDateFormatting('en');
  });

  group('canViewPriceAdjustments — التخفيض/الزيادة بحسب الصلاحية', () {
    bool canView(String userType, [List<String> permissions = const []]) =>
        AuthLocalStore.canViewPriceAdjustments(
          userType: userType,
          permissions: permissions,
        );

    test('موظف بلا مفتاح: لا يرى', () {
      expect(canView('employee'), isFalse);
      expect(canView('employee', ['payments']), isFalse);
      expect(canView('employee', ['payments.delete']), isFalse);
      expect(canView('supervisor'), isFalse);
    });

    test('صاحب payments.discount يرى', () {
      expect(canView('employee', ['payments.discount']), isTrue);
    });

    test('المدير الكامل عرض وتعديل ولو بلا مفتاح', () {
      expect(canView('manager'), isTrue);
      expect(
        AuthLocalStore.canDiscountPayments(
          userType: 'manager',
          permissions: const [],
        ),
        isTrue,
      );
    });

    test('المدير العام وall يريان', () {
      expect(canView('admin'), isTrue);
      expect(canView('employee', ['all']), isTrue);
    });
  });

  group('BookingPaymentSummary — عرض المتبقي والرصيد الدائن', () {
    test('الفائض: المتبقي المعروض صفر والرصيد الدائن موجب', () {
      final summary = _summary(-1500);
      expect(summary.displayRemainingAmount, 0);
      expect(summary.creditAmount, 1500);
    });

    test('متبقي موجب: لا رصيد دائن', () {
      final summary = _summary(2000);
      expect(summary.displayRemainingAmount, 2000);
      expect(summary.creditAmount, 0);
    });

    test('صفر: لا متبقي ولا رصيد دائن', () {
      final summary = _summary(0);
      expect(summary.displayRemainingAmount, 0);
      expect(summary.creditAmount, 0);
    });
  });

  group('PaymentSummaryCard — ملخص شاشة معالجة المدفوعات', () {
    Future<void> pumpCard(
      WidgetTester tester,
      double remaining, {
      bool showPriceAdjustments = false,
    }) async {
      tester.view.physicalSize = const Size(900, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: ui.TextDirection.rtl,
            child: Scaffold(
              body: SingleChildScrollView(
                child: PaymentSummaryCard(
                  summary: _summary(remaining),
                  expectedNights: 3,
                  actualNights: 3,
                  checkin: DateTime.utc(2026, 12, 13, 12),
                  booking: _booking(),
                  guestPhone: '',
                  currencyFmt: NumberFormat('#,##0', 'en_US'),
                  debtAmount: 0,
                  roomRate: 16000,
                  discount: 1000,
                  discountedNights: 2,
                  totalDiscount: 2000,
                  surchargeNights: 1,
                  totalSurcharge: 500,
                  showPriceAdjustments: showPriceAdjustments,
                ),
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('فائض: المتبقي 0 وشريط رصيد دائن بمبلغ موجب', (
      tester,
    ) async {
      await pumpCard(tester, -1500);
      expect(find.text('المتبقي'), findsOneWidget);
      // صفر المتبقي (وصفر «مدفوع اليوم» أيضاً).
      expect(find.text('0'), findsWidgets);
      expect(find.text('رصيد دائن للنزيل'), findsOneWidget);
      expect(find.text('1,500'), findsOneWidget);
      expect(find.text('-1,500'), findsNothing);
    });

    testWidgets('متبقي موجب: بلا شريط رصيد دائن', (tester) async {
      await pumpCard(tester, 2000);
      expect(find.text('المتبقي'), findsOneWidget);
      expect(find.text('2,000'), findsOneWidget);
      expect(find.text('رصيد دائن للنزيل'), findsNothing);
    });

    testWidgets('بلا صلاحية عرض: رقائق التخفيض/الزيادة مخفية', (
      tester,
    ) async {
      await pumpCard(tester, 2000);
      expect(find.textContaining('التخفيض'), findsNothing);
      expect(find.textContaining('ليالي مخفضة'), findsNothing);
      expect(find.textContaining('ليالي مزادة'), findsNothing);
    });

    testWidgets('بصلاحية عرض (مدير/مفتاح): الرقائق ظاهرة كاملة', (
      tester,
    ) async {
      await pumpCard(tester, 2000, showPriceAdjustments: true);
      expect(find.textContaining('التخفيض'), findsOneWidget);
      expect(find.textContaining('ليالي مخفضة'), findsOneWidget);
      expect(find.textContaining('ليالي مزادة'), findsOneWidget);
    });
  });

  group('checkoutFallbackNightTotal — مغادرة بلا ليالٍ نظيفة', () {
    // وصول 12:00Z = 15:00 بتوقيت الفندق: أول يوم فندقي 2026-12-13،
    // وثلاث ليالٍ تنتهي بيوم 2026-12-15.
    final checkin = DateTime.utc(2026, 12, 13, 12);

    double total({
      Booking? booking,
      List<BookingPriceAdjustment> adjustments = const [],
      double legacyPerNightDiscount = 0,
      int discountedNights = 0,
      int actualNights = 3,
      double roomPrice = 16000,
    }) {
      return checkoutFallbackNightTotal(
        booking: booking ?? _booking(),
        checkin: checkin,
        actualNights: actualNights,
        roomPrice: roomPrice,
        priceAdjustments: adjustments,
        legacyPerNightDiscount: legacyPerNightDiscount,
        discountedNights: discountedNights,
      );
    }

    test('بلا تعديلات: نفس الاحتياطي السابق (ليالٍ × سعر الغرفة)', () {
      expect(total(), 48000);
    });

    test('خصم per_night من الليلة الثانية يُحسب', () {
      expect(
        total(
          adjustments: [
            _adjustment(amount: 1000, effectiveHotelDay: '2026-12-14'),
          ],
        ),
        46000,
      );
    });

    test('زيادة per_night مفتوحة النهاية تسري على ليالي التجاوز', () {
      // مغادرة مخططة 2026-12-14 لكن الإقامة الفعلية 3 ليالٍ حتى 15.
      expect(
        total(
          booking: _booking(checkoutDate: '2026-12-14T12:00:00.000Z'),
          adjustments: [
            _adjustment(
              amount: 2000,
              effectiveHotelDay: '2026-12-13',
              adjustmentType: 1,
            ),
          ],
        ),
        54000,
      );
    });

    test('خصم total موزع على ليالي نطاقه مع الباقي لأول الليالي', () {
      expect(
        total(
          adjustments: [
            _adjustment(
              amount: 3000,
              effectiveHotelDay: '2026-12-13',
              endHotelDay: '2026-12-15',
              adjustmentMode: 'total',
            ),
          ],
        ),
        45000,
      );
      expect(
        total(
          adjustments: [
            _adjustment(
              amount: 1000,
              effectiveHotelDay: '2026-12-13',
              endHotelDay: '2026-12-15',
              adjustmentMode: 'total',
            ),
          ],
        ),
        47000,
      );
    });

    test('الخصم الليلي القديم وحده: نفس الاحتياطي السابق', () {
      expect(
        total(legacyPerNightDiscount: 2000, discountedNights: 2),
        44000,
      );
    });

    test('خصم قديم يفوق السعر + زيادة: قيد الليلة عند الصفر كالمحرك', () {
      expect(
        total(legacyPerNightDiscount: 20000, discountedNights: 3),
        0,
      );
      expect(
        total(
          legacyPerNightDiscount: 20000,
          discountedNights: 3,
          adjustments: [
            _adjustment(
              amount: 5000,
              effectiveHotelDay: '2026-12-13',
              adjustmentType: 1,
            ),
          ],
        ),
        3000,
      );
    });

    test('تعديلات مستبعدة بفلترة المحرك لا تُحسب', () {
      // غرفة مقطع قديمة بعد نقل: تاريخ محسوب بفترته لا مستبعد.
      expect(
        total(
          adjustments: [
            _adjustment(
              amount: 1000,
              effectiveHotelDay: '2026-12-13',
              roomNumber: '104',
            ),
          ],
        ),
        45000,
      );
      // سجل legacy_discount (يُطبق بمساره المخصص، لا مزدوجاً).
      expect(
        total(
          booking: _booking(discount: 1000),
          adjustments: [
            _adjustment(
              amount: 1000,
              effectiveHotelDay: '2026-12-13',
              reason: 'legacy_discount',
            ),
          ],
        ),
        48000,
      );
      // خصم بلا سبب: لا إسقاط صامت، يُحسب بفترته.
      expect(
        total(
          adjustments: [
            _adjustment(
              amount: 1000,
              effectiveHotelDay: '2026-12-13',
              reason: null,
            ),
          ],
        ),
        45000,
      );
    });

    test('مبلغ بكسور يُقطع لريالات صحيحة كالمحرك', () {
      expect(
        total(
          actualNights: 1,
          adjustments: [
            _adjustment(
              amount: 1000.9,
              effectiveHotelDay: '2026-12-13',
              adjustmentType: 1,
            ),
          ],
        ),
        17000,
      );
    });
  });
}
