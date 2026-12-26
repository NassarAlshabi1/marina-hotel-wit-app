// فجوات التسوية غير P0 (مطابقة عقد Kotlin): رسالة أساس مجهول
// موحدة، تدقيق كامل، نطاق غرفة، دين بلا تكرار، أداء تقارير
// بتجميع مسبق، حالات الخطة 15، تساوي الأسطح، محاكاة جهازين
// أوفلاين عقدياً عبر outbox، وWidget شاشة الدفع الضيقة الداكنة.
import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:marina_hotel_mobile/providers/repository_providers.dart';
import 'package:marina_hotel_mobile/screens/payments/booking_checkout_screen.dart';
import 'package:marina_hotel_mobile/screens/payments/booking_payment_screen.dart';
import 'package:marina_hotel_mobile/services/cloudflare_sync_manager.dart';
import 'package:marina_hotel_mobile/services/enhanced_booking_calculation_service.dart';
import 'package:marina_hotel_mobile/services/guest_price_adjustment_service.dart';
import 'package:marina_hotel_mobile/services/guest_settlement_engine.dart';
import 'package:marina_hotel_mobile/utils/hotel_day_ticker.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';
import 'package:marina_hotel_mobile/services/repositories/bookings_repository.dart';
import 'package:marina_hotel_mobile/services/repositories/debts_repository.dart';
import 'package:marina_hotel_mobile/services/transfer_decision_reminder_store.dart';
import 'package:marina_hotel_mobile/utils/hotel_time_engine.dart';
import 'package:marina_hotel_mobile/utils/id.dart';
import 'package:marina_hotel_mobile/utils/time.dart';
import 'package:shared_preferences/shared_preferences.dart';

DateTime _day(int offset) {
  final today = DateTime.parse(Time.hotelDayKey());
  return DateTime.utc(today.year, today.month, today.day + offset);
}

String _key(int offset) => GuestSettlementEngine.formatDay(_day(offset));

void _managerSession() {
  SharedPreferences.setMockInitialValues({
    'current_user': jsonEncode({
      'username': 'tester',
      'name': 'المدير',
      'user_type': 'admin',
      'permissions': <String>['all'],
    }),
  });
}

Future<Booking> _seed(
  AppDatabase db, {
  String roomNumber = '201',
  int roomPrice = 15000,
  int nights = 10,
  double discount = 0,
  String discountType = 'per_night',
  String status = 'نشط',
  String? bookingUuid,
  bool withNights = true,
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
  final uuid = bookingUuid ?? IdGen.uuid();
  await db
      .into(db.bookings)
      .insert(
        BookingsCompanion(
          localUuid: Value(uuid),
          roomNumber: Value(roomNumber),
          guestName: const Value('نزيل تسوية'),
          guestPhone: const Value('0500000000'),
          guestNationality: const Value('يمني'),
          checkinDate: Value(_key(-(nights - 1))),
          status: Value(status),
          discount: Value(discount),
          discountType: Value(discountType),
          calculatedNights: Value(nights),
          expectedNights: Value(nights),
          createdAt: Value(now),
          updatedAt: Value(now),
          lastModified: Value(now),
        ),
      );
  final booking = await (db.select(
    db.bookings,
  )..where((b) => b.localUuid.equals(uuid))).getSingle();
  if (withNights) {
    for (var i = 0; i < nights; i++) {
      final day = _day(-(nights - 1) + i);
      await db
          .into(db.bookingNights)
          .insert(
            BookingNightsCompanion(
              localUuid: Value(
                IdGen.bookingNightUuid(
                  bookingUuid: uuid,
                  hotelDayKey: GuestSettlementEngine.formatDay(day),
                ),
              ),
              bookingLocalId: Value(booking.id),
              bookingUuidCache: Value(uuid),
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
  }
  return booking;
}

Future<void> _pay(AppDatabase db, Booking booking, int amount) async {
  final now = Time.nowEpoch();
  await db
      .into(db.payments)
      .insert(
        PaymentsCompanion(
          localUuid: Value(IdGen.uuid()),
          bookingLocalId: Value(booking.id),
          bookingUuidCache: Value(booking.localUuid),
          roomNumber: Value(booking.roomNumber),
          amount: Value(amount.toDouble()),
          paymentDate: Value('${_key(-1)}T15:00:00'),
          paymentMethod: const Value('cash'),
          revenueType: const Value('room'),
          createdAt: Value(now),
          updatedAt: Value(now),
          lastModified: Value(now),
        ),
      );
}

BookingPriceAdjustment _adj({
  required String uuid,
  required int amount,
  required int type,
  required DateTime from,
  DateTime? to,
  String mode = 'per_night',
  String? reason,
}) {
  return BookingPriceAdjustment(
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
    bookingLocalUuid: 'booking',
    roomNumber: '201',
    amount: amount.toDouble(),
    effectiveHotelDay: GuestSettlementEngine.formatDay(from),
    endHotelDay: to == null ? null : GuestSettlementEngine.formatDay(to),
    isActive: true,
    reason: reason,
    bookingUuid: 'booking',
    adjustmentType: type,
    adjustmentMode: mode,
    appliedAt: 1,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late GuestPriceAdjustmentService service;

  setUp(() async {
    _managerSession();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    service = GuestPriceAdjustmentService(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('رسالة أساس ماضٍ مجهول', () {
    test('عدد ونطاق وإجراء ولا رجعي ولا سعر اليوم', () {
      final message = GuestSettlementEngine.unknownBaseMessage([
        _day(-5),
        _day(-3),
        _day(-4),
        _day(-3),
      ]);
      expect(message, contains('3 ليالٍ ماضية من ${_key(-5)} إلى ${_key(-3)}'));
      expect(message, contains('أكمل السحب/المزامنة'));
      expect(message, contains('لن يُغيَّر مستحق تلك الليالي بأثر رجعي'));
      expect(message, contains('لن تُسعَّر بسعر الغرفة الحالي'));
      expect(
        GuestSettlementEngine.unknownBaseMessage([_day(-2)]),
        contains('ليلة ${_key(-2)}'),
      );
      expect(GuestSettlementEngine.unknownBaseMessage(const []), isEmpty);
    });

    test('unknownPastDays يستبعد اليوم الحالي والمخزن', () {
      final days = GuestSettlementEngine.unknownPastDays(
        checkinDay: _day(-4),
        horizonDay: _day(0),
        storedDays: [_day(-3)],
        todayHotelDay: _day(0),
      );
      expect(days, [_day(-4), _day(-2), _day(-1)]);
    });
  });

  group('حالات الخطة 15 (المحرك)', () {
    List<SettlementNightInput> scenarioNights() => [
      for (var i = 0; i < 130; i++)
        SettlementNightInput(
          day: DateTime.utc(2026, 1, 1).add(Duration(days: i)),
          roomNumber: '201',
          baseRate: 15000,
        ),
    ];

    test('1-4: سيناريو شهر 1-5 بالأرقام الثلاثة', () {
      final increase = _adj(
        uuid: 'inc',
        amount: 2000,
        type: 1,
        from: DateTime.utc(2026, 2, 1),
        to: DateTime.utc(2026, 4, 30),
      );
      final stop = GuestSettlementEngine.settle(
        nights: scenarioNights(),
        adjustments: [increase],
      );
      expect(stop.totalDue, 2128000);
      // شهر 1 لم يتغير بالزيادة (حالة 1)
      expect(stop.periods.first.due, 465000);

      final below = GuestSettlementEngine.settle(
        nights: scenarioNights(),
        adjustments: [
          increase,
          _adj(
            uuid: 'below',
            amount: 2000,
            type: 0,
            from: DateTime.utc(2026, 5, 1),
            reason: 'تخفيض',
          ),
        ],
      );
      expect(below.totalDue, 2108000);

      final lump = GuestSettlementEngine.settle(
        nights: scenarioNights(),
        adjustments: [
          increase,
          _adj(
            uuid: 'lump',
            amount: 2000,
            type: 0,
            mode: 'total',
            from: DateTime.utc(2026, 5, 1),
            to: DateTime.utc(2026, 5, 10),
            reason: 'مقطوع',
          ),
        ],
      );
      expect(lump.totalDue, 2126000);
    });

    test('5: معاينة رجعية تعرض فرق أشهر 2-4', () {
      final increase = _adj(
        uuid: 'inc',
        amount: 2000,
        type: 1,
        from: DateTime.utc(2026, 2, 1),
      );
      final preview = GuestSettlementEngine.preview(
        nights: scenarioNights(),
        beforeAdjustments: [increase],
        afterAdjustments: const [],
        todayHotelDay: DateTime.utc(2026, 5, 10),
      );
      expect(preview.isRetroactive, isTrue);
      expect(preview.dueDifference, -99 * 2000);
      expect(preview.affectedNights, 99);
    });

    test('6: نقل استمرار/إيقاف ومتكرر بلا إعادة تسعير الماضي', () {
      final increase = _adj(
        uuid: 'inc',
        amount: 2000,
        type: 1,
        from: DateTime.utc(2026, 1, 1),
      );
      var counter = 0;
      final continued = GuestSettlementEngine.transferPlan(
        adjustments: [increase],
        transferDay: DateTime.utc(2026, 2, 1),
        decision: TransferDecision.continueAdjustments,
        newRoomNumber: '202',
        appliedBy: 'المدير',
        newUuid: () => 'new-${counter++}',
      );
      expect(
        continued.whereType<TransferClose>().single.closed.endHotelDay,
        '2026-01-31',
      );
      expect(
        continued.whereType<TransferOpen>().single.opened.roomNumber,
        '202',
      );
      final stopped = GuestSettlementEngine.transferPlan(
        adjustments: [increase],
        transferDay: DateTime.utc(2026, 2, 1),
        decision: TransferDecision.stopAdjustments,
        newRoomNumber: '202',
        appliedBy: 'المدير',
        newUuid: () => 'new-${counter++}',
      );
      expect(stopped.whereType<TransferOpen>(), isEmpty);
      // نقل متكرر من الفترة المفتوحة
      final opened = continued.whereType<TransferOpen>().single.opened;
      final again = GuestSettlementEngine.transferPlan(
        adjustments: [opened],
        transferDay: DateTime.utc(2026, 3, 1),
        decision: TransferDecision.continueAdjustments,
        newRoomNumber: '203',
        appliedBy: 'المدير',
        newUuid: () => 'new-${counter++}',
      );
      expect(again.whereType<TransferOpen>().single.opened.roomNumber, '203');
      expect(again.whereType<TransferClose>().single.closed.roomNumber, '202');
    });

    test('8+11+13: دفع مسبق دائن، total كبير لا يضيع، إرثي+مؤرخ صريح', () {
      final nights = [
        for (var i = 0; i < 10; i++)
          SettlementNightInput(
            day: DateTime.utc(2026, 1, 1).add(Duration(days: i)),
            roomNumber: '201',
            baseRate: 15000,
          ),
      ];
      final credit = GuestSettlementEngine.settle(
        nights: nights,
        adjustments: [
          _adj(
            uuid: 'disc',
            amount: 2000,
            type: 0,
            from: DateTime.utc(2026, 1, 1),
            reason: 'تخفيض',
          ),
        ],
        paid: 170000,
        futureBaseRate: 13000,
        futureStartDay: DateTime.utc(2026, 1, 11),
      );
      expect(credit.totalDue, 130000);
      expect(credit.credit, 40000);
      expect(credit.coveredFutureNights, 3);

      final total = GuestSettlementEngine.settle(
        nights: nights,
        adjustments: [
          _adj(
            uuid: 'big-total',
            amount: 100000,
            type: 0,
            mode: 'total',
            from: DateTime.utc(2026, 1, 1),
            to: DateTime.utc(2026, 1, 10),
            reason: 'مقطوع',
          ),
        ],
      );
      expect(total.totalDue, 50000);

      final legacyPlus = GuestSettlementEngine.settle(
        nights: nights,
        adjustments: [
          _adj(
            uuid: 'dated',
            amount: 1000,
            type: 0,
            from: DateTime.utc(2026, 1, 1),
            reason: 'مؤرخ',
          ),
        ],
        legacy: const LegacyDiscount(amount: 500),
      );
      expect(legacyPlus.periods.single.discountPerNight, 1500);
      expect(legacyPlus.totalDue, 135000);
    });

    test('14: حد 14:01 Asia/Aden لليوم الفندقي', () {
      // 11:00 UTC = 14:00 عدن (قبل الحد)؛ 11:01 UTC = 14:01.
      final before = HotelTimeEngine.getHotelDayKey(
        dateTime: DateTime.utc(2026, 12, 26, 11, 0),
      );
      final at = HotelTimeEngine.getHotelDayKey(
        dateTime: DateTime.utc(2026, 12, 26, 11, 1),
      );
      expect(before, '2026-12-25');
      expect(at, '2026-12-26');
    });
  });

  group('تدقيق ونطاق غرفة ودين وتذكير', () {
    test('تدقيق إضافة: exists:false وفترة ومقطع وسبب ومنفذ وفرق', () async {
      final booking = await _seed(db);
      await service.add(
        bookingId: booking.id,
        draft: PriceAdjustmentDraft(
          amount: 1000,
          type: 1,
          mode: 'per_night',
          fromDay: _day(0),
          reason: 'زيادة موسم',
          roomNumber: '201',
        ),
        appliedBy: 'المدير',
      );
      final audit = (await db.select(db.auditLogs).get()).single;
      final previous = jsonDecode(audit.previousState!) as Map;
      final state = jsonDecode(audit.newState!) as Map;
      expect(previous['exists'], isFalse);
      expect(state['segment_room_number'], '201');
      expect(state['period_from_hotel_day'], _key(0));
      expect(state['period_to_hotel_day'], isNull);
      expect(state['reason'], 'زيادة موسم');
      expect(state['performed_by'], 'المدير');
      expect(state['due_difference'], 1000);
      expect(audit.amountImpact, 1000);
    });

    test('نطاق غرفة في تغيير من تاريخ يصل الخدمة والتدقيق', () async {
      final booking = await _seed(db);
      final adj = await service.add(
        bookingId: booking.id,
        draft: PriceAdjustmentDraft(
          amount: 1000,
          type: 1,
          mode: 'per_night',
          fromDay: _day(-5),
          reason: 'زيادة',
        ),
        appliedBy: 'المدير',
      );
      await service.changeFrom(
        adjustmentUuid: adj.localUuid,
        changeDay: _day(0),
        draft: PriceAdjustmentDraft(
          amount: 1500,
          type: 1,
          mode: 'per_night',
          fromDay: _day(0),
          reason: 'تغيير',
          roomNumber: '305',
        ),
        appliedBy: 'المدير',
      );
      final active = await service.activeAdjustments(booking.id);
      expect(
        active.any((a) => a.roomNumber == '305' && a.amount == 1500),
        isTrue,
      );
      final audits = await db.select(db.auditLogs).get();
      final change = audits.last;
      final state = jsonDecode(change.newState!) as Map;
      expect(state['segment_room_number'], '305');
    });

    test('تدقيق نقل بمقطعي الغرفتين وreason null وUUIDs ومنفذ وفرق', () async {
      final booking = await _seed(db);
      await _seedRoomOnly(db, '202', 20000);
      await service.add(
        bookingId: booking.id,
        draft: PriceAdjustmentDraft(
          amount: 2000,
          type: 1,
          mode: 'per_night',
          fromDay: _day(-5),
          reason: 'زيادة',
        ),
        appliedBy: 'المدير',
      );
      await BookingsRepository(db).update(
        booking.id,
        roomNumber: '202',
        transferDecision: TransferDecision.continueAdjustments,
        actorName: 'المدير',
      );
      final audits = await db.select(db.auditLogs).get();
      final transfer = audits
          .where((a) => a.operationType == 'room_transfer')
          .single;
      final previous = jsonDecode(transfer.previousState!) as Map;
      final state = jsonDecode(transfer.newState!) as Map;
      expect(previous['segment_room_number'], '201');
      expect(previous['segment_to_hotel_day'], _key(-1));
      expect(state['segment_room_number'], '202');
      expect(state['segment_from_hotel_day'], _key(0));
      expect(state.containsKey('reason'), isTrue);
      expect(state['reason'], isNull);
      expect(state['performed_by'], 'المدير');
      expect((state['affected_adjustment_uuids'] as List).length, 2);
      expect(state['due_difference'], isA<int>());
    });

    test('دين من متبقٍ: فرق فقط ومنع تكرار', () async {
      final booking = await _seed(db);
      final repo = DebtsRepository(db);
      Future<({int createdAmount, int alreadyCoveredAmount})> convert(
        int remaining,
      ) => repo.insertFromRemaining(
        bookingLocalId: booking.id,
        bookingUuid: booking.localUuid,
        guestName: booking.guestName,
        checkinDate: booking.checkinDate,
        checkoutDate: _key(0),
        dateRecorded: _key(0),
        debtReason: 'مبلغ متبقي من إقامة - غرفة 201',
        bookingRemaining: remaining,
        paymentDate: _key(0),
      );
      final first = await convert(50000);
      expect(first.createdAmount, 50000);
      final again = await convert(50000);
      expect(again.createdAmount, 0);
      expect(again.alreadyCoveredAmount, 50000);
      final grown = await convert(65000);
      expect(grown.createdAmount, 15000);
      expect((await db.select(db.debts).get()).length, 2);
    });

    test('تذكير آخر اختيار نقل فقط', () async {
      expect(await TransferDecisionReminderStore.loadLastDecision(), isNull);
      await TransferDecisionReminderStore.remember(
        TransferDecision.stopAdjustments,
      );
      expect(
        await TransferDecisionReminderStore.loadLastDecision(),
        TransferDecision.stopAdjustments,
      );
    });

    test('15: عرض بلا صلاحية لا يعدّل، والمدير كامل', () async {
      final booking = await _seed(db);
      SharedPreferences.setMockInitialValues({
        'current_user': jsonEncode({
          'username': 'viewer',
          'name': 'مشرف',
          'user_type': 'supervisor',
          'permissions': ['payments.view'],
        }),
      });
      await expectLater(
        service.add(
          bookingId: booking.id,
          draft: PriceAdjustmentDraft(
            amount: 1000,
            type: 1,
            mode: 'per_night',
            fromDay: _day(0),
            reason: 'زيادة',
          ),
          appliedBy: 'مشرف',
        ),
        throwsA(anything),
      );
      _managerSession();
      final created = await service.add(
        bookingId: booking.id,
        draft: PriceAdjustmentDraft(
          amount: 1000,
          type: 1,
          mode: 'per_night',
          fromDay: _day(0),
          reason: 'زيادة',
        ),
        appliedBy: 'المدير',
      );
      expect(created.amount, 1000);
    });

    test('12: مكتمل عادي مرفوض وتصحيح مدير منفصل يعمل', () async {
      final booking = await _seed(db, status: 'مكتمل');
      final adj = await _insertAdjustmentRow(db, booking);
      await expectLater(
        service.add(
          bookingId: booking.id,
          draft: PriceAdjustmentDraft(
            amount: 500,
            type: 1,
            mode: 'per_night',
            fromDay: _day(0),
            reason: 'زيادة',
          ),
          appliedBy: 'المدير',
        ),
        throwsA(isA<StateError>()),
      );
      await service.correctInPlace(
        adjustmentUuid: adj.localUuid,
        draft: PriceAdjustmentDraft(
          amount: 2500,
          type: 1,
          mode: 'per_night',
          fromDay: _day(-9),
          reason: 'تصحيح خطأ إدخال',
        ),
        appliedBy: 'المدير',
      );
      final active = await service.activeAdjustments(booking.id);
      expect(active.single.amount, 2500);
    });
  });

  group('تساوي الأسطح وأداء التقارير', () {
    test('نفس fixture: إدارة/محرك/تقارير-PDF-Telegram/مغادرة', () async {
      final booking = await _seed(db, discount: 500);
      await service.add(
        bookingId: booking.id,
        draft: PriceAdjustmentDraft(
          amount: 2000,
          type: 1,
          mode: 'per_night',
          fromDay: _day(-9),
          reason: 'زيادة',
        ),
        appliedBy: 'المدير',
        legacyAcknowledged: true,
      );
      await _pay(db, booking, 100000);
      final fresh = await (db.select(
        db.bookings,
      )..where((b) => b.id.equals(booking.id))).getSingle();

      final settlement = await service.currentSettlement(booking.id);
      // 10 × (15000+2000-500) = 165000، مدفوع 100000
      expect(settlement.totalDue, 165000);
      expect(settlement.remaining, 65000);
      expect(settlement.credit, 0);

      final calc = EnhancedBookingCalculationService(db);
      final summary = (await calc.calculateForBooking(fresh)).financialSummary;
      expect(summary.totalDue, settlement.totalDue);
      expect(summary.totalPaid, settlement.paid);
      expect(summary.remainingBalance, settlement.remaining);

      // مسار التقارير/PDF/Telegram: إعادة حساب مجمعة
      final recomputed = (await calc.withRecomputedBalances([fresh])).single;
      expect(recomputed.totalDueCached, settlement.totalDue.toDouble());
      expect(recomputed.totalPaidCached, settlement.paid.toDouble());
      expect(
        recomputed.remainingBalanceCached,
        settlement.remaining.toDouble(),
      );

      // احتياطي المغادرة بنفس التعديلات والإرثي
      final adjustments = await service.activeAdjustments(booking.id);
      final fallback = checkoutFallbackNightTotal(
        booking: fresh,
        checkin: DateTime.parse('${_key(-9)}T15:00:00'),
        actualNights: 10,
        roomPrice: 15000,
        priceAdjustments: adjustments,
        legacyPerNightDiscount: 500,
        discountedNights: 10,
      );
      expect(fallback, settlement.totalDue.toDouble());
    });

    test('تجميع مسبق يكافئ المفرد على حجم، بقياس فعلي', () async {
      final bookings = <Booking>[];
      for (var i = 0; i < 40; i++) {
        final booking = await _seed(
          db,
          roomNumber: '${300 + i}',
          roomPrice: 10000 + i * 100,
          nights: 20,
          discount: i.isEven ? 300 : 0,
        );
        if (i % 3 == 0) {
          await _insertAdjustmentRow(db, booking, amount: 700);
        }
        await _pay(db, booking, 50000 + i * 1000);
        bookings.add(booking);
      }
      final calc = EnhancedBookingCalculationService(db);
      final moment = DateTime.now();
      final batchWatch = Stopwatch()..start();
      final batched = await calc.withRecomputedBalances(
        bookings,
        now: moment,
      );
      batchWatch.stop();
      final singleWatch = Stopwatch()..start();
      for (var i = 0; i < bookings.length; i++) {
        final single = (await calc.calculateForBooking(
          bookings[i],
          now: moment,
        )).financialSummary;
        expect(batched[i].totalDueCached, single.totalDue.toDouble());
        expect(batched[i].totalPaidCached, single.totalPaid.toDouble());
        expect(
          batched[i].remainingBalanceCached,
          single.remainingBalance.toDouble(),
        );
      }
      singleWatch.stop();
      // ignore: avoid_print
      print(
        'PERF reports batch=${batchWatch.elapsedMilliseconds}ms '
        'single=${singleWatch.elapsedMilliseconds}ms bookings=40',
      );
    });

    test('محرك فترات: تكافؤ مع الحصة المفردة وقياس حجم', () {
      final nights = [
        for (var i = 0; i < 730; i++)
          SettlementNightInput(
            day: DateTime.utc(2025, 1, 1).add(Duration(days: i)),
            roomNumber: '201',
            baseRate: 15000,
          ),
      ];
      final adjustments = [
        for (var i = 0; i < 12; i++)
          _adj(
            uuid: 'adj-$i',
            amount: 100 + i * 50,
            type: i.isEven ? 1 : 0,
            mode: i % 4 == 0 ? 'total' : 'per_night',
            from: DateTime.utc(2025, 1, 1).add(Duration(days: i * 30)),
            to: i % 4 == 0
                ? DateTime.utc(2025, 1, 1).add(Duration(days: i * 30 + 60))
                : null,
            reason: 'تعديل $i [جمع-مقر]',
          ),
      ];
      final watch = Stopwatch()..start();
      late GuestSettlement settlement;
      for (var run = 0; run < 20; run++) {
        settlement = GuestSettlementEngine.settle(
          nights: nights,
          adjustments: adjustments,
          paid: 1000000,
          futureBaseRate: 15000,
          futureStartDay: DateTime.utc(2027, 1, 1),
        );
      }
      watch.stop();
      var naiveDue = 0;
      for (final night in nights) {
        var net = night.baseRate;
        for (final adj in adjustments) {
          net += GuestSettlementEngine.effectiveShareForDay(
            adj,
            night.day,
            adjustments,
          );
        }
        naiveDue += net > 0 ? net : 0;
      }
      expect(settlement.grossDue, naiveDue);
      // ignore: avoid_print
      print(
        'PERF engine 20x(730 nights,12 adj)='
        '${watch.elapsedMilliseconds}ms',
      );
    });
  });

  group('جهازان أوفلاين عقدياً', () {
    test('زيادة+نقل باستمرار: outbox بترتيبه إلى مستقبل ثانٍ', () async {
      final bookingUuid = IdGen.uuid();
      final bookingA = await _seed(db, bookingUuid: bookingUuid);
      await _seedRoomOnly(db, '202', 20000);
      await _pay(db, bookingA, 100000);

      // جهاز B بنفس الحالة قبل المزامنة (نفس UUIDs الليالي الحتمية)
      final dbB = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(dbB.close);
      final bookingB = await _seed(dbB, bookingUuid: bookingUuid);
      await _seedRoomOnly(dbB, '202', 20000);
      await _pay(dbB, bookingB, 100000);

      // أوفلاين على A: زيادة ثم نقل باستمرار
      await service.negotiate(
        bookingId: bookingA.id,
        increasePerNight: 2000,
        fromDay: _day(-5),
        reason: 'تفاوض متفق عليه',
        appliedBy: 'المدير',
      );
      await BookingsRepository(db).update(
        bookingA.id,
        roomNumber: '202',
        transferDecision: TransferDecision.continueAdjustments,
        actorName: 'المدير',
      );
      final settlementA = await service.currentSettlement(bookingA.id);

      final outbox = await (db.select(
        db.outbox,
      )..orderBy([(o) => OrderingTerm.asc(o.id)])).get();
      expect(outbox, isNotEmpty);
      final records = <({String entity, Map<String, dynamic> record})>[];
      for (final row in outbox) {
        final payload = jsonDecode(row.payload) as Map<String, dynamic>;
        records.add((
          entity: row.entity,
          record: _wireRecord(payload),
        ));
      }
      final managerB = CloudflareSyncManager();
      await managerB.initialize(database: dbB);
      await managerB.applyPulledRecords(records);

      final serviceB = GuestPriceAdjustmentService(dbB);
      final settlementB = await serviceB.currentSettlement(bookingB.id);
      expect(settlementB.totalDue, settlementA.totalDue);
      expect(settlementB.remaining, settlementA.remaining);
      expect(settlementB.credit, settlementA.credit);
      expect(
        settlementB.periods.map((p) => (p.roomNumber, p.due)).toList(),
        settlementA.periods.map((p) => (p.roomNumber, p.due)).toList(),
      );
      final bookingBAfter = await (dbB.select(
        dbB.bookings,
      )..where((b) => b.id.equals(bookingB.id))).getSingle();
      expect(bookingBAfter.roomNumber, '202');
    });
  });

  group('Widget شاشة الدفع', () {
    testWidgets('عرض هاتف ضيق وداكن وتكبير خط بلا فيض وخط 0.9', (
      tester,
    ) async {
      await initializeDateFormatting();
      final booking = await _seed(db, nights: 5);
      await _pay(db, booking, 30000);
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWithValue(db)],
          child: MaterialApp(
            theme: ThemeData.dark(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.6)),
              child: child!,
            ),
            home: BookingPaymentScreen(booking: booking),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('معالجة المدفوعات'), findsWidgets);
      expect(tester.takeException(), isNull);
      // خط معالجة المدفوعات غير مكبر: مقياس الشاشة 0.9 فوق
      // تكبير النظام 1.6 = 1.44 لا 1.6.
      final titleContext = tester.element(find.text('معالجة المدفوعات').first);
      final scaler = MediaQuery.textScalerOf(titleContext);
      // 0.9 فوق مقياس النظام 1.6: أصغر من 16 قطعاً (لا تكبير)
      expect(scaler.scale(10), lessThan(16));
      expect(scaler.scale(10), greaterThan(10));
      await tester.pumpWidget(const SizedBox.shrink());
      HotelDayTicker.instance.dispose();
      await tester.pump(const Duration(milliseconds: 100));
    });
  });
}

Future<void> _seedRoomOnly(AppDatabase db, String number, int price) async {
  final now = Time.nowEpoch();
  await db
      .into(db.rooms)
      .insert(
        RoomsCompanion(
          localUuid: Value(IdGen.uuid()),
          roomNumber: Value(number),
          type: const Value('standard'),
          price: Value(price.toDouble()),
          status: const Value('vacant'),
          createdAt: Value(now),
          updatedAt: Value(now),
          lastModified: Value(now),
        ),
      );
}

Future<BookingPriceAdjustment> _insertAdjustmentRow(
  AppDatabase db,
  Booking booking, {
  int amount = 2000,
}) async {
  final now = Time.nowEpoch();
  final uuid = IdGen.uuid();
  await db
      .into(db.bookingPriceAdjustments)
      .insert(
        BookingPriceAdjustmentsCompanion(
          localUuid: Value(uuid),
          bookingLocalId: Value(booking.id),
          bookingLocalUuid: Value(booking.localUuid),
          bookingUuid: Value(booking.localUuid),
          roomNumber: Value(booking.roomNumber),
          amount: Value(amount.toDouble()),
          effectiveHotelDay: Value(_key(-9)),
          isActive: const Value(true),
          reason: const Value('زيادة قائمة'),
          adjustmentType: const Value(1),
          adjustmentMode: const Value('per_night'),
          appliedAt: Value(now),
          createdAt: Value(now),
          updatedAt: Value(now),
          lastModified: Value(now),
        ),
      );
  return (db.select(
    db.bookingPriceAdjustments,
  )..where((a) => a.localUuid.equals(uuid))).getSingle();
}

/// حمولة outbox (camelCase) إلى سجل سحب (snake_case) كما يصل
/// الجهاز الثاني من الخادم — مفاتيح داخلية تُحذف.
Map<String, dynamic> _wireRecord(Map<String, dynamic> payload) {
  final result = <String, dynamic>{};
  for (final entry in payload.entries) {
    final key = entry.key;
    if (key.startsWith('_') || key.contains('uploadBookingTotals')) continue;
    final snake = key.replaceAllMapped(
      RegExp(r'([a-z0-9])([A-Z])'),
      (m) => '${m.group(1)}_${m.group(2)!.toLowerCase()}',
    );
    var value = entry.value;
    if (value is bool) value = value ? 1 : 0;
    result[snake] = value;
  }
  return result;
}
