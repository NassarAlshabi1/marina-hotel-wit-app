// ============================================================================
//  Guest settlement — integration tests (خطة التسوية في Dart)
//  خدمة مؤرخة + حراس + معاني تخفيض + صلاحية رجعية + تفاوض
//  بيوم فندقي + نقل مقاطع + تعارض تداخل عند السحب + Widget.
//  التواريخ نسبية لليوم الفندقي الحالي لاستقرار CI حول 14:01.
// ============================================================================

library marina_hotel_mobile.test.guest_settlement_service_test;

import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/screens/settings/price_adjustment_settlement_section.dart';
import 'package:marina_hotel_mobile/services/cloudflare_sync_manager.dart';
import 'package:marina_hotel_mobile/services/guest_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/guest_settlement_engine.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/bookings_repository.dart';
import 'package:marina_hotel_mobile/utils/hotel_day_ticker.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';
import 'package:shared_preferences/shared_preferences.dart';

DateTime _day(int offset) {
  final today = DateTime.parse(Time.hotelDayKey());
  return DateTime.utc(today.year, today.month, today.day + offset);
}

String _key(int offset) => GuestSettlementEngine.formatDay(_day(offset));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late GuestPriceAdjustmentService service;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    service = GuestPriceAdjustmentService(db);
  });

  tearDown(() async {
    await db.close();
  });

  Future<Booking> seed({
    String roomNumber = '201',
    int roomPrice = 15000,
    int nights = 10,
    double discount = 0,
    String status = 'checked_in',
    String? actualCheckout,
  }) async {
    final now = Time.nowEpoch();
    await db
        .into(db.rooms)
        .insert(
          RoomsCompanion(
            localUuid: Value(IdGen.uuid()),
            roomNumber: Value(roomNumber),
            type: const Value('standard'),
            price: Value(roomPrice.toDouble()),
            status: const Value('occupied'),
            createdAt: Value(now),
            updatedAt: Value(now),
            lastModified: Value(now),
          ),
        );
    final bookingUuid = IdGen.uuid();
    await db
        .into(db.bookings)
        .insert(
          BookingsCompanion(
            localUuid: Value(bookingUuid),
            roomNumber: Value(roomNumber),
            guestName: const Value('نزيل تسوية'),
            guestPhone: const Value('0500000000'),
            guestNationality: const Value('يمني'),
            checkinDate: Value(_key(-(nights - 1))),
            actualCheckout: Value(actualCheckout),
            status: Value(status),
            discount: Value(discount),
            discountType: const Value('per_night'),
            calculatedNights: Value(nights),
            expectedNights: Value(nights),
            createdAt: Value(now),
            updatedAt: Value(now),
            lastModified: Value(now),
          ),
        );
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.localUuid.equals(bookingUuid))).getSingle();
    for (var i = 0; i < nights; i++) {
      final day = _day(-(nights - 1) + i);
      await db
          .into(db.bookingNights)
          .insert(
            BookingNightsCompanion(
              localUuid: Value(IdGen.uuid()),
              bookingLocalId: Value(booking.id),
              bookingUuidCache: Value(bookingUuid),
              hotelDayKey: Value(GuestSettlementEngine.formatDay(day)),
              nightStart: Value(
                '${GuestSettlementEngine.formatDay(day)}T14:01:00',
              ),
              nightEnd: Value(
                '${GuestSettlementEngine.formatDay(day.add(const Duration(days: 1)))}T12:00:00',
              ),
              nightlyRate: Value(roomPrice.toDouble()),
              baseRate: Value(roomPrice.toDouble()),
              adjustment: const Value(0),
              finalRate: Value(roomPrice.toDouble()),
              sequence: Value(i + 1),
              createdAt: Value(now),
              updatedAt: Value(now),
              lastModified: Value(now),
            ),
          );
    }
    return booking;
  }

  Future<BookingPriceAdjustment> addSurcharge(
    Booking booking, {
    int amount = 2000,
    int fromOffset = -9,
  }) => service.add(
    bookingId: booking.id,
    draft: PriceAdjustmentDraft(
      amount: amount,
      type: 1,
      mode: 'per_night',
      fromDay: _day(fromOffset),
      reason: 'زيادة متفق عليها',
    ),
    appliedBy: 'المدير',
  );

  group('إضافة مؤرخة وذرية', () {
    test('زيادة مؤرخة: تسوية + تدقيق + outbox ليالٍ وإجماليات', () async {
      final booking = await seed();
      await addSurcharge(booking);
      final settlement = await service.currentSettlement(booking.id);
      expect(settlement.totalDue, equals(10 * 17000));
      final audits = await db.select(db.auditLogs).get();
      expect(audits.length, equals(1));
      expect(audits.first.operationType, contains('price_adjustment'));
      final outbox = await db.select(db.outbox).get();
      expect(
        outbox.any((e) => e.entity == 'booking_price_adjustments'),
        isTrue,
      );
      expect(outbox.any((e) => e.entity == 'audit_logs'), isTrue);
    });

    test('حراس: سبب تخفيض، مقطوع بلا فترة، ليلة مجانية', () async {
      final booking = await seed();
      await expectLater(
        service.add(
          bookingId: booking.id,
          draft: PriceAdjustmentDraft(
            amount: 1000,
            type: 0,
            mode: 'per_night',
            fromDay: _day(0),
          ),
        ),
        throwsA(anything),
      );
      await expectLater(
        service.add(
          bookingId: booking.id,
          draft: PriceAdjustmentDraft(
            amount: 1000,
            type: 0,
            mode: 'total',
            fromDay: _day(0),
            reason: 'مقطوع',
          ),
        ),
        throwsA(anything),
      );
      await expectLater(
        service.add(
          bookingId: booking.id,
          draft: PriceAdjustmentDraft(
            amount: 15000,
            type: 0,
            mode: 'per_night',
            fromDay: _day(0),
            reason: 'تصفير',
          ),
        ),
        throwsA(anything),
      );
      // زيادة قبل يوم الدخول الفندقي لا تُنشأ صامتاً لتسري على
      // كامل الإقامة من تاريخ لم يكن النزيل فيه موجوداً.
      await expectLater(
        service.add(
          bookingId: booking.id,
          draft: PriceAdjustmentDraft(
            amount: 1000,
            type: 1,
            mode: 'per_night',
            fromDay: _day(-10),
            reason: 'قبل الدخول',
          ),
        ),
        throwsA(anything),
      );
      expect(await service.activeAdjustments(booking.id), isEmpty);
    });

    test('تداخل وإرثي يحتاجان إقراراً صريحاً', () async {
      final booking = await seed(discount: 500);
      await expectLater(
        addSurcharge(booking),
        throwsA(anything),
        reason: 'خصم إرثي قائم بلا إقرار',
      );
      final first = await service.add(
        bookingId: booking.id,
        draft: PriceAdjustmentDraft(
          amount: 2000,
          type: 1,
          mode: 'per_night',
          fromDay: _day(-9),
          reason: 'زيادة',
        ),
        legacyAcknowledged: true,
      );
      expect(first.isActive, isTrue);
      await expectLater(
        service.add(
          bookingId: booking.id,
          draft: PriceAdjustmentDraft(
            amount: 1000,
            type: 1,
            mode: 'per_night',
            fromDay: _day(-5),
            reason: 'زيادة ثانية متداخلة',
          ),
          legacyAcknowledged: true,
        ),
        throwsA(anything),
      );
    });

    test('حجز مكتمل مجمد في المسار العادي', () async {
      final booking = await seed(
        status: 'مكتمل',
        actualCheckout: '${_key(0)}T12:00:00',
      );
      await expectLater(addSurcharge(booking), throwsA(anything));
    });
  });

  group('معاني التخفيض الثلاثة', () {
    test('افتراضي إيقاف الزيادة: عودة للأساس من اليوم', () async {
      final booking = await seed();
      final surcharge = await addSurcharge(booking);
      await service.reduceFromSurcharge(
        adjustmentUuid: surcharge.localUuid,
        amount: 2000,
        fromDay: _day(0),
        meaning: ReductionMeaning.stopIncreaseToBase,
        reason: 'إيقاف الزيادة',
        appliedBy: 'المدير',
      );
      final settlement = await service.currentSettlement(booking.id);
      expect(settlement.totalDue, equals(9 * 17000 + 15000));
    });

    test('نزول صريح تحت الأساس إلى 13,000', () async {
      final booking = await seed();
      final surcharge = await addSurcharge(booking);
      // المبلغ مكوّن ما تحت الأساس: 15,000 − 2,000 = 13,000
      await service.reduceFromSurcharge(
        adjustmentUuid: surcharge.localUuid,
        amount: 2000,
        fromDay: _day(0),
        meaning: ReductionMeaning.belowBase,
        reason: 'نزول تحت الأساس',
        appliedBy: 'المدير',
      );
      final settlement = await service.currentSettlement(booking.id);
      expect(settlement.totalDue, equals(9 * 17000 + 13000));
    });

    test('مقطوع بفترة صريحة لا يغير سعر الليلة الجاري', () async {
      final booking = await seed();
      final surcharge = await addSurcharge(booking);
      await service.reduceFromSurcharge(
        adjustmentUuid: surcharge.localUuid,
        amount: 2000,
        fromDay: _day(0),
        meaning: ReductionMeaning.lumpSum,
        lumpToDay: _day(0),
        reason: 'خصم مقطوع',
        appliedBy: 'المدير',
      );
      final settlement = await service.currentSettlement(booking.id);
      expect(settlement.totalDue, equals(9 * 17000 + 15000 - 2000));
    });
  });

  group('صلاحية التصحيح الرجعي', () {
    Future<void> setSession(String userType, List<String> permissions) async {
      SharedPreferences.setMockInitialValues({
        'current_user': jsonEncode({
          'username': 'tester',
          'user_type': userType,
          'permissions': permissions,
        }),
      });
    }

    test(
      'موظف بمفتاح ومشرف بلا مفتاح يُرفضان رجعياً، مدير كامل بلا مفتاح يمر',
      () async {
        final booking = await seed();
        final surcharge = await addSurcharge(booking);

        await setSession('employee', ['payments.discount']);
        await expectLater(
          service.retroactiveCancel(
            adjustmentUuid: surcharge.localUuid,
            reason: 'إلغاء رجعي',
          ),
          throwsStateError,
        );

        await setSession('supervisor', []);
        await expectLater(
          service.retroactiveCancel(
            adjustmentUuid: surcharge.localUuid,
            reason: 'إلغاء رجعي',
          ),
          throwsStateError,
        );

        // المدير الكامل بلا مفتاح payments.discount يمر.
        await setSession('manager', []);
        await service.retroactiveCancel(
          adjustmentUuid: surcharge.localUuid,
          reason: 'إلغاء رجعي موثق',
          appliedBy: 'المدير',
        );
        final active = await service.activeAdjustments(booking.id);
        expect(active, isEmpty);
      },
    );
  });

  group('تفاوض ونقل', () {
    test('تفاوض افتراضي من اليوم الفندقي الحالي لا الدخول', () async {
      final booking = await seed();
      SharedPreferences.setMockInitialValues({
        'current_user': jsonEncode({
          'username': 'tester',
          'user_type': 'manager',
          'permissions': <String>[],
        }),
      });
      final created = await service.negotiate(
        bookingId: booking.id,
        increasePerNight: 1000,
        fromDay: _day(0),
        appliedBy: 'المدير',
        reason: 'تفاوض متفق عليه',
      );
      expect(created, isTrue);
      final active = await service.activeAdjustments(booking.id);
      expect(active.length, equals(1));
      expect(active.first.effectiveHotelDay, equals(_key(0)));
    });

    test(
      'نقل بلا قرار يُرفض، وباستمرار مقاطع ومدفوعات تاريخية ثابتة',
      () async {
        final booking = await seed();
        await db
            .into(db.rooms)
            .insert(
              RoomsCompanion(
                localUuid: Value(IdGen.uuid()),
                roomNumber: const Value('202'),
                type: const Value('standard'),
                price: const Value(20000),
                status: const Value('vacant'),
                createdAt: Value(Time.nowEpoch()),
                updatedAt: Value(Time.nowEpoch()),
                lastModified: Value(Time.nowEpoch()),
              ),
            );
        await addSurcharge(booking);
        final now = Time.nowEpoch();
        await db
            .into(db.payments)
            .insert(
              PaymentsCompanion(
                localUuid: Value(IdGen.uuid()),
                bookingLocalId: Value(booking.id),
                bookingUuidCache: Value(booking.localUuid),
                roomNumber: const Value('201'),
                amount: const Value(50000),
                paymentDate: Value('${_key(-5)}T15:00:00'),
                paymentMethod: const Value('cash'),
                revenueType: const Value('room'),
                createdAt: Value(now),
                updatedAt: Value(now),
                lastModified: Value(now),
              ),
            );

        final repo = BookingsRepository(db);
        await expectLater(
          repo.update(booking.id, roomNumber: '202'),
          throwsA(anything),
        );

        await repo.update(
          booking.id,
          roomNumber: '202',
          transferDecision: TransferDecision.continueAdjustments,
          actorName: 'المدير',
        );
        final active = await service.activeAdjustments(booking.id);
        expect(active.length, equals(2));
        final closed = active.where((a) => a.endHotelDay != null).single;
        final open = active.where((a) => a.endHotelDay == null).single;
        expect(closed.roomNumber, equals('201'));
        expect(closed.endHotelDay, equals(_key(-1)));
        expect(open.roomNumber, equals('202'));
        expect(open.effectiveHotelDay, equals(_key(0)));
        final payments = await db.select(db.payments).get();
        expect(payments.single.roomNumber, equals('201'));
        final audits = await db.select(db.auditLogs).get();
        expect(audits.any((a) => a.operationType == 'room_transfer'), isTrue);
      },
    );
  });

  group('تعارض تداخل عند السحب', () {
    test('فترتان متداخلتان مسحوبتان: تعارض مرئي واحد بلا فقدان', () async {
      final booking = await seed();
      final manager = CloudflareSyncManager();
      await manager.initialize(database: db);
      Map<String, dynamic> record(String uuid, int amount) => {
        'local_uuid': uuid,
        'booking_local_uuid': booking.localUuid,
        'booking_uuid': booking.localUuid,
        'room_number': '201',
        'amount': amount.toDouble(),
        'effective_hotel_day': _key(-5),
        'end_hotel_day': null,
        'is_active': 1,
        'reason': 'زيادة مسحوبة',
        'adjustment_type': 1,
        'adjustment_mode': 'per_night',
        'version': 1,
        'created_at': Time.nowEpoch(),
        'updated_at': Time.nowEpoch(),
        'last_modified': Time.nowEpoch(),
      };
      await manager.applyPulledRecords([
        (entity: 'booking_price_adjustments', record: record('adj-a', 1000)),
        (entity: 'booking_price_adjustments', record: record('adj-b', 500)),
      ]);
      // إعادة سحب نفس الصف لا تكرر التعارض
      await manager.applyPulledRecords([
        (entity: 'booking_price_adjustments', record: record('adj-b', 500)),
      ]);
      final conflicts = await db.select(db.syncConflicts).get();
      final overlaps = conflicts
          .where((c) => c.resolution == 'overlapping_price_periods')
          .toList();
      expect(overlaps.length, equals(1));
      final active = await service.activeAdjustments(booking.id);
      expect(active.length, equals(2));
    });
  });

  group('Widget قسم التسوية', () {
    testWidgets('عرض بلا صلاحية خصم: بطاقة بلا أزرار تعديل', (tester) async {
      final booking = await seed();
      await addSurcharge(booking);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PriceAdjustmentSettlementSection(
                booking: booking,
                db: db,
                canDiscountPayments: false,
                canRetroactive: false,
                appliedBy: 'المدير',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('تسوية'), findsWidgets);
      expect(find.textContaining('التعديل بصلاحية الخصم فقط'), findsWidgets);
      HotelDayTicker.instance.dispose();
    });

    testWidgets('بلا أي صلاحية: القسم ظاهر للعرض بلا أزرار تحرير', (
      tester,
    ) async {
      final booking = await seed();
      await addSurcharge(booking);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PriceAdjustmentSettlementSection(
                booking: booking,
                db: db,
                canDiscountPayments: false,
                canRetroactive: false,
                appliedBy: 'موظف',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('تسوية'), findsWidgets);
      expect(find.textContaining('زيادة'), findsWidgets);
      expect(find.text('إضافة زيادة / تخفيض مؤرخة'), findsNothing);
      HotelDayTicker.instance.dispose();
    });
  });
}
