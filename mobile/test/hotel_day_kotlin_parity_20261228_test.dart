import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/adapters/booking_price_adjustments_adapter.dart';
import 'package:marina_hotel_mobile/services/adapters/id_resolver.dart';
import 'package:marina_hotel_mobile/services/adapters/payment_voids_adapter.dart';
import 'package:marina_hotel_mobile/services/adapters/price_adjustments_adapter.dart';
import 'package:marina_hotel_mobile/services/adapters/resolve_result.dart';
import 'package:marina_hotel_mobile/services/adapters/source.dart';
import 'package:marina_hotel_mobile/services/enhanced_booking_calculation_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/expenses_repository.dart';
import 'package:marina_hotel_mobile/services/repositories/payments_repository.dart';
import 'package:marina_hotel_mobile/services/restore_fix_service.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/status_utils.dart';
import 'package:marina_hotel_mobile/utils/time.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// مطابقة إصلاحات Kotlin/Worker ‏7a886f6fc9d0 في Dart: حسم
/// hotelDayKey عند التعديل/الإلغاء/السحب، ودلالة hotel_day_checkout
/// المخططة، وحالات الغرف في الاستعادة باليوم الفندقي.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('deriveAdjustmentHotelDayKey', () {
    test('stored prevails, date-only is itself', () {
      expect(
        HotelTimeEngine.deriveAdjustmentHotelDayKey(
          storedHotelDayKey: '2026-12-20',
          effectiveDate: '2026-12-25',
        ),
        '2026-12-20',
      );
      expect(
        HotelTimeEngine.deriveAdjustmentHotelDayKey(
          storedHotelDayKey: '',
          effectiveDate: '2026-12-25',
        ),
        '2026-12-25',
      );
    });

    test('timestamp before 14:01 belongs to previous hotel day', () {
      expect(
        HotelTimeEngine.deriveAdjustmentHotelDayKey(
          storedHotelDayKey: '  ',
          effectiveDate: '2026-12-25T01:00:00',
        ),
        '2026-12-24',
      );
      expect(
        HotelTimeEngine.deriveAdjustmentHotelDayKey(
          effectiveDate: '2026-12-25T14:01:00',
        ),
        '2026-12-25',
      );
    });

    test('appliedAt epoch fallback, seconds and milliseconds', () {
      // 1700000000 = 2023-11-14T22:13:20Z = عدن 2023-11-15 01:13
      // ← اليوم الفندقي 2023-11-14.
      expect(
        HotelTimeEngine.deriveAdjustmentHotelDayKey(
          appliedAtEpoch: 1700000000,
        ),
        '2023-11-14',
      );
      expect(
        HotelTimeEngine.deriveAdjustmentHotelDayKey(
          appliedAtEpoch: 1700000000000,
        ),
        '2023-11-14',
      );
      expect(HotelTimeEngine.deriveAdjustmentHotelDayKey(), isNull);
    });
  });

  group('adapters never write empty hotel day key', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    test('price_adjustments pull derives from effective/applied', () {
      final adapter = PriceAdjustmentsAdapter(IdResolver(db));
      final byEffective = adapter.fromJson(
        {
          'localUuid': 'pa-1',
          'effectiveDate': '2026-12-13',
          'hotelDayKey': '',
          'appliedAt': 1700000000,
        },
        src: Source.local,
        refs: ResolveResult.empty,
      );
      expect(byEffective.hotelDayKey.value, '2026-12-13');
      expect(byEffective.appliedAt.value, 1700000000);

      final byApplied = adapter.fromJson(
        {'localUuid': 'pa-2', 'effectiveDate': '', 'appliedAt': 1700000000},
        src: Source.local,
        refs: ResolveResult.empty,
      );
      expect(byApplied.hotelDayKey.value, '2023-11-14');
    });

    test('booking_price_adjustments pull: empty does not block fallback', () {
      final adapter = BookingPriceAdjustmentsAdapter(IdResolver(db));
      final companion = adapter.fromJson(
        {
          'localUuid': 'bpa-1',
          'effectiveHotelDay': '',
          'hotelDayKey': '',
          'appliedDate': '2026-12-25T01:00:00',
          'appliedAt': 1700000000,
        },
        src: Source.local,
        refs: ResolveResult.empty,
      );
      expect(companion.effectiveHotelDay.value, '2026-12-24');

      final byApplied = adapter.fromJson(
        {
          'localUuid': 'bpa-2',
          'effectiveHotelDay': '',
          'appliedAt': 1700000000,
        },
        src: Source.local,
        refs: ResolveResult.empty,
      );
      expect(byApplied.effectiveHotelDay.value, '2023-11-14');
    });

    test('payment_voids pull derives from voidedAtIso', () {
      final adapter = PaymentVoidsAdapter(IdResolver(db));
      final companion = adapter.fromJson(
        {
          'localUuid': 'pv-1',
          'hotelDayKey': '',
          'voidedAtIso': '2026-12-25T01:00:00',
        },
        src: Source.local,
        refs: ResolveResult.empty,
      );
      expect(companion.hotelDayKey.value, '2026-12-24');
    });
  });

  group('repository update re-resolves hotelDayKey', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    test(
      'expense: old key does not stick to new date, empty re-resolves',
      () async {
        final now = Time.nowEpoch();
        final id = await db
            .into(db.expenses)
            .insert(
              ExpensesCompanion(
                localUuid: Value(IdGen.uuid()),
                expenseType: const Value('تشغيل'),
                description: const Value('مصروف'),
                amount: const Value(1000),
                date: const Value('2026-12-20'),
                hotelDayKey: const Value('2026-12-20'),
                createdAt: Value(now),
                updatedAt: Value(now),
                lastModified: Value(now),
              ),
            );
        final repo = ExpensesRepository(db);
        // وارد = القديم مع تاريخ جديد ← اشتقاق من الجديد (01:00 ← السابق).
        await repo.update(
          id,
          date: '2026-12-25T01:00:00',
          hotelDayKey: '2026-12-20',
        );
        var row = await (db.select(
          db.expenses,
        )..where((e) => e.id.equals(id))).getSingle();
        expect(row.hotelDayKey, '2026-12-24');

        // "" صريحة ← إعادة حسم، لا فارغ مكتوب.
        await repo.update(id, hotelDayKey: '');
        row = await (db.select(
          db.expenses,
        )..where((e) => e.id.equals(id))).getSingle();
        expect(row.hotelDayKey, isNotEmpty);
        expect(row.hotelDayKey, '2026-12-24');
      },
    );

    test('payment: new date derives, unchanged date keeps stored', () async {
      final now = Time.nowEpoch();
      final id = await db
          .into(db.payments)
          .insert(
            PaymentsCompanion(
              localUuid: Value(IdGen.uuid()),
              amount: const Value(15000),
              paymentDate: const Value('2026-12-20T15:00:00'),
              paymentMethod: const Value('cash'),
              revenueType: const Value('room'),
              hotelDayKey: const Value('2026-12-19'),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      final repo = PaymentsRepository(db);
      // بلا تاريخ: المخزّن يغلب ولو خالف المشتق.
      await repo.update(id, notes: 'ملاحظة');
      var row = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(id))).getSingle();
      expect(row.hotelDayKey, '2026-12-19');

      // تاريخ جديد قبل 14:01 ← اليوم الفندقي السابق.
      await repo.update(id, paymentDate: '2026-12-25T01:00:00');
      row = await (db.select(
        db.payments,
      )..where((p) => p.id.equals(id))).getSingle();
      expect(row.hotelDayKey, '2026-12-24');
    });
  });

  group('hotel_day_checkout semantics = planned', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
    tearDown(() => db.close());

    test('active overdue booking keeps planned day, not today', () async {
      final now = Time.nowEpoch();
      await db
          .into(db.rooms)
          .insert(
            RoomsCompanion(
              localUuid: Value(IdGen.uuid()),
              roomNumber: const Value('401'),
              type: const Value('single'),
              price: const Value(15000),
              status: const Value('محجوزة'),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      final bookingId = await db
          .into(db.bookings)
          .insert(
            BookingsCompanion(
              localUuid: Value(IdGen.uuid()),
              roomNumber: const Value('401'),
              guestName: const Value('ضيف'),
              guestPhone: const Value('0500000000'),
              guestNationality: const Value('يمني'),
              checkinDate: const Value('2026-12-20T15:00:00'),
              checkoutDate: const Value('2026-12-23T15:00:00'),
              status: const Value('محجوزة'),
              expectedNights: const Value(3),
              calculatedNights: const Value(3),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      final booking = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(bookingId))).getSingle();
      final calc = await EnhancedBookingCalculationService(
        db,
      ).calculateForBooking(booking, now: DateTime(2026, 12, 27, 16));
      expect(calc.hotelDayCheckout, '2026-12-23');
    });

    test('restore room status uses stored hotel days', () async {
      final now = Time.nowEpoch();
      final todayKey = HotelTimeEngine.getHotelDayKey();
      final tomorrowKey = Time.dateToString(
        DateTime.parse(todayKey).add(const Duration(days: 1)),
      );
      await db
          .into(db.rooms)
          .insert(
            RoomsCompanion(
              localUuid: Value(IdGen.uuid()),
              roomNumber: const Value('402'),
              type: const Value('single'),
              price: const Value(15000),
              status: const Value('شاغرة'),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      await db
          .into(db.bookings)
          .insert(
            BookingsCompanion(
              localUuid: Value(IdGen.uuid()),
              roomNumber: const Value('402'),
              guestName: const Value('ضيف'),
              guestPhone: const Value('0500000000'),
              guestNationality: const Value('يمني'),
              // طوابع مضللة في الماضي؛ المفاتيح المخزّنة تحكم.
              checkinDate: const Value('2026-01-01T15:00:00'),
              checkoutDate: const Value('2026-01-03T15:00:00'),
              hotelDayCheckin: Value(todayKey),
              hotelDayCheckout: Value(tomorrowKey),
              status: const Value('محجوزة'),
              expectedNights: const Value(1),
              calculatedNights: const Value(1),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      final report = await RestoreFixService(db).runAutoFixAfterRestore();
      expect(report.success, isTrue);
      final room = await (db.select(
        db.rooms,
      )..where((r) => r.roomNumber.equals('402'))).getSingle();
      expect(room.status, StatusUtils.roomStatusForOccupancy(true));
    });
  });
}
