// مطابقة التزامات Kotlin ‏d679e9dac7 وcf3a9ed3e7 وed75fd96b5:
// تاريخ/وقت مغادرة مختار لتصحيح نسيان التسجيل، والرصيد الدائن
// يبقى محسوباً حتى اليوم الحالي بقرار هادي.
import 'package:drift/drift.dart' as d;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/checkout_refund_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_session_context.dart';
import 'package:marina_hotel_mobile/utils/checkout_moment.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CheckoutMoment', () {
    final checkin = DateTime(2026, 12, 20, 15);
    final now = DateTime(2026, 12, 28, 3, 30);

    test('المستقبل يُقيَّد إلى الآن — الاختيار لتصحيح النسيان فقط', () {
      final clamped = CheckoutMoment.clamp(
        selected: DateTime(2026, 12, 29, 10),
        checkin: checkin,
        now: now,
      );
      expect(clamped.hour, 3);
      expect(clamped.day, 28);
    });

    test('قبل الدخول يُقيَّد إلى الدخول + دقيقة', () {
      final clamped = CheckoutMoment.clamp(
        selected: DateTime(2026, 12, 19, 10),
        checkin: checkin,
        now: now,
      );
      expect(clamped.day, 20);
      expect(clamped.hour, 15);
      expect(clamped.minute, 1);
    });

    test('اليوم الفندقي بحدّ 14:01 والليالي منه', () {
      // 2026-12-27 10:00 عدن = اليوم الفندقي 2026-12-26.
      final selected = DateTime(2026, 12, 27, 10);
      expect(CheckoutMoment.hotelDayKey(selected), '2026-12-26');
      expect(
        CheckoutMoment.nights(checkin: checkin, selected: selected),
        7,
      );
      expect(
        CheckoutMoment.toStoredIso(selected),
        '2026-12-27T10:00:00',
      );
    });
  });

  group('الرصيد الدائن حتى اليوم الحالي مع مغادرة ماضية مختارة', () {
    late AppDatabase db;
    late DateTime hotelToday;
    DateTime day(int offset, [int hour = 15]) => DateTime(
      hotelToday.year,
      hotelToday.month,
      hotelToday.day + offset,
      hour,
    );

    setUp(() {
      hotelToday = DateTime.parse(HotelTimeEngine.getHotelDayKey());
      db = AppDatabase.forTesting(NativeDatabase.memory());
      PaymentSessionContext.start(userId: 1, userName: 'اختبار');
    });

    tearDown(() async {
      PaymentSessionContext.clear();
      await db.close();
    });

    test('مغادرة أمس المختارة: الرد دائن اليوم لا دائن أمس', () async {
      final now = Time.nowEpoch();
      await db
          .into(db.rooms)
          .insert(
            RoomsCompanion(
              localUuid: const d.Value('room-301-uuid'),
              roomNumber: const d.Value('301'),
              type: const d.Value('عادية'),
              price: const d.Value(15000),
              status: const d.Value('محجوزة'),
              createdAt: d.Value(now),
              updatedAt: d.Value(now),
              lastModified: d.Value(now),
            ),
          );
      final bookingId = await db
          .into(db.bookings)
          .insert(
            BookingsCompanion(
              localUuid: const d.Value('booking-checkout-uuid'),
              roomNumber: const d.Value('301'),
              guestName: const d.Value('نزيل نُسيت مغادرته'),
              guestPhone: const d.Value('0500000000'),
              guestNationality: const d.Value('يمني'),
              checkinDate: d.Value(day(-5).toIso8601String()),
              status: const d.Value('محجوزة'),
              createdAt: d.Value(now),
              updatedAt: d.Value(now),
              lastModified: d.Value(now),
            ),
          );
      // 6 ليالٍ حتى اليوم × 15,000 = 90,000؛ مدفوع 105,000
      // فالدائن اليوم 15,000، ولو حُسب حتى أمس (5 ليالٍ) لكان 30,000.
      await db
          .into(db.payments)
          .insert(
            PaymentsCompanion(
              localUuid: const d.Value('pay-checkout-1'),
              bookingLocalId: d.Value(bookingId),
              bookingUuidCache: const d.Value('booking-checkout-uuid'),
              roomNumber: const d.Value('301'),
              amount: const d.Value(105000),
              paymentDate: d.Value(day(0).toIso8601String()),
              paymentMethod: const d.Value('نقدي'),
              revenueType: const d.Value('room'),
              hotelDayKey: d.Value(
                HotelTimeEngine.getHotelDayKey(dateTime: day(0)),
              ),
              createdAt: d.Value(now),
              updatedAt: d.Value(now),
              lastModified: d.Value(now),
            ),
          );

      final selected = day(-1);
      final result = await CheckoutRefundService(db)
          .completeCheckoutWithCreditRefund(
            bookingId: bookingId,
            actualCheckout: CheckoutMoment.toStoredIso(selected),
            calculatedNights: CheckoutMoment.nights(
              checkin: day(-5),
              selected: selected,
            ),
            refundNote: 'رد نقدي — رصيد دائن عند المغادرة',
            creditAsOf: day(0),
          );

      expect(result.updated, 1);
      expect(result.refundAmount, 15000);
      final after = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(bookingId))).getSingle();
      expect(after.actualCheckout, CheckoutMoment.toStoredIso(selected));
      expect(after.calculatedNights, 5);
    });
  });
}
