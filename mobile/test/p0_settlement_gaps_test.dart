// اختبارات فجوات P0 التسوية: تداخل جهازين، total ثابت، فائض
// خصم، أرضية إرثي موحدة، مدفوع موقّع، تجميد مكتمل، أساس مجهول،
// خصم دفع مؤرخ، رد مغادرة بمرجع، وTelegram بلا كاش.
import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/checkout_refund_service.dart';
import 'package:marina_hotel_mobile/services/guest_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/guest_settlement_engine.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/payment_session_context.dart';
import 'package:marina_hotel_mobile/services/telegram/telegram_report_service.dart';
import 'package:marina_hotel_mobile/utils/counted_payment.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';
import 'package:shared_preferences/shared_preferences.dart';

DateTime _day(String key) => GuestSettlementEngine.parseDay(key)!;

BookingPriceAdjustment _adj({
  required String uuid,
  required int amount,
  required int type,
  required String from,
  String mode = 'per_night',
  String? to,
  String? reason = 'سبب موثق',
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
  roomNumber: '101',
  amount: amount.toDouble(),
  effectiveHotelDay: from,
  endHotelDay: to,
  isActive: true,
  reason: reason,
  bookingUuid: 'booking-uuid',
  adjustmentType: type,
  adjustmentMode: mode,
);

List<SettlementNightInput> _nights(int count, {int base = 10000}) => [
  for (var i = 0; i < count; i++)
    SettlementNightInput(
      day: _day('2026-01-01').add(Duration(days: i)),
      roomNumber: '101',
      baseRate: base,
    ),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('محرك P0', () {
    test('تداخل جهازين بلا إقرار: الأسبق فقط، واللاحق خارج التداخل', () {
      final first = _adj(
        uuid: 'a-first',
        amount: 2000,
        type: 1,
        from: '2026-01-01',
        to: '2026-01-05',
      );
      final second = _adj(
        uuid: 'b-second',
        amount: 3000,
        type: 1,
        from: '2026-01-03',
        to: '2026-01-07',
      );
      final s = GuestSettlementEngine.settle(
        nights: _nights(7),
        adjustments: [first, second],
      );
      // 5 ليالٍ +2000، ليلتان +3000: 70000+10000+6000
      expect(s.totalDue, 86000);
      expect(s.overlaps, isNotEmpty);
    });

    test('علامة [جمع-مقر] الواردة تجمع كاملة', () {
      final first = _adj(
        uuid: 'a-first',
        amount: 2000,
        type: 1,
        from: '2026-01-01',
        to: '2026-01-05',
      );
      final second = _adj(
        uuid: 'b-second',
        amount: 3000,
        type: 1,
        from: '2026-01-03',
        to: '2026-01-07',
        reason: 'سبب [جمع-مقر]',
      );
      final s = GuestSettlementEngine.settle(
        nights: _nights(7),
        adjustments: [first, second],
      );
      expect(s.totalDue, 70000 + 5 * 2000 + 5 * 3000);
    });

    test('total ثابت عبر الإغلاق منتصف الفترة', () {
      final total = _adj(
        uuid: 't',
        amount: 10000,
        type: 0,
        mode: 'total',
        from: '2026-01-01',
        to: '2026-01-10',
      );
      final pair = GuestSettlementEngine.closeAndOpen(
        adjustment: total,
        changeDay: _day('2026-01-06'),
        newAmount: 5000,
        newType: 0,
        newMode: 'total',
        newReason: 'نقل',
        newUuid: 't-open',
        roomNumber: '102',
        appliedBy: 'المدير',
      )!;
      expect(pair.$1.amount + pair.$2.amount, 10000);
    });

    test('فائض خصم يقاصّ ليالٍ أخرى ويظهر بلا نقد', () {
      final s = GuestSettlementEngine.settle(
        nights: _nights(2),
        adjustments: [
          _adj(
            uuid: 'd',
            amount: 15000,
            type: 0,
            from: '2026-01-01',
            to: '2026-01-01',
          ),
        ],
      );
      expect(s.totalDue, 5000);
      expect(s.excessDiscount, 0);
      final excess = GuestSettlementEngine.settle(
        nights: _nights(1),
        adjustments: [
          _adj(uuid: 'd2', amount: 15000, type: 0, from: '2026-01-01'),
        ],
      );
      expect(excess.totalDue, 0);
      expect(excess.excessDiscount, 5000);
      expect(excess.credit, 0);
    });

    test('أرضية إرثي كلي موحدة: 5×10000 وخصم 50000 = 5', () {
      final s = GuestSettlementEngine.settle(
        nights: _nights(5),
        adjustments: const [],
        legacy: const LegacyDiscount(amount: 50000, type: 'total'),
      );
      expect(s.totalDue, 5);
    });
  });

  group('خدمة ومغادرة وTelegram', () {
    late AppDatabase db;
    late GuestPriceAdjustmentService service;

    setUp(() {
      SharedPreferences.setMockInitialValues({
        'current_user': jsonEncode({
          'username': 'tester',
          'user_type': 'manager',
          'permissions': <String>[],
        }),
      });
      PaymentSessionContext.start(userId: 1, userName: 'tester');
      db = AppDatabase.forTesting(NativeDatabase.memory());
      service = GuestPriceAdjustmentService(db);
    });
    tearDown(() async {
      PaymentSessionContext.clear();
      await db.close();
    });

    Future<Booking> seed({
      String status = 'checked_in',
      bool withNights = true,
      double discount = 0,
      int paid = 0,
      int refund = 0,
    }) async {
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
      final uuid = IdGen.uuid();
      final today = DateTime.parse(Time.hotelDayKey());
      String key(int offset) => GuestSettlementEngine.formatDay(
        DateTime.utc(today.year, today.month, today.day + offset),
      );
      await db
          .into(db.bookings)
          .insert(
            BookingsCompanion(
              localUuid: Value(uuid),
              roomNumber: const Value('201'),
              guestName: const Value('نزيل P0'),
              guestPhone: const Value('0500000000'),
              guestNationality: const Value('يمني'),
              checkinDate: Value(key(-4)),
              status: Value(status),
              discount: Value(discount),
              discountType: const Value('per_night'),
              calculatedNights: const Value(5),
              expectedNights: const Value(5),
              remainingBalanceCached: const Value(999999),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.localUuid.equals(uuid))).getSingle();
      if (withNights) {
        for (var i = 0; i < 5; i++) {
          await db
              .into(db.bookingNights)
              .insert(
                BookingNightsCompanion(
                  localUuid: Value(IdGen.uuid()),
                  bookingLocalId: Value(booking.id),
                  bookingUuidCache: Value(uuid),
                  hotelDayKey: Value(key(-4 + i)),
                  nightStart: Value('${key(-4 + i)}T14:01:00'),
                  nightEnd: Value('${key(-3 + i)}T12:00:00'),
                  nightlyRate: const Value(15000),
                  baseRate: const Value(15000),
                  finalRate: const Value(15000),
                  sequence: Value(i + 1),
                  createdAt: Value(now),
                  updatedAt: Value(now),
                  lastModified: Value(now),
                ),
              );
        }
      }
      Future<void> payment(int amount, String? reference) => db
          .into(db.payments)
          .insert(
            PaymentsCompanion(
              localUuid: Value(IdGen.uuid()),
              bookingLocalId: Value(booking.id),
              bookingUuidCache: Value(uuid),
              roomNumber: const Value('201'),
              amount: Value(amount.toDouble()),
              paymentDate: Value('${key(-1)}T15:00:00'),
              paymentMethod: const Value('cash'),
              revenueType: const Value('room'),
              referenceNumber: Value(reference),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      if (paid != 0) await payment(paid, null);
      if (refund != 0) {
        await payment(-refund, CheckoutRefundService.checkoutRefundReference);
      }
      return booking;
    }

    test('مدفوع موقّع: رد فعلي لا يصنع دائناً وهمياً', () async {
      final booking = await seed(
        status: 'مكتمل',
        paid: 80000,
        refund: 5000,
      );
      final s = await service.currentSettlement(booking.id);
      expect(s.totalDue, 75000);
      expect(s.paid, 75000);
      expect(s.credit, 0);
    });

    test('مكتمل بالحالة بلا actualCheckout مجمّد', () async {
      final booking = await seed(status: 'مكتمل');
      final today = DateTime.parse(Time.hotelDayKey());
      await expectLater(
        service.add(
          bookingId: booking.id,
          draft: PriceAdjustmentDraft(
            amount: 1000,
            type: 1,
            mode: 'per_night',
            fromDay: DateTime.utc(today.year, today.month, today.day),
            reason: 'زيادة',
          ),
        ),
        throwsA(anything),
      );
    });

    test('أساس ماضٍ مجهول يرفض تغييراً يمسّه', () async {
      final booking = await seed(withNights: false);
      final today = DateTime.parse(Time.hotelDayKey());
      await expectLater(
        service.add(
          bookingId: booking.id,
          draft: PriceAdjustmentDraft(
            amount: 1000,
            type: 1,
            mode: 'per_night',
            fromDay: DateTime.utc(today.year, today.month, today.day - 4),
            reason: 'زيادة رجعية',
          ),
        ),
        throwsA(anything),
      );
    });

    test('خصم دفع مؤرخ total ولا يغيّر bookings.discount', () async {
      final booking = await seed();
      final adj = await service.addSettlementDiscount(
        bookingId: booking.id,
        amount: 5000,
        reason: 'خصم دفع موثق',
        appliedBy: 'المدير',
      );
      expect(adj.adjustmentMode, 'total');
      expect(adj.adjustmentType, 0);
      final fresh = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(booking.id))).getSingle();
      expect(fresh.discount, 0);
      expect((await service.currentSettlement(booking.id)).totalDue, 70000);
    });

    test('رد مغادرة بمرجع ولا رد مزدوج، ومسند النشط يستبعده', () async {
      final booking = await seed(paid: 80000);
      final refundService = CheckoutRefundService(db);
      final first = await refundService.refundCreditBalanceInTransaction(
        bookingId: booking.id,
        refundNote: 'رد مغادرة',
      );
      expect(first.refundAmount, 5000);
      final second = await refundService.refundCreditBalanceInTransaction(
        bookingId: booking.id,
        refundNote: 'رد مغادرة',
      );
      // نتيجة حتمية للرد نفسه، لا حركة ثانية.
      expect(second.refundAmount, 5000);
      expect(second.refundPaymentUuid, first.refundPaymentUuid);
      final payments = await db.select(db.payments).get();
      final refundRow = payments.singleWhere((p) => p.amount < 0);
      expect(
        refundRow.referenceNumber,
        CheckoutRefundService.checkoutRefundReference,
      );
      // حجز عاد نشطاً: الرد مستبعد من المدفوع المحسوب.
      expect(CountedPaymentPredicate([booking])(refundRow), isFalse);
    });

    test('Telegram يعيد الحساب لا الكاش المتقادم', () async {
      await seed(paid: 75000);
      final data = await TelegramReportService.gatherDailyReportData(
        db: db,
        hotelDayKey: Time.hotelDayKey(),
      );
      expect(data, isNotNull);
      expect(data!.activeBookingsRemaining, 0);
      expect(data.guestCreditBalance, 0);
    });
  });
}
