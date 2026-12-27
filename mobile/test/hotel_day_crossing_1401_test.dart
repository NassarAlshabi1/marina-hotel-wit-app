// عبور اليوم الفندقي 14:01 Asia/Aden — ساعة محقونة:
// حوار مفتوح (بانر)، رفض التزام قديم، صلاحية داخل المعاملة،
// appliedBy من الجلسة، مدير/غيره رجعياً، جهازان، فلتر تقارير.
library marina_hotel_mobile.test.hotel_day_crossing_1401_test;

import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/booking_derived_fields_service.dart';
import 'package:marina_hotel_mobile/services/guest_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/utils/hotel_day_ticker.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';
import 'package:marina_hotel_mobile/widgets/hotel_day_crossing_banner.dart';
import 'package:marina_hotel_mobile/widgets/report_date_filter.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 13:00 عدن 2026-12-25 = يوم فندقي 2026-12-24.
  var nowUtc = DateTime.utc(2026, 12, 25, 10);
  late AppDatabase db;
  late GuestPriceAdjustmentService service;

  setUp(() {
    nowUtc = DateTime.utc(2026, 12, 25, 10);
    HotelDayTicker.instance.resetForTesting(nowProvider: () => nowUtc);
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    service = GuestPriceAdjustmentService(db);
  });

  tearDown(() async {
    HotelDayTicker.instance.resetForTesting();
    HotelDayTicker.instance.dispose();
    await db.close();
  });

  void crossDay() {
    nowUtc = DateTime.utc(2026, 12, 25, 11, 2); // 14:02 عدن
    HotelDayTicker.instance.checkNow();
  }

  Future<void> setSession(
    String userType,
    List<String> permissions, {
    String fullName = 'منفّذ الجلسة',
  }) async {
    SharedPreferences.setMockInitialValues({
      'current_user': jsonEncode({
        'username': 'tester',
        'full_name': fullName,
        'user_type': userType,
        'permissions': permissions,
      }),
    });
  }

  Future<Booking> seed(AppDatabase database, String room) async {
    final now = Time.nowEpoch();
    await database
        .into(database.rooms)
        .insert(
          RoomsCompanion(
            localUuid: Value(IdGen.uuid()),
            roomNumber: Value(room),
            type: const Value('standard'),
            price: const Value(15000),
            status: const Value('occupied'),
            createdAt: Value(now),
            updatedAt: Value(now),
            lastModified: Value(now),
          ),
        );
    final uuid = IdGen.uuid();
    await database
        .into(database.bookings)
        .insert(
          BookingsCompanion(
            localUuid: Value(uuid),
            roomNumber: Value(room),
            guestName: const Value('نزيل عبور'),
            guestPhone: const Value('0500000000'),
            guestNationality: const Value('يمني'),
            checkinDate: const Value('2026-12-20'),
            status: const Value('checked_in'),
            calculatedNights: const Value(10),
            expectedNights: const Value(10),
            createdAt: Value(now),
            updatedAt: Value(now),
            lastModified: Value(now),
          ),
        );
    final booking = await (database.select(
      database.bookings,
    )..where((b) => b.localUuid.equals(uuid))).getSingle();
    for (var i = 0; i < 10; i++) {
      final day = DateTime.utc(2026, 12, 20 + i);
      final key =
          '${day.year}-${day.month.toString().padLeft(2, '0')}-'
          '${day.day.toString().padLeft(2, '0')}';
      await database
          .into(database.bookingNights)
          .insert(
            BookingNightsCompanion(
              localUuid: Value(IdGen.uuid()),
              bookingLocalId: Value(booking.id),
              bookingUuidCache: Value(uuid),
              hotelDayKey: Value(key),
              nightStart: Value('${key}T14:01:00'),
              nightEnd: Value('${key}T12:00:00'),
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

  test('رفض التزام اختلف يومه عن المعاينة بلا كتابة، ثم نجاح بعدها', () async {
    final booking = await seed(db, '301');
    await setSession('manager', []);
    final previewDay = HotelDayTicker.instance.currentDayKey;
    expect(previewDay, '2026-12-24');
    crossDay();
    await expectLater(
      service.negotiate(
        bookingId: booking.id,
        increasePerNight: 1000,
        fromDay: DateTime.utc(2026, 12, 25),
        reason: 'تفاوض عبور',
        appliedBy: 'مدّعٍ آخر',
        expectedHotelDayKey: previewDay,
      ),
      throwsA(isA<HotelDayChangedException>()),
    );
    expect(await service.activeAdjustments(booking.id), isEmpty);

    final created = await service.negotiate(
      bookingId: booking.id,
      increasePerNight: 1000,
      fromDay: DateTime.utc(2026, 12, 25),
      reason: 'تفاوض عبور',
      appliedBy: 'مدّعٍ آخر',
      expectedHotelDayKey: '2026-12-25',
    );
    expect(created, isTrue);
    final active = await service.activeAdjustments(booking.id);
    expect(active.single.appliedBy, 'منفّذ الجلسة');
  });

  test('صاحب المفتاح من اليوم الحالي، والرجعي للمدير فقط', () async {
    final booking = await seed(db, '302');
    crossDay(); // اليوم 2026-12-25
    await setSession('employee', ['payments.discount']);
    expect(
      await service.negotiate(
        bookingId: booking.id,
        increasePerNight: 500,
        fromDay: DateTime.utc(2026, 12, 25),
        reason: 'من اليوم',
      ),
      isTrue,
    );
    // نفس السريان صار رجعياً لو كان 24 — غير المدير يُرفض.
    await expectLater(
      service.negotiateDecrease(
        bookingId: booking.id,
        decreasePerNight: 300,
        fromDay: DateTime.utc(2026, 12, 24),
        reason: 'رجعي',
      ),
      throwsStateError,
    );
    await setSession('manager', []);
    await service.negotiateDecrease(
      bookingId: booking.id,
      decreasePerNight: 300,
      fromDay: DateTime.utc(2026, 12, 24),
      reason: 'رجعي مدير',
    );
  });

  test('إلغاء الصلاحية قبل الالتزام يرفض داخل المعاملة', () async {
    final booking = await seed(db, '303');
    await setSession('employee', ['payments.discount']);
    // أُلغيت الصلاحية أثناء حوار مفتوح.
    await setSession('employee', []);
    await expectLater(
      service.negotiate(
        bookingId: booking.id,
        increasePerNight: 500,
        fromDay: DateTime.utc(2026, 12, 24),
        reason: 'بلا صلاحية الآن',
      ),
      throwsStateError,
    );
    expect(await service.activeAdjustments(booking.id), isEmpty);
  });

  test('جهازان: معاينة قديمة تُرفض على أحدهما والآخر يلتزم صحيحاً', () async {
    final db2 = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db2.close);
    final booking1 = await seed(db, '304');
    final booking2 = await seed(db2, '304');
    await setSession('manager', []);
    crossDay();
    await expectLater(
      service.negotiate(
        bookingId: booking1.id,
        increasePerNight: 700,
        fromDay: DateTime.utc(2026, 12, 25),
        reason: 'جهاز أول معاينة قديمة',
        expectedHotelDayKey: '2026-12-24',
      ),
      throwsA(isA<HotelDayChangedException>()),
    );
    expect(
      await GuestPriceAdjustmentService(db2).negotiate(
        bookingId: booking2.id,
        increasePerNight: 700,
        fromDay: DateTime.utc(2026, 12, 25),
        reason: 'جهاز ثانٍ معاينة محدثة',
        expectedHotelDayKey: '2026-12-25',
      ),
      isTrue,
    );
  });

  test('ترقية مؤقت محلياً على جهازين idempotent بلا تكرار', () async {
    Future<AppDatabase> device(String uuid) async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final now = Time.nowEpoch();
      await database
          .into(database.rooms)
          .insert(
            RoomsCompanion(
              localUuid: Value(IdGen.uuid()),
              roomNumber: const Value('305'),
              type: const Value('standard'),
              price: const Value(15000),
              status: const Value('occupied'),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      await database
          .into(database.bookings)
          .insert(
            BookingsCompanion(
              localUuid: Value(uuid),
              roomNumber: const Value('305'),
              guestName: const Value('مؤقت'),
              guestPhone: const Value('0500000000'),
              guestNationality: const Value('يمني'),
              checkinDate: const Value('2026-12-25T10:00:00.000'),
              checkoutDate: const Value('2026-12-28T14:00:00.000'),
              status: const Value('مؤقت'),
              expectedNights: const Value(1),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
      return database;
    }

    for (final uuid in ['dev-a', 'dev-b']) {
      final database = await device(uuid);
      addTearDown(database.close);
      crossDay();
      await BookingDerivedFieldsService(
        database,
      ).refreshAllActiveBookings(enqueueOutbox: false);
      await BookingDerivedFieldsService(
        database,
      ).refreshAllActiveBookings(enqueueOutbox: false);
      final booking = await database.select(database.bookings).getSingle();
      expect(booking.status, 'محجوزة');
      final outbox = await database.select(database.outbox).get();
      expect(
        outbox.where((e) => e.entity == 'bookings').length,
        1,
        reason: 'ترقية واحدة فقط لكل جهاز',
      );
    }
  });

  testWidgets('بانر العبور يظهر بعد العبور ويستدعي إعادة المعاينة', (
    tester,
  ) async {
    var repreviewed = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HotelDayCrossingBanner(
            previewHotelDayKey: '2026-12-24',
            onRepreview: () => repreviewed = true,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('تغيّر اليوم الفندقي'), findsNothing);
    crossDay();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.textContaining('تغيّر اليوم الفندقي'), findsOneWidget);
    await tester.tap(find.text('إعادة المعاينة لليوم الجديد'));
    expect(repreviewed, isTrue);
    HotelDayTicker.instance.dispose();
  });

  testWidgets('فلتر تقارير افتراضي يتحدث عند العبور ويدوي لا يتغير', (
    tester,
  ) async {
    final ranges = <DateRange>[];
    final controller = DateFilterController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReportDateFilterWidget(
            controller: controller,
            onDateRangeChanged: ranges.add,
          ),
        ),
      ),
    );
    await tester.pump();
    crossDay();
    await tester.pump();
    expect(ranges, isNotEmpty);
    expect(ranges.last.from!.day, 25);
    // نطاق يدوي لا يُمس عند عبور لاحق.
    controller.setDates(
      DateTime(2026, 12, 1, 14, 1),
      DateTime(2026, 12, 2, 14),
    );
    await tester.pump();
    final manualCount = ranges.length;
    nowUtc = DateTime.utc(2026, 12, 26, 11, 2);
    HotelDayTicker.instance.checkNow();
    await tester.pump();
    expect(ranges.length, manualCount);
    expect(controller.fromDate!.day, 1);
    HotelDayTicker.instance.dispose();
  });
}
