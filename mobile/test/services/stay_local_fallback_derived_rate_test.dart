import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/booking_derived_fields_service.dart';
import 'package:marina_hotel_mobile/services/enhanced_booking_calculation_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/bookings_repository.dart';
import 'package:marina_hotel_mobile/services/repositories/rooms_repository.dart';
import 'package:marina_hotel_mobile/services/stay_balance_calculator.dart';

/// ✅ (محاذاة فرع الأداء 2026-12) قاعدة «الحساب المحلي عند غياب
/// booking_nights»: شاشات المدفوعات تعيد بناء الأيام/المدفوع/المتبقي
/// محلياً من جداول bookings وpayments، وسعر الليلة يُشتق من العقد
/// المخبأ (totalDueCached/calculatedNights) — لا أصفار ولا ليالٍ مجانية.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const roomNumber = 'LOCAL-FALLBACK';
  late AppDatabase db;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await RoomsRepository(db).create(
      roomNumber: roomNumber,
      type: 'اختبار',
      price: 0, // الغرفة بلا سعر — سيناريو الغياب المزدوج
      status: 'شاغرة',
    );
  });

  tearDown(() async {
    await db.close();
  });

  Future<Booking> seedBookingWithContract({
    required double totalDueCached,
    required int calculatedNights,
  }) async {
    final bookingsRepo = BookingsRepository(db);
    final bookingId = await bookingsRepo.create(
      roomNumber: roomNumber,
      guestName: 'ضيف الحساب المحلي',
      guestPhone: '0500000000',
      guestNationality: 'يمني',
      checkinDate: '2026-12-01T15:00:00',
      checkoutDate: '2026-12-05T12:00:00',
      status: 'نشط',
      expectedNights: 4,
    );
    await (db.update(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).write(
      BookingsCompanion(
        totalDueCached: d.Value(totalDueCached),
        calculatedNights: d.Value(calculatedNights),
      ),
    );
    return (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingle();
  }

  group('StayBalanceCalculator.deriveNightlyRateFromBooking', () {
    test(
      'يشتق سعر الليلة من إجمالي العقد المخبأ مقسوماً على الليالي',
      () async {
        final booking = await seedBookingWithContract(
          totalDueCached: 60000,
          calculatedNights: 4,
        );

        final rate = StayBalanceCalculator.deriveNightlyRateFromBooking(
          booking,
        );

        expect(rate, isNotNull);
        expect(rate, 15000.0);
      },
    );

    test('يعيد null عندما يكون الإجمالي المخبأ صفراً (لا عقد موثوق)', () async {
      final booking = await seedBookingWithContract(
        totalDueCached: 0,
        calculatedNights: 4,
      );

      expect(
        StayBalanceCalculator.deriveNightlyRateFromBooking(booking),
        isNull,
      );
    });

    test(
      'يعيد null عندما تكون الليالي المحسوبة صفراً (منع قسمة على صفر)',
      () async {
        final booking = await seedBookingWithContract(
          totalDueCached: 60000,
          calculatedNights: 0,
        );

        expect(
          StayBalanceCalculator.deriveNightlyRateFromBooking(booking),
          isNull,
        );
      },
    );

    test(
      'القيمة المشتقة × الأيام الفعلية تعيد إجمالاً متسقاً مع العقد',
      () async {
        // عقد 3 ليالٍ × 20000 = 60000؛ الإقامة الفعلية استمرت 5 أيام.
        // الحساب المحلي يعطي 5 × 20000 = 100000 بدل صفر.
        final booking = await seedBookingWithContract(
          totalDueCached: 60000,
          calculatedNights: 3,
        );

        final rate = StayBalanceCalculator.deriveNightlyRateFromBooking(
          booking,
        )!;
        const actualNights = 5;

        expect(rate * actualNights, 100000.0);
        // القاعدة الموحدة: القيمة المشتقة تشمل الخصومات أصلاً —
        // تطبيق خصم إضافي عليها يعني احتساباً مزدوجاً (يمنعه المسار).
      },
    );
  });

  /// يعدّل الحجز بعد إنشائه بحالة نهائية (مكتمل + مغادرة فعلية) كي تكون
  /// ليالي الإقامة حتمية لا تتأثر بتوقيت تشغيل الاختبار أو منطقته الزمنية.
  Future<Booking> _finalizeBooking(
    Booking booking, {
    double discount = 0,
    String discountType = 'total',
  }) async {
    await (db.update(
      db.bookings,
    )..where((b) => b.id.equals(booking.id))).write(
      BookingsCompanion(
        status: const d.Value('مكتمل'),
        actualCheckout: const d.Value('2026-12-05T12:00:00'),
        discount: d.Value(discount),
        discountType: d.Value(discountType),
      ),
    );
    return (db.select(
      db.bookings,
    )..where((b) => b.id.equals(booking.id))).getSingle();
  }

  Future<void> _insertPayment(
    Booking booking, {
    required double amount,
    required String localUuid,
  }) async {
    await db
        .into(db.payments)
        .insert(
          PaymentsCompanion.insert(
            localUuid: localUuid,
            amount: amount,
            paymentDate: '2026-12-02T16:00:00',
            paymentMethod: 'نقدي',
            revenueType: 'room',
            createdAt: 1764672000,
            updatedAt: 1764672000,
            lastModified: 1764672000,
          ),
        );
    await (db.update(
      db.payments,
    )..where((p) => p.localUuid.equals(localUuid))).write(
      PaymentsCompanion(
        bookingLocalId: d.Value(booking.id),
        bookingUuidCache: d.Value(booking.localUuid),
      ),
    );
  }

  group(
    'EnhancedBookingCalculationService — الحساب المحلي عند غياب الليالي',
    () {
      test(
        'يُسعّر كل ليلة من العقد المشتق ولا يطبّق الخصم الإجمالي ثانية',
        () async {
          // عقد 4 ليالٍ بإجمالي 60000 (يشمل خصم 10000 أصلاً) وغرفة بلا سعر
          // وبلا سجلات booking_nights — السيناريو الكامل للغياب المزدوج.
          final booking = await _finalizeBooking(
            await seedBookingWithContract(
              totalDueCached: 60000,
              calculatedNights: 4,
            ),
            discount: 10000,
          );

          final result = await EnhancedBookingCalculationService(
            db,
          ).calculateForBooking(booking, now: DateTime(2026, 12, 6, 12));
          final summary = result.financialSummary;

          expect(summary.totalNights, greaterThanOrEqualTo(1));
          expect(summary.totalNights, result.breakdown.length);
          // كل ليلة مشتقة من العقد بسعر 15000 بلا أي تعديلات إضافية.
          for (final night in result.breakdown) {
            expect(night.derivedFromContract, isTrue);
            expect(night.finalRate, 15000);
            expect(night.adjustmentAmount, 0);
            expect(night.appliedAdjustments, isEmpty);
          }
          // ✅ منع الاشتقاق المزدوج: الإجمالي = المشتق × الليالي بالضبط —
          // لو طُبّق الخصم الإجمالي ثانية لصار (15000×n) − 10000.
          expect(summary.totalDue, 15000 * summary.totalNights);
          expect(summary.totalAdjustments, 0);
        },
      );

      test(
        'المدفوع يُجمع من جدول payments والمتبقي = الإجمالي − المدفوع',
        () async {
          final booking = await _finalizeBooking(
            await seedBookingWithContract(
              totalDueCached: 60000,
              calculatedNights: 4,
            ),
          );
          await _insertPayment(
            booking,
            amount: 20000,
            localUuid: 'payment-a-0001',
          );
          await _insertPayment(
            booking,
            amount: 15000,
            localUuid: 'payment-b-0002',
          );

          final result = await EnhancedBookingCalculationService(
            db,
          ).calculateForBooking(booking, now: DateTime(2026, 12, 6, 12));
          final summary = result.financialSummary;

          expect(summary.totalPaid, 35000);
          expect(summary.remainingBalance, summary.totalDue - 35000);
          expect(summary.totalDue, 15000 * summary.totalNights);
        },
      );

      test(
        'تجديد الحقول المشتقة لا يصفّر العقد المخبأ بل يكتب الحساب المحلي',
        () async {
          // حجز نشط (بلا مغادرة فعلية) وغرفة بلا سعر: قبل الإصلاح كان
          // التجديد يكتب totalDueCached=0 فيفقد اشتقاق السعر مصدره.
          final booking = await seedBookingWithContract(
            totalDueCached: 60000,
            calculatedNights: 4,
          );

          await BookingDerivedFieldsService(
            db,
          ).refreshForBooking(booking, enqueueOutbox: false);

          final updated = await (db.select(
            db.bookings,
          )..where((b) => b.id.equals(booking.id))).getSingle();

          expect(updated.calculatedNights, greaterThanOrEqualTo(1));
          expect(updated.totalDueCached, 15000 * updated.calculatedNights);
          expect(updated.totalPaidCached, 0);
          expect(updated.remainingBalanceCached, updated.totalDueCached);
          // مصدر الاشتقاق يبقى حياً بعد التجديد — شاشات المدفوعات تستمر
          // في الحساب المحلي من جدول bookings.
          expect(
            StayBalanceCalculator.deriveNightlyRateFromBooking(updated),
            isNotNull,
          );
          // الليالي المادية المكتوبة تحمل سعر العقد المشتق نفسه.
          final nights = await (db.select(
            db.bookingNights,
          )..where((n) => n.bookingLocalId.equals(booking.id))).get();
          expect(nights, isNotEmpty);
          for (final night in nights) {
            expect(night.finalRate, 15000);
            expect(night.baseRate, 15000);
          }
        },
      );
    },
  );
}
