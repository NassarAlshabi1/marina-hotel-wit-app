// تصنيف اليوم الفندقي (حدّ 14:01 Asia/Aden) في الشاشات والحسابات:
// المفتاح المخزّن يغلب، وبدونه يُشتق من وقت التسجيل — دفعة
// 2026-12-25 01:00 تنتمي لليوم الفندقي 2026-12-24 وتُعرض 2026/12/24.
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/screens/payments/booking_payment_screen.dart'
    show lastPaymentHotelDateLabel, selectLastPaymentByHotelDay;
import 'package:marina_hotel_mobile/services/daos/expenses_dao.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/daos/payments_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/expenses_repository.dart';
import 'package:marina_hotel_mobile/services/search/global_search_service.dart';
import 'package:marina_hotel_mobile/src/finance/finance_date_utils.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HotelTimeEngine generic resolver', () {
    test('stored key wins over the registration date', () {
      expect(
        HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: '2026-12-20',
          date: '2026-12-25 01:00:00',
        ),
        '2026-12-20',
      );
    });

    test('01:00 next calendar day belongs to previous hotel day', () {
      expect(
        HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: null,
          date: '2026-12-25 01:00:00',
        ),
        '2026-12-24',
      );
      expect(
        HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: '',
          date: '2026-12-24 14:00:59',
        ),
        '2026-12-23',
      );
      expect(
        HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: null,
          date: '2026-12-24 14:01:00',
        ),
        '2026-12-24',
      );
    });

    test('date-only is its own hotel day; invalid is null', () {
      expect(
        HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: null,
          date: '2026-12-25',
        ),
        '2026-12-25',
      );
      expect(
        HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: null,
          date: 'not-a-date',
        ),
        isNull,
      );
      expect(
        HotelTimeEngine.resolveHotelDayKey(storedHotelDayKey: null, date: ''),
        isNull,
      );
    });

    test('UTC stamp converts to Aden wall clock before the boundary', () {
      // 2026-12-24T22:00Z = 2026-12-25 01:00 Asia/Aden -> hotel 12-24.
      expect(
        HotelTimeEngine.resolveHotelDayKey(
          storedHotelDayKey: null,
          date: '2026-12-24T22:00:00Z',
        ),
        '2026-12-24',
      );
    });

    test('hotelDateTime keeps actual time on the hotel-day date', () {
      final shown = HotelTimeEngine.hotelDateTime(
        storedHotelDayKey: null,
        date: '2026-12-25 01:00:00',
      );
      expect(shown, isNotNull);
      expect(
        (shown!.year, shown.month, shown.day, shown.hour),
        (2026, 12, 24, 1),
      );
    });

    test('age counts hotel days, stored key wins', () {
      final now = DateTime(2026, 12, 25, 1); // hotel day 2026-12-24
      expect(
        HotelTimeEngine.hotelDayAgeInDays(
          storedHotelDayKey: null,
          date: '2026-11-24 15:00:00',
          now: now,
        ),
        30,
      );
      expect(
        HotelTimeEngine.hotelDayAgeInDays(
          storedHotelDayKey: '2026-12-24',
          date: '2026-11-01',
          now: now,
        ),
        0,
      );
    });

    test('finance label date resolves the hotel day', () {
      expect(
        hotelDayLabelDate(date: '2026-12-25 01:00:00'),
        DateTime(2026, 12, 24),
      );
      expect(
        currentHotelDayLabel(now: DateTime(2026, 12, 25, 1)),
        DateTime(2026, 12, 24),
      );
    });
  });

  group('database classification', () {
    late AppDatabase db;
    late int now;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      now = Time.nowEpoch();
    });

    tearDown(() async => db.close());

    Future<Payment> insertPayment({
      required String paymentDate,
      String? hotelDayKey,
      double amount = 100,
      bool isVoided = false,
      bool isPendingBalance = false,
      int createdAt = 0,
    }) async {
      final id = await db
          .into(db.payments)
          .insert(
            PaymentsCompanion(
              localUuid: Value(IdGen.uuid()),
              amount: Value(amount),
              paymentDate: Value(paymentDate),
              paymentMethod: const Value('نقدي'),
              revenueType: const Value('room'),
              hotelDayKey: Value(hotelDayKey),
              isVoided: Value(isVoided),
              isPendingBalance: Value(isPendingBalance),
              createdAt: Value(createdAt == 0 ? now : createdAt),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      return (db.select(
        db.payments,
      )..where((p) => p.id.equals(id))).getSingle();
    }

    Future<void> insertExpense({
      required String date,
      String? hotelDayKey,
      double amount = 10,
    }) async {
      await db
          .into(db.expenses)
          .insert(
            ExpensesCompanion(
              localUuid: Value(IdGen.uuid()),
              expenseType: const Value('صيانة'),
              description: const Value('fixture'),
              amount: Value(amount),
              date: Value(date),
              hotelDayKey: Value(hotelDayKey),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
    }

    test('last payment strip selects and labels by hotel day', () async {
      final evening = await insertPayment(
        paymentDate: '2026-12-24 20:00:00',
        amount: 500,
      );
      final afterMidnight = await insertPayment(
        paymentDate: '2026-12-25 01:00:00',
        amount: 700,
      );
      // Same hotel day (24): the 01:00 payment is the latest actual one.
      final selected = selectLastPaymentByHotelDay([evening, afterMidnight]);
      expect(selected?.id, afterMidnight.id);
      expect(lastPaymentHotelDateLabel(afterMidnight), '2026/12/24');

      // A payment of hotel day 25 outranks it; voided/pending never win.
      final nextDay = await insertPayment(
        paymentDate: '2026-12-25 15:00:00',
        amount: 900,
      );
      final voidedLater = await insertPayment(
        paymentDate: '2026-12-26 15:00:00',
        amount: 999,
        isVoided: true,
      );
      final pendingLater = await insertPayment(
        paymentDate: '2026-12-26 16:00:00',
        amount: 998,
        isPendingBalance: true,
      );
      expect(
        selectLastPaymentByHotelDay([
          evening,
          afterMidnight,
          nextDay,
          voidedLater,
          pendingLater,
        ])?.id,
        nextDay.id,
      );

      // Stored key wins: dated 25th 15:00 but stored as hotel day 24.
      final storedEarlier = await insertPayment(
        paymentDate: '2026-12-25 15:00:00',
        hotelDayKey: '2026-12-24',
        amount: 950,
      );
      expect(
        selectLastPaymentByHotelDay([storedEarlier, nextDay])?.id,
        nextDay.id,
      );
      expect(lastPaymentHotelDateLabel(storedEarlier), '2026/12/24');
    });

    test('expenses range includes next-morning legacy rows only', () async {
      await insertExpense(date: '2026-12-24 10:00:00'); // hotel 23: out
      await insertExpense(date: '2026-12-24 15:00:00'); // hotel 24: in
      await insertExpense(date: '2026-12-25 01:00:00'); // hotel 24: in
      await insertExpense(date: '2026-12-25 14:01:00'); // hotel 25: out
      await insertExpense(date: '2026-12-25 01:00:00', hotelDayKey: ''); // in
      await insertExpense(
        date: '2026-12-20 10:00:00',
        hotelDayKey: '2026-12-24',
      ); // stored wins: in

      final dao = ExpensesDao(db, OutboxDao(db));
      final rows = await dao.listFilteredByHotelDay(
        fromHotelDay: '2026-12-24',
        toHotelDay: '2026-12-24',
      );
      expect(rows, hasLength(4));

      final byDay = await dao.listByHotelDayKey('2026-12-24');
      expect(byDay, hasLength(4));

      final repo = ExpensesRepository(db);
      expect(await repo.getTotalByHotelDayKey('2026-12-24'), 40);
      expect(await repo.getTotalByDate('2026-12-24'), 40);
    });

    test('payments DAO day list resolves legacy and stored keys', () async {
      await insertPayment(paymentDate: '2026-12-25 01:00:00');
      await insertPayment(paymentDate: '2026-12-24 10:00:00');
      await insertPayment(
        paymentDate: '2026-12-20 10:00:00',
        hotelDayKey: '2026-12-24',
      );
      final dao = PaymentsDao(db, OutboxDao(db));
      final rows = await dao.listByHotelDayKey('2026-12-24');
      expect(rows, hasLength(2));
      final watched = await dao.watchByHotelDayKey('2026-12-24').first;
      expect(watched, hasLength(2));
    });

    test('global search range and dayKey use the hotel day', () async {
      await insertPayment(paymentDate: '2026-12-25 01:00:00', amount: 12345);
      await insertPayment(paymentDate: '2026-12-25 15:00:00', amount: 12345);
      final service = GlobalSearchService(db);
      final results = await service.search(
        const GlobalSearchQuery(
          text: '12345',
          fromDay: '2026-12-24',
          toDay: '2026-12-24',
          kinds: {SearchEntityKind.payment},
        ),
      );
      final hits = results.hits[SearchEntityKind.payment] ?? const [];
      expect(hits, hasLength(1));
      expect(hits.single.dayKey, '2026-12-24');
    });
  });
}
