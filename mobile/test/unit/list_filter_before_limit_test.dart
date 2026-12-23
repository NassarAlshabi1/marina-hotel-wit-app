// فلترة الحالة في SQL قبل LIMIT: حدّ القائمة كان يقطع أولاً ثم
// تُفلتر الحالة في Dart فتختفي عناصر نشطة أقدم خلف منتهية أحدث.
// وwatchRecentByHotelDayKey: مدفوعات يوم فندقي واحد فقط بنفس مسند
// الإجمالي، لا بثّ كل المدفوعات.
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/daos/bookings_dao.dart';
import 'package:marina_hotel_mobile/services/daos/debts_dao.dart';
import 'package:marina_hotel_mobile/services/daos/outbox_dao.dart';
import 'package:marina_hotel_mobile/services/daos/rooms_dao.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/payments_repository.dart';
import 'package:marina_hotel_mobile/utils/status_utils.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const now = 1700000000;

  late AppDatabase db;
  late OutboxDao outbox;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    outbox = OutboxDao(db);
  });
  tearDown(() => db.close());

  Future<void> room(String number, String status) => db
      .into(db.rooms)
      .insert(
        RoomsCompanion.insert(
          localUuid: 'room-$number',
          createdAt: now,
          updatedAt: now,
          lastModified: now,
          roomNumber: number,
          type: 'مزدوجة',
          price: 15000,
          status: status,
        ),
      );

  Future<void> booking(String guest, String checkin, String status) => db
      .into(db.bookings)
      .insert(
        BookingsCompanion.insert(
          localUuid: 'bk-$guest',
          createdAt: now,
          updatedAt: now,
          lastModified: now,
          roomNumber: '101',
          guestName: guest,
          guestPhone: '777000000',
          guestNationality: 'يمني',
          checkinDate: checkin,
          status: status,
        ),
      );

  Future<void> debt(
    String guest,
    String paymentDate, {
    required int isSettled,
    required double remaining,
  }) => db
      .into(db.debts)
      .insert(
        DebtsCompanion.insert(
          localUuid: 'debt-$guest',
          guestName: guest,
          checkinDate: '2026-01-01',
          checkoutDate: '2026-01-03',
          totalAmount: remaining,
          paidAmount: 0,
          remainingAmount: remaining,
          paymentDate: paymentDate,
          isSettled: Value(isSettled),
          createdAt: now,
          updatedAt: now,
          lastModified: now,
        ),
      );

  test('الغرف الشاغرة لا تختفي خلف محجوزة عند LIMIT صغير', () async {
    await room('101', 'محجوزة');
    await room('102', 'صيانة');
    await room('103', 'محجوزة');
    await room('104', ' Available ');
    await room('105', 'شاغرة');

    final rooms = await RoomsDao(
      db,
      outbox,
    ).watchList(statuses: StatusUtils.availableRoomStatuses, limit: 2).first;
    expect(rooms.map((r) => r.roomNumber), containsAll(['104', '105']));
    expect(rooms, hasLength(2));
  });

  test('الحجوزات النشطة لا تختفي خلف مكتملة أحدث عند LIMIT', () async {
    await room('101', 'محجوزة');
    await booking('مكتمل1', '2026-03-03', 'مكتمل');
    await booking('مكتمل2', '2026-03-02', 'Completed');
    await booking('مغادر', '2026-03-01', 'غادر');
    await booking('نشط', '2026-02-01', 'محجوزة');

    final visible = await BookingsDao(db, outbox)
        .watchList(
          excludedStatuses: StatusUtils.departedBookingStatuses,
          limit: 2,
        )
        .first;
    expect(visible.map((b) => b.guestName), ['نشط']);

    final active = await BookingsDao(
      db,
      outbox,
    ).watchList(statuses: StatusUtils.activeBookingStatusesWithAliases).first;
    expect(active.map((b) => b.guestName), ['نشط']);
  });

  test('الديون غير المسدّدة لا تختفي خلف مسدّدة أحدث عند LIMIT', () async {
    await debt('مسدد1', '2026-03-03', isSettled: 1, remaining: 0);
    await debt('مسدد2', '2026-03-02', isSettled: 0, remaining: 0);
    await debt('نشط', '2026-02-01', isSettled: 0, remaining: 5000);

    final pending = await DebtsDao(
      db,
      outbox,
    ).watchList(settled: false, limit: 1).first;
    expect(pending.map((d) => d.guestName), ['نشط']);

    final settled = await DebtsDao(
      db,
      outbox,
    ).watchList(settled: true, limit: 1).first;
    expect(settled.map((d) => d.guestName), ['مسدد1']);
  });

  test('watchRecentByHotelDayKey: يوم واحد فقط وبنفس مسند الإجمالي', () async {
    Future<void> payment(
      String uuid,
      double amount,
      String paymentDate, {
      String? hotelDayKey,
      bool isVoided = false,
      bool isPendingBalance = false,
    }) => db
        .into(db.payments)
        .insert(
          PaymentsCompanion.insert(
            localUuid: uuid,
            createdAt: now,
            updatedAt: now,
            lastModified: now,
            amount: amount,
            paymentDate: paymentDate,
            paymentMethod: 'نقدي',
            revenueType: 'room',
            hotelDayKey: Value(hotelDayKey),
            isVoided: Value(isVoided),
            isPendingBalance: Value(isPendingBalance),
          ),
        );

    // اليوم الفندقي 2026-06-28: مفتاح مخزّن + legacy بلا مفتاح (Z).
    await payment('p1', 100, '2026-06-28T15:00:00', hotelDayKey: '2026-06-28');
    await payment('p2', 50, '2026-06-28T14:00:00.000Z'); // 17:00 عدن
    // مستبعدات: يوم آخر، ملغاة، معلّقة.
    await payment('p3', 999, '2026-06-27T15:00:00', hotelDayKey: '2026-06-27');
    await payment(
      'p4',
      888,
      '2026-06-28T16:00:00',
      hotelDayKey: '2026-06-28',
      isVoided: true,
    );
    await payment(
      'p5',
      777,
      '2026-06-28T17:00:00',
      hotelDayKey: '2026-06-28',
      isPendingBalance: true,
    );

    final repo = PaymentsRepository(db);
    final recent = await repo.watchRecentByHotelDayKey('2026-06-28').first;
    expect(
      recent.map((p) => p.localUuid),
      ['p2', 'p1'],
      reason: 'الأحدث بتوقيت الفندق أولاً (17:00 قبل 15:00)',
    );
    expect(await repo.watchTotalByHotelDayKey('2026-06-28').first, 150);
    expect(
      recent.fold<double>(0, (sum, p) => sum + p.amount),
      await repo.watchTotalByHotelDayKey('2026-06-28').first,
      reason: 'القائمة والإجمالي بنفس المسند',
    );
  });
}
