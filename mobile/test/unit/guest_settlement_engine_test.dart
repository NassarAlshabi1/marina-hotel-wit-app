// اختبارات محرك تسوية الضيف النقي — سيناريو خطة الزيادة/التخفيض/
// النقل (مراحل 0–4) بأرقامها: دخول 2026-01-01 بسعر 15,000 وزيادة
// 2,000 من 2026-02-01 وتسوية بعد 10 ليالٍ من شهر 5 (130 ليلة).
import 'package:flutter_test/flutter_test.dart';
import 'package:marina_hotel_mobile/services/guest_settlement_engine.dart';
import 'package:marina_hotel_mobile/services/local_db.dart';

DateTime day(String key) => GuestSettlementEngine.parseDay(key)!;

BookingPriceAdjustment adj({
  required String uuid,
  required int amount,
  required int type,
  required String from,
  String mode = 'per_night',
  String? to,
  String room = '101',
  String? reason = 'سبب موثق',
  bool isActive = true,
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
  roomNumber: room,
  amount: amount.toDouble(),
  effectiveHotelDay: from,
  endHotelDay: to,
  isActive: isActive,
  reason: reason,
  bookingUuid: 'booking-uuid',
  adjustmentType: type,
  adjustmentMode: mode,
);

/// 130 ليلة: 2026-01-01 .. 2026-05-10 بسعر أساسي 15,000.
List<SettlementNightInput> scenarioNights({int base = 15000}) {
  final start = day('2026-01-01');
  return [
    for (var i = 0; i < 130; i++)
      SettlementNightInput(
        day: start.add(Duration(days: i)),
        roomNumber: '101',
        baseRate: base,
      ),
  ];
}

void main() {
  final increase = adj(
    uuid: 'inc',
    amount: 2000,
    type: 1,
    from: '2026-02-01',
  );

  group('سيناريو الخطة شهر 1–5', () {
    test('1: زيادة 2,000 من شهر 2 لا تغير شهر 1', () {
      final s = GuestSettlementEngine.settle(
        nights: scenarioNights(),
        adjustments: [increase],
      );
      expect(s.periods.first.nights, 31);
      expect(s.periods.first.netPerNight, 15000);
      expect(s.periods.first.due, 465000);
      expect(s.periods[1].netPerNight, 17000);
    });

    test('2: إيقاف الزيادة في شهر 5 = 2,128,000', () {
      final stopped = GuestSettlementEngine.stopFrom(
        increase,
        day('2026-05-01'),
      )!;
      expect(stopped.endHotelDay, '2026-04-30');
      final s = GuestSettlementEngine.settle(
        nights: scenarioNights(),
        adjustments: [stopped],
      );
      expect(s.nightsCount, 130);
      expect(s.totalDue, 2128000);
      expect(
        s.periods.map((p) => p.due),
        [465000, 1513000, 150000],
      );
    });

    test('3: تخفيض تحت الأساس إلى 13,000 = 2,108,000', () {
      final stopped = GuestSettlementEngine.stopFrom(
        increase,
        day('2026-05-01'),
      )!;
      final below = adj(
        uuid: 'below',
        amount: 2000,
        type: 0,
        from: '2026-05-01',
      );
      final s = GuestSettlementEngine.settle(
        nights: scenarioNights(),
        adjustments: [stopped, below],
      );
      expect(s.periods.last.netPerNight, 13000);
      expect(s.totalDue, 2108000);
    });

    test('4: خصم مقطوع 2,000 بفترة = 2,126,000', () {
      final stopped = GuestSettlementEngine.stopFrom(
        increase,
        day('2026-05-01'),
      )!;
      final lump = adj(
        uuid: 'lump',
        amount: 2000,
        type: 0,
        mode: 'total',
        from: '2026-05-01',
        to: '2026-05-10',
      );
      final s = GuestSettlementEngine.settle(
        nights: scenarioNights(),
        adjustments: [stopped, lump],
      );
      expect(s.totalDue, 2126000);
    });

    test('تفسيرات التخفيض الثلاثة: الافتراضي عودة 17,000 إلى 15,000', () {
      final options = GuestSettlementEngine.reductionOptions(
        currentNet: 17000,
        baseNet: 15000,
        amount: 2000,
      );
      expect(options.first.meaning, ReductionMeaning.stopIncreaseToBase);
      expect(options.first.resultingNetPerNight, 15000);
      expect(options[1].resultingNetPerNight, 13000);
      expect(options[2].meaning, ReductionMeaning.lumpSum);
    });

    test('5: معاينة إلغاء رجعي تعرض فرق أشهر 2–4 ولياليه المتأثرة', () {
      final preview = GuestSettlementEngine.preview(
        nights: scenarioNights(),
        beforeAdjustments: [increase],
        afterAdjustments: const [],
        todayHotelDay: day('2026-05-10'),
      );
      // الزيادة سارية 99 ليلة (89 + 10) × 2,000.
      expect(preview.affectedNights, 99);
      expect(preview.dueDifference, -198000);
      expect(preview.isRetroactive, isTrue);
    });

    test('معاينة تغيير مستقبلي ليست رجعية ولا تمس الماضي', () {
      final stopped = GuestSettlementEngine.stopFrom(
        increase,
        day('2026-05-01'),
      )!;
      final preview = GuestSettlementEngine.preview(
        nights: scenarioNights(),
        beforeAdjustments: [increase],
        afterAdjustments: [stopped],
        todayHotelDay: day('2026-05-01'),
      );
      expect(preview.affectedNights, 10);
      expect(preview.dueDifference, -20000);
      expect(preview.isRetroactive, isFalse);
    });
  });

  group('نقل الغرفة بالمقاطع', () {
    List<SettlementNightInput> transferNights() {
      final start = day('2026-01-01');
      return [
        for (var i = 0; i < 20; i++)
          SettlementNightInput(
            day: start.add(Duration(days: i)),
            roomNumber: i < 10 ? '101' : '202',
            baseRate: i < 10 ? 15000 : 20000,
          ),
      ];
    }

    final inc = adj(uuid: 'inc', amount: 2000, type: 1, from: '2026-01-01');

    test('6أ: استمرار الزيادة بعد النقل = 22,000 والماضي 17,000', () {
      final actions = GuestSettlementEngine.transferPlan(
        adjustments: [inc],
        transferDay: day('2026-01-11'),
        decision: TransferDecision.continueAdjustments,
        newRoomNumber: '202',
        appliedBy: 'manager',
        newUuid: () => 'inc-202',
      );
      expect(actions, hasLength(2));
      final closed = (actions[0] as TransferClose).closed;
      final opened = (actions[1] as TransferOpen).opened;
      expect(closed.endHotelDay, '2026-01-10');
      expect(closed.roomNumber, '101');
      expect(opened.effectiveHotelDay, '2026-01-11');
      expect(opened.roomNumber, '202');
      expect(opened.localUuid, 'inc-202');
      final s = GuestSettlementEngine.settle(
        nights: transferNights(),
        adjustments: [closed, opened],
      );
      expect(s.periods.map((p) => p.netPerNight), [17000, 22000]);
      expect(s.totalDue, 10 * 17000 + 10 * 22000);
    });

    test('6ب: إيقاف عند النقل = 20,000 نظيفة والماضي لا يتغير', () {
      final actions = GuestSettlementEngine.transferPlan(
        adjustments: [inc],
        transferDay: day('2026-01-11'),
        decision: TransferDecision.stopAdjustments,
        newRoomNumber: '202',
        appliedBy: 'manager',
        newUuid: () => 'unused',
      );
      expect(actions, hasLength(1));
      final closed = (actions.single as TransferClose).closed;
      final s = GuestSettlementEngine.settle(
        nights: transferNights(),
        adjustments: [closed],
      );
      expect(s.periods.map((p) => p.netPerNight), [17000, 20000]);
    });

    test('6ج: نقل متكرر وتعديل قادم: إعادة نسبة أو تعطيل موثق', () {
      final future = adj(
        uuid: 'future',
        amount: 1000,
        type: 1,
        from: '2026-01-15',
      );
      final ended = adj(
        uuid: 'ended',
        amount: 500,
        type: 1,
        from: '2026-01-01',
        to: '2026-01-05',
      );
      expect(
        GuestSettlementEngine.transferNeedsDecision(
          [ended],
          day('2026-01-11'),
        ),
        isFalse,
      );
      expect(
        GuestSettlementEngine.transferNeedsDecision(
          [future],
          day('2026-01-11'),
        ),
        isTrue,
      );
      final cont = GuestSettlementEngine.transferPlan(
        adjustments: [future, ended],
        transferDay: day('2026-01-11'),
        decision: TransferDecision.continueAdjustments,
        newRoomNumber: '202',
        appliedBy: null,
        newUuid: () => 'x',
      );
      expect(cont.single, isA<TransferRetagRoom>());
      expect((cont.single as TransferRetagRoom).updated.roomNumber, '202');
      final stop = GuestSettlementEngine.transferPlan(
        adjustments: [future],
        transferDay: day('2026-01-11'),
        decision: TransferDecision.stopAdjustments,
        newRoomNumber: '202',
        appliedBy: null,
        newUuid: () => 'x',
      );
      expect(stop.single, isA<TransferDeactivate>());
    });
  });

  group('رصيد دائن وليالٍ مغطاة', () {
    test('8: دفع مسبق بسعر 17,000 ثم إيقاف يولّد رصيداً وتغطية', () {
      final stopped = GuestSettlementEngine.stopFrom(
        increase,
        day('2026-05-01'),
      )!;
      // دفع كامل بسعر الزيادة حتى نهاية الأفق: 465,000 + 99×17,000.
      final s = GuestSettlementEngine.settle(
        nights: scenarioNights(),
        adjustments: [stopped],
        paid: 465000 + 99 * 17000,
        futureBaseRate: 15000,
        futureStartDay: day('2026-05-11'),
      );
      expect(s.totalDue, 2128000);
      expect(s.remaining, 0);
      expect(s.credit, 20000);
      expect(s.coveredFutureNights, 1);
      expect(s.coverageEndDay, day('2026-05-11'));
    });

    test('تخصيص المدفوع للأقدم أولاً وبقاء المتبقي غير سالب', () {
      final s = GuestSettlementEngine.settle(
        nights: scenarioNights(),
        adjustments: [
          GuestSettlementEngine.stopFrom(increase, day('2026-05-01'))!,
        ],
        paid: 465000 + 100000,
      );
      expect(s.periods[0].paidAllocated, 465000);
      expect(s.periods[0].remaining, 0);
      expect(s.periods[1].paidAllocated, 100000);
      expect(s.remaining, 2128000 - 565000);
      expect(s.credit, 0);
    });
  });

  group('حراس المحرك', () {
    test('10: خصم يصفّر ليلة يظهر انتهاكاً قبل الحفظ', () {
      final s = GuestSettlementEngine.settle(
        nights: scenarioNights().take(5).toList(),
        adjustments: [
          adj(uuid: 'd', amount: 15000, type: 0, from: '2026-01-01'),
        ],
      );
      expect(s.freeNightViolations, hasLength(5));
      expect(s.totalDue, 0);
    });

    test('11: total أكبر من ليلة يوزع على فترته ولا يضيع منه جزء', () {
      final lump = adj(
        uuid: 'lump',
        amount: 20001,
        type: 0,
        mode: 'total',
        from: '2026-01-01',
        to: '2026-01-10',
      );
      var total = 0;
      for (var i = 0; i < 10; i++) {
        total += GuestSettlementEngine.shareForDay(
          lump,
          day('2026-01-01').add(Duration(days: i)),
        );
      }
      expect(total, -20001);
      // بلا نهاية: مرة واحدة في يوم السريان فقط.
      final open = adj(
        uuid: 'open',
        amount: 5000,
        type: 0,
        mode: 'total',
        from: '2026-01-03',
      );
      expect(
        GuestSettlementEngine.shareForDay(open, day('2026-01-03')),
        -5000,
      );
      expect(GuestSettlementEngine.shareForDay(open, day('2026-01-04')), 0);
    });

    test('13: خصم إرثي + تعديل مؤرخ يظهران مجموعين في الفترة', () {
      final s = GuestSettlementEngine.settle(
        nights: scenarioNights().take(10).toList(),
        adjustments: [
          adj(uuid: 'd', amount: 1000, type: 0, from: '2026-01-01'),
        ],
        legacy: const LegacyDiscount(amount: 2000),
      );
      expect(s.periods.single.discountPerNight, 3000);
      expect(s.periods.single.netPerNight, 12000);
      // سجل legacy_discount نفسه مستثنى من التعديلات (لا ازدواج).
      final s2 = GuestSettlementEngine.settle(
        nights: scenarioNights().take(10).toList(),
        adjustments: [
          adj(
            uuid: 'legacy',
            amount: 2000,
            type: 0,
            from: '2026-01-01',
            reason: 'legacy_discount',
          ),
        ],
        legacy: const LegacyDiscount(amount: 2000),
      );
      expect(s2.periods.single.discountPerNight, 2000);
    });

    test('خصم إرثي كلي لا يصنع ليالي مجانية ويوزع على الفترات', () {
      final s = GuestSettlementEngine.settle(
        nights: scenarioNights().take(10).toList(),
        adjustments: const [],
        legacy: const LegacyDiscount(amount: 999999, type: 'total'),
      );
      // أرضية ريال/ليلة: المستحق لا ينزل عن 10.
      expect(s.totalDue, 10);
      expect(s.periods.single.due, 10);
    });

    test('تداخل فترات من نفس النوع والنمط مرئي، والمختلف لا يتداخل', () {
      final a = adj(uuid: 'a', amount: 1000, type: 1, from: '2026-02-01');
      final b = adj(
        uuid: 'b',
        amount: 500,
        type: 1,
        from: '2026-03-01',
        to: '2026-03-31',
      );
      final c = adj(uuid: 'c', amount: 500, type: 0, from: '2026-03-01');
      final overlaps = GuestSettlementEngine.overlaps([a, b, c]);
      expect(overlaps, hasLength(1));
      expect(overlaps.single.fromDay, day('2026-03-01'));
      expect(overlaps.single.toDay, day('2026-03-31'));
    });

    test('إغلاق+فتح عند/قبل البداية أو بعد النهاية يعيد null', () {
      expect(
        GuestSettlementEngine.closeAndOpen(
          adjustment: increase,
          changeDay: day('2026-02-01'),
          newAmount: 3000,
          newType: 1,
          newMode: 'per_night',
          newReason: 'سبب',
          newUuid: 'new',
          roomNumber: '101',
          appliedBy: 'manager',
        ),
        isNull,
      );
      final (closed, opened) = GuestSettlementEngine.closeAndOpen(
        adjustment: increase,
        changeDay: day('2026-03-01'),
        newAmount: 3000,
        newType: 1,
        newMode: 'per_night',
        newReason: 'سبب',
        newUuid: 'new',
        roomNumber: '101',
        appliedBy: 'manager',
      )!;
      expect(closed.endHotelDay, '2026-02-28');
      expect(opened.effectiveHotelDay, '2026-03-01');
      expect(opened.amount, 3000);
      expect(opened.localUuid, 'new');
    });

    test('14: حدود اليوم الفندقي — parseDay صارم والأيام شاملة الطرفين', () {
      expect(GuestSettlementEngine.parseDay('2026-02-30'), isNull);
      expect(GuestSettlementEngine.parseDay('2026-2-1'), isNull);
      expect(day('2026-05-01T14:01:00'), day('2026-05-01'));
      expect(
        GuestSettlementEngine.coversDay(increase, day('2026-02-01')),
        isTrue,
      );
      expect(
        GuestSettlementEngine.coversDay(increase, day('2026-01-31')),
        isFalse,
      );
    });
  });
}
