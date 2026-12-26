import 'dart:async';
import 'dart:convert' show jsonEncode;

import 'package:drift/drift.dart';

import '../utils/booking_payment_matcher.dart';
import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/id.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import 'adapters/source.dart';
import 'booking_derived_fields_service.dart';
import 'daos/outbox_dao.dart';
import 'enhanced_booking_calculation_service.dart';
import 'guest_price_adjustment_service.dart';
import 'guest_settlement_engine.dart';
import 'local_db.dart';
import 'stay_balance_calculator.dart';
import 'sync/sync_closure_policy.dart' show uploadBookingTotalsKey;

enum AdjustmentType {
  discount(0),
  surcharge(1);

  const AdjustmentType(this.value);
  final int value;

  static AdjustmentType fromValue(int value) {
    return AdjustmentType.values.firstWhere(
      (e) => e.value == value,
      orElse: () => AdjustmentType.discount,
    );
  }
}

enum AdjustmentMode {
  perNight('per_night'),
  total('total');

  const AdjustmentMode(this.value);
  final String value;

  static AdjustmentMode fromValue(String? value) {
    return AdjustmentMode.values.firstWhere(
      (e) => e.value == value,
      orElse: () => AdjustmentMode.perNight,
    );
  }
}

class AdjustmentPreview {
  AdjustmentPreview({
    required this.originalTotal,
    required this.adjustedTotal,
    required this.difference,
    required this.nightsAffected,
    required this.nightlyBreakdown,
  });
  final double originalTotal;
  final double adjustedTotal;
  final double difference;
  final int nightsAffected;
  final List<NightBreakdown> nightlyBreakdown;
}

class NightBreakdown {
  NightBreakdown({
    required this.hotelDayKey,
    required this.baseRate,
    required this.adjustment,
    required this.finalRate,
    this.adjustmentUuid,
  });
  final String hotelDayKey;
  final double baseRate;
  final double adjustment;
  final double finalRate;
  final String? adjustmentUuid;
}

class LostRevenueReport {
  LostRevenueReport({
    required this.totalPotentialRevenue,
    required this.totalActualRevenue,
    required this.totalLostRevenue,
    required this.totalGainedRevenue,
    required this.bookingDetails,
  });
  final double totalPotentialRevenue;
  final double totalActualRevenue;
  final double totalLostRevenue;
  final double totalGainedRevenue;
  final List<BookingLostRevenue> bookingDetails;
}

class BookingLostRevenue {
  BookingLostRevenue({
    required this.bookingId,
    required this.guestName,
    required this.roomNumber,
    required this.potentialRevenue,
    required this.actualRevenue,
    required this.lostRevenue,
    required this.gainedRevenue,
    required this.adjustments,
  });
  final int bookingId;
  final String guestName;
  final String roomNumber;
  final double potentialRevenue;
  final double actualRevenue;
  final double lostRevenue;
  final double gainedRevenue;
  final List<AdjustmentSummary> adjustments;
}

class AdjustmentSummary {
  AdjustmentSummary({
    required this.uuid,
    required this.type,
    required this.amount,
    required this.effectiveHotelDay,
    required this.nightsAffected,
    required this.totalImpact,
    this.endHotelDay,
  });
  final String uuid;
  final AdjustmentType type;
  final double amount;
  final String effectiveHotelDay;
  final String? endHotelDay;
  final int nightsAffected;
  final double totalImpact;
}

class BookingPriceAdjustmentService {
  BookingPriceAdjustmentService(this.db, {this.derivedFieldsService});
  final AppDatabase db;
  final BookingDerivedFieldsService? derivedFieldsService;

  /// عتبة applied_at: فوق 2100 بالثواني = ميلي إرثي — نفس عقد
  /// Kotlin/الـWorker (`normalizeAppliedAtSeconds`) حرفياً.
  static const int appliedAtMillisThreshold = 4102444800;

  /// applied_at بالثواني دائماً: قيمة ميلي من أي منادٍ/صف إرثي
  /// تُطبَّع عند القراءة والكتابة قبل الحفظ والرفع.
  static int? normalizeAppliedAtSeconds(int? value) {
    if (value == null) return null;
    return value > appliedAtMillisThreshold ? value ~/ 1000 : value;
  }

  BookingPriceAdjustment _normalizedAdjustment(BookingPriceAdjustment row) =>
      row.copyWith(
        appliedAt: Value(normalizeAppliedAtSeconds(row.appliedAt)),
      );

  /// لقطة صف كاملة لحمولة outbox مع appliedAt مطبَّعاً بالثواني
  /// والرابط المحمول bookingUuid مكتملاً من bookingLocalUuid.
  Map<String, dynamic> _adjustmentPayload(
    OutboxDao outboxDao,
    BookingPriceAdjustment row,
  ) {
    final normalized = _normalizedAdjustment(row);
    final payload = outboxDao.adapters.bookingPriceAdjustments.toJsonForSource(
      normalized,
      src: Source.appwrite,
    );
    payload['appliedAt'] = normalized.appliedAt;
    payload['bookingUuid'] ??= normalized.bookingLocalUuid;
    return payload;
  }

  /// لقطة ليلة كاملة مع علامة تعديل السعر التي تسمح لها بالسفر
  /// عند الدفع ولا تصل السلك (نظير Kotlin).
  Map<String, dynamic> _nightPayload(OutboxDao outboxDao, BookingNight row) {
    final payload = outboxDao.adapters.nights.toJsonForSource(
      row,
      src: Source.appwrite,
    );
    payload[uploadBookingTotalsKey] = 1;
    return payload;
  }

  Future<List<BookingNight>> _nightsForBooking(Booking booking) {
    return (db.select(db.bookingNights)..where(
          (n) =>
              n.bookingLocalId.equals(booking.id) |
              n.bookingUuidCache.isIn(
                BookingPaymentMatcher.uuidCandidates(booking.localUuid),
              ),
        ))
        .get();
  }

  /// معاينة نقية بلا كتابة من محرك التسوية الواحد: الأساس من
  /// تفكيك الليالي الكنّوني (لا السعر النهائي المخزّن)، وحصة
  /// التعديل المقترح من [GuestSettlementEngine.shareForDay] —
  /// total بفترة معلنة يوزع عليها كاملة ولا يضيع باقيه.
  Future<AdjustmentPreview> previewAdjustment({
    required int bookingId,
    required int amount,
    required AdjustmentType type,
    required String effectiveHotelDay,
    String? endHotelDay,
    AdjustmentMode mode = AdjustmentMode.perNight,
  }) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) {
      throw StateError('Booking not found: $bookingId');
    }
    validateAdjustmentInput(
      amount: amount,
      effectiveHotelDay: effectiveHotelDay,
      endHotelDay: endHotelDay,
    );
    final calc = EnhancedBookingCalculationService(db);
    final breakdown = await calc.buildNightlyBreakdown(booking);
    final inputs = await calc.settlementInputs(booking);
    final now = Time.nowEpoch();
    final proposed = BookingPriceAdjustment(
      localUuid: 'preview',
      createdAt: now,
      updatedAt: now,
      lastModified: now,
      createdAtEpoch: now,
      lastModifiedEpoch: now,
      version: 1,
      origin: 'local',
      vectorClock: '{}',
      deviceId: '',
      syncTimestamp: 0,
      id: 0,
      bookingLocalUuid: booking.localUuid,
      bookingLocalId: booking.id,
      roomNumber: booking.roomNumber,
      amount: amount.toDouble(),
      effectiveHotelDay: effectiveHotelDay,
      endHotelDay: endHotelDay,
      isActive: true,
      reason: 'معاينة',
      bookingUuid: booking.localUuid,
      adjustmentType: type.value,
      adjustmentMode: mode.value,
      appliedAt: now,
    );
    // الليالي المخزنة هي الأساس متى وُجدت؛ التفكيك المشتق
    // احتياطي بلا دفتر — تاريخ دخول بلا وقت لا يضيف ليلة سابقة.
    final nights = inputs.nights.isNotEmpty
        ? [
            for (final night in inputs.nights)
              SettlementNightInput(
                day: GuestSettlementEngine.parseDay(night.hotelDayKey)!,
                roomNumber: booking.roomNumber,
                baseRate: GuestSettlementEngine.wholeAmount(night.baseRate),
              ),
          ]
        : [
            for (final night in breakdown)
              SettlementNightInput(
                day: GuestSettlementEngine.parseDay(night.hotelDayKey)!,
                roomNumber: booking.roomNumber,
                baseRate: night.baseRate,
              ),
          ];
    final preview = GuestSettlementEngine.preview(
      nights: nights,
      beforeAdjustments: inputs.adjustments,
      afterAdjustments: [...inputs.adjustments, proposed],
      legacy: LegacyDiscount(
        amount: booking.discount > 0 ? booking.discount.truncate() : 0,
        type: booking.discountType,
        startDay: GuestSettlementEngine.parseDay(booking.discountStartDate),
      ),
      todayHotelDay: GuestSettlementEngine.parseDay(
        HotelTimeEngine.getHotelDayKey(),
      )!,
    );
    final nightly = <NightBreakdown>[];
    for (final night in breakdown) {
      final day = GuestSettlementEngine.parseDay(night.hotelDayKey)!;
      final share = GuestSettlementEngine.effectiveShareForDay(
        proposed,
        day,
        [...inputs.adjustments, proposed],
      );
      nightly.add(
        NightBreakdown(
          hotelDayKey: night.hotelDayKey,
          baseRate: night.baseRate.toDouble(),
          adjustment: share.toDouble(),
          finalRate: (night.finalRate + share).toDouble(),
          adjustmentUuid: share == 0 ? null : proposed.localUuid,
        ),
      );
    }
    return AdjustmentPreview(
      originalTotal: preview.before.totalDue.toDouble(),
      adjustedTotal: preview.after.totalDue.toDouble(),
      difference: preview.dueDifference.toDouble(),
      nightsAffected: preview.affectedNights,
      nightlyBreakdown: nightly,
    );
  }

  /// تحقق إدخال التعديل: مبلغ موجب صحيح وتواريخ أيام فندقية صالحة
  /// (YYYY-MM-DD حقيقية، والنهاية لا تسبق البداية). بلا هذا كان مبلغ
  /// سالب/صفري أو تاريخ تالف يمرّ إلى الحارس/المحرك فيُفسد التسعير
  /// أو يُتجاهل بصمت.
  static void validateAdjustmentInput({
    required int amount,
    required String effectiveHotelDay,
    String? endHotelDay,
  }) {
    if (amount <= 0) {
      throw ArgumentError('يجب أن تكون قيمة التعديل أكبر من صفر');
    }
    if (!isValidHotelDay(effectiveHotelDay)) {
      throw ArgumentError(
        'تاريخ بداية التعديل غير صالح: $effectiveHotelDay',
      );
    }
    if (endHotelDay != null && endHotelDay.isNotEmpty) {
      if (!isValidHotelDay(endHotelDay)) {
        throw ArgumentError('تاريخ نهاية التعديل غير صالح: $endHotelDay');
      }
      if (endHotelDay.compareTo(effectiveHotelDay) < 0) {
        throw ArgumentError('تاريخ نهاية التعديل يسبق تاريخ بدايته');
      }
    }
  }

  static bool isValidHotelDay(String value) {
    final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(value);
    if (match == null) {
      return false;
    }
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    final parsed = DateTime(year, month, day);
    return parsed.year == year && parsed.month == month && parsed.day == day;
  }

  /// إضافة مؤرخة من إدارة الضيوف/الدفع — تفويض لخدمة تسوية
  /// الضيف الواحدة بحرّاسها: صلاحية خصم، سبب تخفيض إلزامي،
  /// مقطوع بفترة صريحة، حجز مكتمل مجمّد، تداخل/إرثي بإقرار
  /// صريح، ذرية + outbox ليالٍ معدلة وإجماليات وتدقيق.
  Future<BookingPriceAdjustment> applyTemporaryAdjustment({
    required String bookingLocalUuid,
    required int amount,
    required AdjustmentType type,
    required String effectiveHotelDay,
    String? endHotelDay,
    String? reason,
    String? appliedBy,
    AdjustmentMode mode = AdjustmentMode.perNight,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
    DateTime? now,
  }) async {
    validateAdjustmentInput(
      amount: amount,
      effectiveHotelDay: effectiveHotelDay,
      endHotelDay: endHotelDay,
    );
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.localUuid.equals(bookingLocalUuid))).getSingleOrNull();
    if (booking == null) {
      throw StateError('Booking not found: $bookingLocalUuid');
    }
    return GuestPriceAdjustmentService(db).add(
      bookingId: booking.id,
      draft: PriceAdjustmentDraft(
        amount: amount,
        type: type.value,
        mode: mode.value,
        fromDay: GuestSettlementEngine.parseDay(effectiveHotelDay)!,
        toDay: GuestSettlementEngine.parseDay(endHotelDay),
        reason: reason,
      ),
      appliedBy: appliedBy,
      overlapAcknowledged: overlapAcknowledged,
      legacyAcknowledged: legacyAcknowledged,
      now: now,
    );
  }

  /// سياق محاكاة «لا ليالٍ مجانية»: سعر الغرفة الحالية، أسعار الليالي
  /// المخزّنة، وخريطة التعديلات النشطة لكل ليلة.
  Future<
    ({
      int roomRate,
      Map<String, int> storedBaseRates,
      DateTime checkinDay,
      DateTime distributionEnd,
      DateTime? manualHotelDay,
      Map<String, double> adjustmentMap,
    })?
  >
  _loadNoFreeNightContext(
    Booking booking, {
    String? excludingAdjustmentUuid,
    Booking? filterBooking,
  }) async {
    final room =
        await (db.select(db.rooms)
              ..where((r) => r.roomNumber.equals(booking.roomNumber))
              ..where((r) => r.deletedAt.isNull()))
            .getSingleOrNull();
    final roomRate = (room?.price ?? 0).round();
    if (roomRate <= 0) {
      return null;
    }
    final checkin = DateTime.tryParse(booking.checkinDate);
    if (checkin == null) {
      return null;
    }
    DateTime hotelDayDate(DateTime instant) =>
        DateTime.parse(HotelTimeEngine.getHotelDayKey(dateTime: instant));
    final checkinDay = hotelDayDate(checkin);
    final recordedCheckout =
        (booking.actualCheckout != null && booking.actualCheckout!.isNotEmpty)
        ? DateTime.tryParse(booking.actualCheckout!)
        : null;
    final manualCheckout =
        (booking.checkoutDate != null && booking.checkoutDate!.isNotEmpty)
        ? DateTime.tryParse(booking.checkoutDate!)
        : null;
    final now = DateTime.now();
    final distributionEnd =
        recordedCheckout != null && !recordedCheckout.isAfter(now)
        ? hotelDayDate(recordedCheckout)
        : hotelDayDate(now);

    final compactUuid = booking.localUuid.replaceAll('-', '');
    final uuidVariants = <String>{
      booking.localUuid,
      if (compactUuid.isNotEmpty) compactUuid,
    }.toList(growable: false);
    final storedNights =
        await (db.select(db.bookingNights)
              ..where(
                (n) =>
                    n.bookingLocalId.equals(booking.id) |
                    n.bookingUuidCache.isIn(uuidVariants),
              )
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => OrderingTerm.asc(n.updatedAt)]))
            .get();
    final storedBaseRates = <String, int>{};
    for (final night in storedNights) {
      var base = night.baseRate.round();
      if (base <= 0) {
        final recordedFinal = night.finalRate > 0
            ? night.finalRate.round()
            : night.nightlyRate.round();
        base = recordedFinal - night.adjustment.round();
      }
      if (base > 0) {
        storedBaseRates[night.hotelDayKey] = base;
      }
    }

    final actives =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) =>
                    a.bookingLocalUuid.equals(booking.localUuid) |
                    a.bookingLocalId.equals(booking.id),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();
    final relevant = StayBalanceCalculator.filterActiveAdjustments(
      filterBooking ?? booking,
      actives
          .where((a) => a.localUuid != excludingAdjustmentUuid)
          .toList(growable: false),
    );
    final adjustmentMap = Map<String, double>.from(
      StayBalanceCalculator.buildPerNightAdjustments(
        relevant,
        checkinDay,
        manualCheckout,
        distributionEnd: distributionEnd,
      ),
    );

    return (
      roomRate: roomRate,
      storedBaseRates: storedBaseRates,
      checkinDay: checkinDay,
      distributionEnd: distributionEnd,
      manualHotelDay: manualCheckout == null
          ? null
          : hotelDayDate(manualCheckout),
      adjustmentMap: adjustmentMap,
    );
  }

  /// أكبر خصم كلي يمكن توزيعه بالتساوي على ليالٍ بهوامش [headrooms]
  /// (السعر الفعلي − 1 لكل ليلة) دون أن تنزل أي ليلة عن ريال واحد.
  /// التوزيع بقسامة صحيحة والباقي لأول الليالي — نفس منطق المحرك.
  static int maxTotalDiscountForNightHeadrooms(List<int> headrooms) {
    if (headrooms.isEmpty || headrooms.any((h) => h < 0)) {
      return 0;
    }
    bool feasible(int amount) {
      final basePart = amount ~/ headrooms.length;
      final remainder = amount % headrooms.length;
      for (var i = 0; i < headrooms.length; i++) {
        if (basePart + (i < remainder ? 1 : 0) > headrooms[i]) {
          return false;
        }
      }
      return true;
    }

    var low = 0;
    var high = headrooms.fold<int>(0, (sum, h) => sum + h);
    while (low < high) {
      final mid = (low + high + 1) ~/ 2;
      if (feasible(mid)) {
        low = mid;
      } else {
        high = mid - 1;
      }
    }
    return low;
  }

  /// خطة الخصم الإداري الكلي من شاشة الدفع: يُسجَّل سجل تعديل مستقل
  /// (لا يُجمع فوق حقل الخصم الليلي فيقلبه) على الليالي الفعلية من
  /// الدخول حتى اليوم/المغادرة، بسقف يبقي ريالاً على الأقل لكل ليلة
  /// بعد الخصم الليلي/الكلي القائم وكل التعديلات النشطة.
  Future<({int maxAmount, String effectiveHotelDay, String endHotelDay})>
  planAdminTotalDiscount(Booking booking) async {
    final todayKey = HotelTimeEngine.getHotelDayKey();
    final context = await _loadNoFreeNightContext(booking);
    if (context == null) {
      return (
        maxAmount: 0,
        effectiveHotelDay: todayKey,
        endHotelDay: todayKey,
      );
    }
    final effectiveHotelDay = Time.dateToString(context.checkinDay);
    final endDay = context.distributionEnd.isBefore(context.checkinDay)
        ? context.checkinDay
        : context.distributionEnd;
    final endHotelDay = Time.dateToString(endDay);
    final legacy = _legacyDiscountShares(
      booking: booking,
      checkinDay: context.checkinDay,
      distributionEnd: context.distributionEnd,
    );
    final currentHotelDayKey = todayKey;
    final headrooms = <int>[];
    var night = context.checkinDay;
    while (!night.isAfter(endDay) && headrooms.length < 3650) {
      final key = Time.dateToString(night);
      final base = key.compareTo(currentHotelDayKey) < 0
          ? (context.storedBaseRates[key] ?? context.roomRate)
          : context.roomRate;
      final finalBefore =
          base +
          (context.adjustmentMap[key] ?? 0).round() -
          (legacy.perNight[key] ?? 0) -
          (legacy.total[key] ?? 0);
      headrooms.add(finalBefore - 1);
      night = night.add(const Duration(days: 1));
    }
    return (
      maxAmount: maxTotalDiscountForNightHeadrooms(headrooms),
      effectiveHotelDay: effectiveHotelDay,
      endHotelDay: endHotelDay,
    );
  }

  /// حصص الخصم الإداري القديم لكل ليلة: الليلي من تاريخ بدايته،
  /// والكلي موزعاً على الليالي المقضية حتى [distributionEnd].
  ({Map<String, int> perNight, Map<String, int> total}) _legacyDiscountShares({
    required Booking booking,
    required DateTime checkinDay,
    required DateTime distributionEnd,
    int? discountOverride,
    String? discountTypeOverride,
    String? discountStartOverride,
    bool hasOverride = false,
  }) {
    final discount = hasOverride
        ? (discountOverride ?? 0)
        : booking.discount.round();
    final discountType = hasOverride
        ? (discountTypeOverride ?? 'per_night')
        : booking.discountType;
    final startRaw = hasOverride
        ? discountStartOverride
        : booking.discountStartDate;
    final perNight = <String, int>{};
    final total = <String, int>{};
    if (discount <= 0) {
      return (perNight: perNight, total: total);
    }
    if (discountType == 'total') {
      final endDay = distributionEnd.isBefore(checkinDay)
          ? checkinDay
          : distributionEnd;
      final nights = endDay.difference(checkinDay).inDays + 1;
      final basePart = discount ~/ nights;
      final remainder = discount % nights;
      for (var i = 0; i < nights && i < 3650; i++) {
        total[Time.dateToString(checkinDay.add(Duration(days: i)))] =
            basePart + (i < remainder ? 1 : 0);
      }
      return (perNight: perNight, total: total);
    }
    final start = (startRaw == null || startRaw.isEmpty)
        ? null
        : DateTime.tryParse(startRaw);
    final startDay = start == null
        ? checkinDay
        : DateTime.parse(HotelTimeEngine.getHotelDayKey(dateTime: start));
    final fromDay = startDay.isBefore(checkinDay) ? checkinDay : startDay;
    final toDay = distributionEnd.isBefore(fromDay) ? fromDay : distributionEnd;
    var night = fromDay;
    var count = 0;
    while (!night.isAfter(toDay) && count < 3650) {
      perNight[Time.dateToString(night)] = discount;
      night = night.add(const Duration(days: 1));
      count++;
    }
    return (perNight: perNight, total: total);
  }

  /// حارس تعديل الخصم الإداري القديم نفسه (قسمه الصريح في إدارة
  /// الضيوف): لا يُحفظ خصم ليلي/كلي يصفّر أي ليلة مع التعديلات النشطة.
  Future<void> assertLegacyDiscountNoFreeNights({
    required Booking booking,
    required int discount,
    required String discountType,
    String? discountStartDate,
  }) async {
    // إنشاء/تعديل الخصم الإرثي مباشرة مغلق: القائم يبقى
    // محسوباً، والجديد تعديل مؤرخ بمعاينة وتدقيق. والمكتمل
    // مجمّد بالحالة حتى بلا actualCheckout.
    final legacyChanged =
        discount != booking.discount.truncate() ||
        discountType != booking.discountType ||
        (discountStartDate ?? '') != (booking.discountStartDate ?? '');
    if (legacyChanged) {
      final checkoutRaw = booking.actualCheckout?.trim();
      final checkout = (checkoutRaw == null || checkoutRaw.isEmpty)
          ? null
          : DateTime.tryParse(checkoutRaw);
      if (StatusUtils.isBookingCompleted(booking.status) ||
          (checkout != null && !checkout.isAfter(DateTime.now()))) {
        throw StateError(
          'الحجز مكتمل ومجمّد — لا تحرير للخصم الإرثي بعد المغادرة',
        );
      }
      throw StateError(
        'الخصم الإرثي للعرض والحساب فقط — '
        'استخدم تعديلاً مؤرخاً بمعاينة وتدقيق',
      );
    }
    if (discount < 0) {
      throw ArgumentError('قيمة الخصم لا يجوز أن تكون سالبة');
    }
    if (discountType != 'per_night' && discountType != 'total') {
      throw ArgumentError('نوع خصم غير صالح: $discountType');
    }
    if (discountStartDate != null && discountStartDate.isNotEmpty) {
      final valid = discountStartDate.contains('T')
          ? DateTime.tryParse(discountStartDate) != null
          : isValidHotelDay(discountStartDate);
      if (!valid) {
        throw ArgumentError(
          'تاريخ بداية الخصم غير صالح: $discountStartDate',
        );
      }
    }
    if (discount == 0) {
      return;
    }
    final checkin = DateTime.tryParse(booking.checkinDate);
    if (checkin == null) {
      throw StateError('تاريخ دخول الحجز غير صالح');
    }
    await _assertNoFreeNights(
      booking: booking,
      amount: 0,
      type: AdjustmentType.discount,
      mode: AdjustmentMode.perNight,
      effectiveHotelDay: HotelTimeEngine.getHotelDayKey(dateTime: checkin),
      legacyDiscountOverride: discount,
      legacyDiscountTypeOverride: discountType,
      legacyDiscountStartOverride: discountStartDate,
      hasLegacyOverride: true,
    );
  }

  /// ✅ قاعدة الفندق المُثبتة (تأكيد المالك 2026-11-23): «لا ليالٍ مجانية»
  /// — أي خصم (per_night أو توزيع total) يجعل السعر الفعلي لأي ليلة في
  /// نطاقه ≤ 0 يُرفض عند الإدخال برسالة صريحة للمستخدم. الزيادات
  /// (surcharges) لا يمكنها تصفير ليلة فلا يفحصها هذا الحارس.
  ///
  /// المحاكاة بمنطق المحرك الموحد كاملاً: الليالي المنقضية بسعرها
  /// المخزّن في دفتر الليالي (لا بسعر غرفة النقل الجديدة)، والجارية/
  /// القادمة بسعر الغرفة الحالية، ناقص الخصم الإداري القديم بنوعيه
  /// (الليلي والكلي الموزع)، زائد خريطة التعديلات النشطة والتعديل
  /// قيد الإنشاء/التعديل. الخصم الكلي المستقبلي يُفحص على نطاقه
  /// المخطط (نهايته أو المغادرة المخططة) لا حتى اليوم فقط.
  Future<void> _assertNoFreeNights({
    required Booking booking,
    required int amount,
    required AdjustmentType type,
    required AdjustmentMode mode,
    required String effectiveHotelDay,
    String? endHotelDay,
    String? excludingAdjustmentUuid,
    int? legacyDiscountOverride,
    String? legacyDiscountTypeOverride,
    String? legacyDiscountStartOverride,
    bool hasLegacyOverride = false,
  }) async {
    if (type != AdjustmentType.discount) {
      return; // الزيادات لا تصفّر ليالٍ
    }
    if (amount < 0 || (amount == 0 && !hasLegacyOverride)) {
      throw ArgumentError('يجب أن تكون قيمة التعديل أكبر من صفر');
    }
    if (!isValidHotelDay(effectiveHotelDay)) {
      throw ArgumentError(
        'تاريخ بداية التعديل غير صالح: $effectiveHotelDay',
      );
    }
    if (endHotelDay != null && endHotelDay.isNotEmpty) {
      if (!isValidHotelDay(endHotelDay) ||
          endHotelDay.compareTo(effectiveHotelDay) < 0) {
        throw ArgumentError('تاريخ نهاية التعديل غير صالح: $endHotelDay');
      }
    }

    final filterBooking = hasLegacyOverride
        ? booking.copyWith(
            discount: (legacyDiscountOverride ?? 0).toDouble(),
          )
        : booking;
    final context = await _loadNoFreeNightContext(
      booking,
      excludingAdjustmentUuid: excludingAdjustmentUuid,
      filterBooking: filterBooking,
    );
    if (context == null) {
      // لا سعر أساسي/تاريخ دخول صالح للتحقق — حارس الحساب
      // (anomalyNights) يلتقطه عند التنفيذ.
      return;
    }
    final map = context.adjustmentMap;
    final checkinDay = context.checkinDay;
    final distributionEnd = context.distributionEnd;

    // إضافة التعديل قيد الإنشاء/التعديل فوق الخريطة.
    if (amount > 0) {
      final effOnly = DateTime.parse(effectiveHotelDay);
      final endOnly = (endHotelDay != null && endHotelDay.isNotEmpty)
          ? DateTime.parse(endHotelDay)
          : null;
      if (mode == AdjustmentMode.total) {
        final rangeStart = effOnly.isBefore(checkinDay) ? checkinDay : effOnly;
        var plannedEnd =
            endOnly ??
            (rangeStart.isAfter(distributionEnd) &&
                    context.manualHotelDay != null &&
                    context.manualHotelDay!.isAfter(rangeStart)
                ? context.manualHotelDay!
                : distributionEnd);
        if (plannedEnd.isBefore(rangeStart)) {
          // مستقبلي مفتوح بلا مغادرة مخططة: أول ليلة تحمل التركيز
          // الأقصى في المحرك — تُفحص وحدها كأسوأ حالة.
          plannedEnd = rangeStart;
        }
        final nights = plannedEnd.difference(rangeStart).inDays + 1;
        final basePart = amount ~/ nights;
        final remainder = amount % nights;
        for (var i = 0; i < nights && i < 3650; i++) {
          final key = Time.dateToString(
            rangeStart.add(Duration(days: i)),
          );
          map[key] =
              (map[key] ?? 0.0) -
              (basePart + (i < remainder ? 1 : 0)).toDouble();
        }
      } else {
        var perNightEnd = endOnly ?? context.manualHotelDay;
        if (perNightEnd == null || perNightEnd.isBefore(effOnly)) {
          perNightEnd = effOnly.add(const Duration(days: 364));
        }
        var night = effOnly;
        var safety = 0;
        while (!night.isAfter(perNightEnd) && safety < 3650) {
          final key = Time.dateToString(night);
          map[key] = (map[key] ?? 0.0) - amount.toDouble();
          night = night.add(const Duration(days: 1));
          safety++;
        }
      }
    }

    final legacy = _legacyDiscountShares(
      booking: booking,
      checkinDay: checkinDay,
      distributionEnd: distributionEnd,
      discountOverride: legacyDiscountOverride,
      discountTypeOverride: legacyDiscountTypeOverride,
      discountStartOverride: legacyDiscountStartOverride,
      hasOverride: hasLegacyOverride,
    );

    final checkinKey = Time.dateToString(checkinDay);
    final currentHotelDayKey = HotelTimeEngine.getHotelDayKey();
    final checkKeys = <String>{
      ...map.keys,
      ...legacy.perNight.keys,
      ...legacy.total.keys,
    }.where((key) => key.compareTo(checkinKey) >= 0).toList()..sort();

    final violating = <String>[];
    for (final key in checkKeys) {
      final base = key.compareTo(currentHotelDayKey) < 0
          ? (context.storedBaseRates[key] ?? context.roomRate)
          : context.roomRate;
      final finalRate =
          base +
          (map[key] ?? 0).round() -
          (legacy.perNight[key] ?? 0) -
          (legacy.total[key] ?? 0);
      if (finalRate <= 0) {
        violating.add(key);
      }
    }
    if (violating.isNotEmpty) {
      final shown = violating.take(3).join('، ');
      throw ArgumentError(
        'قاعدة الفندق: لا ليالٍ مجانية إطلاقاً — هذا الخصم يجعل السعر الفعلي '
        'لليالٍ ($shown${violating.length > 3 ? ' و${violating.length - 3} أخرى' : ''}) '
        'صفراً أو أقل. خفّض قيمة الخصم أو قصّر نطاقه.',
      );
    }
  }

  /// إنهاء تعديل = إيقاف من اليوم الفندقي الحالي (إغلاق عند
  /// أمس) عبر خدمة التسوية — الماضي يبقى بسعره. إيقاف عند/قبل
  /// بداية الفترة إلغاء رجعي كامل للمدير فقط عبر
  /// `GuestPriceAdjustmentService.retroactiveCancel`، لا تعطيل
  /// صامت يمحو ليالي سابقة.
  Future<void> cancelAdjustment({
    required String adjustmentUuid,
    String? cancelledBy,
    String? reason,
  }) async {
    final today = GuestSettlementEngine.parseDay(
      HotelTimeEngine.getHotelDayKey(),
    )!;
    final existing = await (db.select(
      db.bookingPriceAdjustments,
    )..where((a) => a.localUuid.equals(adjustmentUuid))).getSingleOrNull();
    final endDay = GuestSettlementEngine.parseDay(existing?.endHotelDay);
    if (endDay != null && endDay.isBefore(today)) {
      // فترة منتهية: إلغاؤها أثر رجعي للمدير بسبب، لا إيقاف من اليوم.
      await GuestPriceAdjustmentService(db).retroactiveCancel(
        adjustmentUuid: adjustmentUuid,
        reason: reason ?? 'إلغاء تعديل منتهٍ',
        appliedBy: cancelledBy,
      );
      return;
    }
    await GuestPriceAdjustmentService(db).stopFrom(
      adjustmentUuid: adjustmentUuid,
      stopDay: today,
      reason: reason,
      appliedBy: cancelledBy,
    );
    dlog(() => '⏹️ تم إيقاف تعديل السعر من اليوم: $adjustmentUuid');
  }

  /// تعديل الصف في مكانه = تصحيح خطأ إدخال بأثر رجعي فقط:
  /// مدير + صلاحية خصم + سبب إلزامي + معاينة وتدقيق عبر خدمة
  /// التسوية. تغيير السعر اعتباراً من تاريخ يكون إغلاقاً وفتحاً
  /// ([GuestPriceAdjustmentService.changeFrom]) لا تعديلاً في
  /// المكان يمحو الماضي. الزيادة التفاوضية تبقى لكل ليلة وضمن
  /// سقفها الفردي والتراكمي.
  Future<void> updateAdjustment({
    required String adjustmentUuid,
    required int amount,
    required AdjustmentMode mode,
    required String effectiveHotelDay,
    String? updatedBy,
    String? reason,
    bool overlapAcknowledged = false,
    bool legacyAcknowledged = false,
    DateTime? now,
  }) async {
    if (amount <= 0) {
      throw ArgumentError('يجب أن تكون قيمة التعديل أكبر من صفر');
    }
    if (effectiveHotelDay.trim().isEmpty) {
      throw ArgumentError('تاريخ بداية التعديل مطلوب');
    }
    if (reason == null || reason.trim().isEmpty) {
      throw ArgumentError('سبب التصحيح الرجعي إلزامي');
    }
    final adjustment =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.localUuid.equals(adjustmentUuid))
              ..where((a) => a.deletedAt.isNull()))
            .getSingleOrNull();
    if (adjustment == null) {
      throw StateError('Adjustment not found: $adjustmentUuid');
    }
    final negotiatedAudit =
        await (db.select(db.auditLogs)
              ..where((a) => a.entityUuid.equals(adjustment.localUuid))
              ..where(
                (a) => a.operationType.equals('price_adjustment_negotiated'),
              ))
            .getSingleOrNull();
    final isNegotiatedRateSurcharge =
        (adjustment.reason ==
                GuestPriceAdjustmentService.negotiatedRateReason ||
            negotiatedAudit != null) &&
        adjustment.adjustmentType == AdjustmentType.surcharge.value;
    if (isNegotiatedRateSurcharge) {
      if (mode != AdjustmentMode.perNight) {
        throw ArgumentError('الزيادة التفاوضية يجب أن تبقى محسوبة لكل ليلة');
      }
      if (amount > GuestPriceAdjustmentService.maxNegotiatedPerNightIncrease) {
        throw ArgumentError(
          'الزيادة التفاوضية لا يجوز أن تتجاوز '
          '$GuestPriceAdjustmentService.maxNegotiatedPerNightIncrease ريال لكل ليلة',
        );
      }
      final otherPerNightSurcharges = await _sumActivePerNightSurcharges(
        adjustment.bookingLocalUuid,
        excludingAdjustmentUuid: adjustment.localUuid,
      );
      final proposedTotal = otherPerNightSurcharges + amount;
      if (proposedTotal >
          GuestPriceAdjustmentService.maxNegotiatedPerNightIncrease) {
        throw StateError(
          'مجموع الزيادات النشطة لكل ليلة يتجاوز الحد '
          '($proposedTotal > $GuestPriceAdjustmentService.maxNegotiatedPerNightIncrease ريال)',
        );
      }
    }
    await GuestPriceAdjustmentService(db).correctInPlace(
      adjustmentUuid: adjustmentUuid,
      draft: PriceAdjustmentDraft(
        amount: amount,
        type: adjustment.adjustmentType ?? 0,
        mode: mode.value,
        fromDay: GuestSettlementEngine.parseDay(effectiveHotelDay)!,
        toDay: GuestSettlementEngine.parseDay(adjustment.endHotelDay),
        reason: reason,
      ),
      appliedBy: updatedBy,
      overlapAcknowledged: overlapAcknowledged,
      legacyAcknowledged: legacyAcknowledged,
      now: now,
    );
  }

  /// مجموع الزيادات النشطة المحسوبة لكل ليلة لحجز معيّن، مع إمكانية
  /// استثناء سجل (عند تعديله) كي لا يُحسب مرتين ضمن السقف التراكمي.
  Future<int> _sumActivePerNightSurcharges(
    String bookingLocalUuid, {
    String? excludingAdjustmentUuid,
  }) async {
    final activePerNightSurcharges =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.bookingLocalUuid.equals(bookingLocalUuid))
              ..where(
                (a) => a.adjustmentType.equals(AdjustmentType.surcharge.value),
              )
              ..where(
                (a) => a.adjustmentMode.equals(AdjustmentMode.perNight.value),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();

    var total = 0;
    for (final adjustment in activePerNightSurcharges) {
      if (adjustment.localUuid != excludingAdjustmentUuid) {
        total += adjustment.amount.round();
      }
    }
    return total;
  }

  /// تعديلات نشطة باتحاد روابط الحجز (booking_local_id |
  /// booking_local_uuid | booking_uuid) — صف مسحوب قد يحمل
  /// رابطاً واحداً فقط، والهوية UUID فلا تكرار. بلا فلتر غرفة:
  /// فترة الغرفة القديمة بعد النقل تاريخ محسوب بمقطعه.
  Future<List<BookingPriceAdjustment>> getActiveAdjustments(
    String bookingLocalUuid,
  ) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.localUuid.equals(bookingLocalUuid))).getSingleOrNull();
    final uuidCandidates = BookingPaymentMatcher.uuidCandidates(
      bookingLocalUuid,
    );
    final rows =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) =>
                    a.bookingLocalUuid.isIn(uuidCandidates) |
                    a.bookingUuid.isIn(uuidCandidates) |
                    (booking == null
                        ? const Constant(false)
                        : a.bookingLocalId.equals(booking.id)),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull())
              ..orderBy([(a) => OrderingTerm.asc(a.effectiveHotelDay)]))
            .get();
    final byUuid = <String, BookingPriceAdjustment>{};
    for (final row in rows) {
      byUuid[row.localUuid] = _normalizedAdjustment(row);
    }
    return byUuid.values.toList(growable: false);
  }

  Future<List<BookingPriceAdjustment>> getAllAdjustments(
    String bookingLocalUuid,
  ) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.localUuid.equals(bookingLocalUuid))).getSingleOrNull();
    final uuidCandidates = BookingPaymentMatcher.uuidCandidates(
      bookingLocalUuid,
    );
    final rows =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) =>
                    a.bookingLocalUuid.isIn(uuidCandidates) |
                    a.bookingUuid.isIn(uuidCandidates) |
                    (booking == null
                        ? const Constant(false)
                        : a.bookingLocalId.equals(booking.id)),
              )
              ..where((a) => a.deletedAt.isNull())
              ..orderBy([(a) => OrderingTerm.desc(a.createdAt)]))
            .get();
    final byUuid = <String, BookingPriceAdjustment>{};
    for (final row in rows) {
      byUuid[row.localUuid] = _normalizedAdjustment(row);
    }
    return byUuid.values.toList(growable: false);
  }

  /// نقل الغرفة بالمقاطع (خطة التسوية مرحلة 3): الماضي بسعر
  /// غرفته وتعديلاته، وليلة النقل وما بعدها بالغرفة الجديدة،
  /// ولا إعادة كتابة `room_number` في سجل تاريخي أبداً.
  ///
  /// [decision] إلزامي متى وجدت تعديلات يمسّها النقل — لا
  /// افتراضي صامت: استمرارها على الغرفة الجديدة (إغلاق فترة
  /// القديمة عند اليوم السابق وفتح فترة جديدة من يوم النقل
  /// بهوية UUID مستقلة) أو إيقافها عند النقل. المدفوعات
  /// التاريخية لا تُنسب لغرفة جديدة أبداً (لا تُلمس هنا).
  /// حجز مكتمل مجمّد: تصحيح رقم غرفته لا يمسّ فتراته
  /// التاريخية، تُكمل روابط الأب الناقصة فقط.
  ///
  /// يُستدعى داخل معاملة تحديث الحجز (مستودع الحجوزات) بعد
  /// تجميد الماضي ورفعه وتغيير الرقم؛ ويعيد بناء الليالي
  /// ويرفع المعدلة والإجماليات ويسجل تدقيق النقل ذرياً.
  Future<void> transferAdjustmentsToRoom({
    required int bookingId,
    required String newRoomNumber,
    TransferDecision? decision,
    String? appliedBy,
    String? oldRoomNumber,
    DateTime? transferDay,
  }) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) {
      return;
    }
    final bookingUuid = booking.localUuid;
    final day =
        transferDay ??
        GuestSettlementEngine.parseDay(HotelTimeEngine.getHotelDayKey())!;
    final checkoutRaw = booking.actualCheckout?.trim();
    final checkout = (checkoutRaw == null || checkoutRaw.isEmpty)
        ? null
        : DateTime.tryParse(checkoutRaw);
    final completedStay =
        StatusUtils.isBookingCompleted(booking.status) ||
        (checkout != null && !checkout.isAfter(DateTime.now()));

    await db.transaction(() async {
      final adjustments = await _activeAdjustmentsForBooking(booking);
      if (!completedStay &&
          decision == null &&
          GuestSettlementEngine.transferNeedsDecision(adjustments, day)) {
        throw StateError(
          'نقل الغرفة مع تعديلات سعر نشطة يحتاج قراراً صريحاً: '
          'استمرار التعديل على الغرفة الجديدة أو إيقافه عند النقل',
        );
      }
      final now = Time.nowEpoch();
      final outboxDao = OutboxDao(db);

      BookingPriceAdjustment completeLinks(BookingPriceAdjustment row) =>
          row.copyWith(
            bookingLocalId: Value(row.bookingLocalId ?? bookingId),
            bookingLocalUuid: row.bookingLocalUuid.trim().isEmpty
                ? bookingUuid
                : row.bookingLocalUuid,
            bookingUuid: Value(
              (row.bookingUuid?.trim().isNotEmpty ?? false)
                  ? row.bookingUuid
                  : bookingUuid,
            ),
            localUuid: row.localUuid.trim().isEmpty
                ? IdGen.uuid()
                : row.localUuid,
          );

      Future<void> writeRow(
        BookingPriceAdjustment row, {
        required String op,
        BookingPriceAdjustment? base,
      }) async {
        final stamped = completeLinks(row).copyWith(
          updatedAt: now,
          lastModified: now,
          lastModifiedEpoch: now,
          version: op == 'create' ? 1 : row.version + 1,
          origin: 'local',
          appliedAt: Value(normalizeAppliedAtSeconds(row.appliedAt) ?? now),
        );
        if (op == 'create') {
          await db
              .into(db.bookingPriceAdjustments)
              .insert(
                stamped.toCompanion(false).copyWith(id: const Value.absent()),
              );
        } else {
          await (db.update(db.bookingPriceAdjustments)
                ..where((a) => a.localUuid.equals(stamped.localUuid)))
              .write(stamped.toCompanion(false));
        }
        final fresh = await (db.select(
          db.bookingPriceAdjustments,
        )..where((a) => a.localUuid.equals(stamped.localUuid))).getSingle();
        await outboxDao.merge(
          entity: 'booking_price_adjustments',
          op: op,
          localUuid: stamped.localUuid,
          payload: _adjustmentPayload(outboxDao, fresh),
          basePayload: base == null
              ? null
              : _adjustmentPayload(outboxDao, base),
          clientTs: now,
        );
      }

      if (completedStay) {
        for (final adjustment in adjustments) {
          final updated = completeLinks(adjustment);
          if (updated.bookingLocalId == adjustment.bookingLocalId &&
              updated.bookingLocalUuid == adjustment.bookingLocalUuid &&
              updated.bookingUuid == adjustment.bookingUuid &&
              updated.localUuid == adjustment.localUuid) {
            continue;
          }
          await writeRow(updated, op: 'update', base: adjustment);
        }
        return;
      }

      final byUuid = {for (final adj in adjustments) adj.localUuid: adj};
      final actions = GuestSettlementEngine.transferPlan(
        adjustments: adjustments,
        transferDay: day,
        decision: decision ?? TransferDecision.stopAdjustments,
        newRoomNumber: newRoomNumber,
        appliedBy: appliedBy,
        newUuid: IdGen.uuid,
      );
      for (final action in actions) {
        switch (action) {
          case TransferClose(:final closed):
            await writeRow(
              closed,
              op: 'update',
              base: byUuid[closed.localUuid],
            );
          case TransferOpen(:final opened):
            await writeRow(
              opened.copyWith(
                bookingLocalUuid: bookingUuid,
                bookingLocalId: Value(bookingId),
                bookingUuid: Value(bookingUuid),
                createdAt: now,
                createdAtEpoch: now,
              ),
              op: 'create',
            );
          case TransferRetagRoom(:final updated):
            await writeRow(
              updated,
              op: 'update',
              base: byUuid[updated.localUuid],
            );
          case TransferDeactivate(:final adjustment):
            await writeRow(
              adjustment.copyWith(
                isActive: false,
                cancelledAt: Value(DateTime.now().toUtc().toIso8601String()),
                cancelledBy: Value(appliedBy),
              ),
              op: 'update',
              base: adjustment,
            );
        }
      }

      // فرق مستحق فعلي على أفق الليالي المنقضية نفسه قبل/بعد:
      // أساس الماضي من الدفتر المخزن، وليلة النقل بسعر الغرفة
      // الجديدة، والتعديلات بعد خطة المقاطع في الذاكرة.
      final ledger = (await _nightsForBooking(
        booking,
      )).where((n) => n.deletedAt == null).toList(growable: false);
      final newRoom =
          await (db.select(db.rooms)
                ..where((r) => r.roomNumber.equals(newRoomNumber))
                ..where((r) => r.deletedAt.isNull()))
              .getSingleOrNull();
      final newRoomPrice = newRoom == null
          ? null
          : GuestSettlementEngine.wholeAmount(newRoom.price);
      List<SettlementNightInput> elapsedNights(bool newBaseFromTransfer) {
        final byDay = <DateTime, SettlementNightInput>{};
        for (final night in ledger) {
          final nightDay = GuestSettlementEngine.parseDay(night.hotelDayKey);
          if (nightDay == null || nightDay.isAfter(day)) continue;
          final storedBase = GuestSettlementEngine.wholeAmount(
            night.baseRate > 0 ? night.baseRate : night.nightlyRate,
          );
          byDay[nightDay] = SettlementNightInput(
            day: nightDay,
            roomNumber: nightDay.isBefore(day)
                ? (oldRoomNumber ?? booking.roomNumber)
                : newRoomNumber,
            baseRate:
                newBaseFromTransfer &&
                    !nightDay.isBefore(day) &&
                    newRoomPrice != null
                ? newRoomPrice
                : storedBase,
            baseKnown: storedBase > 0,
          );
        }
        return byDay.values.toList()..sort((a, b) => a.day.compareTo(b.day));
      }

      final legacyForAudit = LegacyDiscount(
        amount: GuestSettlementEngine.wholeAmount(booking.discount),
        type: booking.discountType,
        startDay: GuestSettlementEngine.parseDay(booking.discountStartDate),
      );
      var afterAdjustments = adjustments;
      for (final action in actions) {
        afterAdjustments = switch (action) {
          TransferClose(:final closed) => [
            for (final adj in afterAdjustments)
              adj.localUuid == closed.localUuid ? closed : adj,
          ],
          TransferOpen(:final opened) => [...afterAdjustments, opened],
          TransferRetagRoom(:final updated) => [
            for (final adj in afterAdjustments)
              adj.localUuid == updated.localUuid ? updated : adj,
          ],
          TransferDeactivate(:final adjustment) => [
            for (final adj in afterAdjustments)
              adj.localUuid == adjustment.localUuid
                  ? adj.copyWith(isActive: false)
                  : adj,
          ],
        };
      }
      final dueBefore = GuestSettlementEngine.settle(
        nights: elapsedNights(false),
        adjustments: adjustments,
        legacy: legacyForAudit,
      ).totalDue;
      final dueAfter = GuestSettlementEngine.settle(
        nights: elapsedNights(true),
        adjustments: afterAdjustments,
        legacy: legacyForAudit,
      ).totalDue;
      // تدقيق النقل مزامَن داخل المعاملة: غرفتان ويوم فندقي
      // وقرار الاستمرار/الإيقاف والمنفذ — بلا مبلغ دفعات.
      final auditUuid = IdGen.uuid();
      final audit = AuditLog(
        localUuid: auditUuid,
        createdAt: now,
        updatedAt: now,
        lastModified: now,
        createdAtEpoch: now,
        lastModifiedEpoch: now,
        version: 1,
        origin: 'local',
        vectorClock: '{}',
        deviceId: '',
        syncTimestamp: 0,
        id: 0,
        operationType: 'room_transfer',
        action: 'room_transfer',
        entityType: 'bookings',
        entityUuid: bookingUuid,
        previousState: jsonEncode({
          'room_number': oldRoomNumber ?? '',
          'segment_room_number': oldRoomNumber ?? '',
          'segment_to_hotel_day': GuestSettlementEngine.formatDay(
            day.subtract(const Duration(days: 1)),
          ),
          'due_elapsed': dueBefore,
        }),
        newState: jsonEncode({
          'room_number': newRoomNumber,
          'segment_room_number': newRoomNumber,
          'segment_from_hotel_day': GuestSettlementEngine.formatDay(day),
          'transfer_hotel_day': GuestSettlementEngine.formatDay(day),
          'adjustment_decision': decision?.name ?? 'NONE',
          // لا سبب نقل يُجمع في الواجهة — يُسجَّل غيابه صراحة.
          'reason': null,
          'performed_by': (appliedBy == null || appliedBy.trim().isEmpty)
              ? 'unknown'
              : appliedBy.trim(),
          'affected_adjustment_uuids': [
            for (final action in actions)
              switch (action) {
                TransferClose(:final closed) => closed.localUuid,
                TransferOpen(:final opened) => opened.localUuid,
                TransferRetagRoom(:final updated) => updated.localUuid,
                TransferDeactivate(:final adjustment) => adjustment.localUuid,
              },
          ],
          'due_elapsed': dueAfter,
          'due_difference': dueAfter - dueBefore,
        }),
        changedFields: jsonEncode(['room_number']),
        performedBy: (appliedBy == null || appliedBy.trim().isEmpty)
            ? 'unknown'
            : appliedBy.trim(),
        hotelDayKey: GuestSettlementEngine.formatDay(day),
        timestamp: now,
        timestampIso: DateTime.now().toUtc().toIso8601String(),
        isFinancial: true,
        amountImpact: dueAfter - dueBefore,
      );
      await db
          .into(db.auditLogs)
          .insert(audit.toCompanion(false).copyWith(id: const Value.absent()));
      final freshAudit = await (db.select(
        db.auditLogs,
      )..where((a) => a.localUuid.equals(auditUuid))).getSingle();
      await outboxDao.merge(
        entity: 'audit_logs',
        op: 'create',
        localUuid: auditUuid,
        payload: outboxDao.adapters.auditLogs.toJsonForSource(
          freshAudit,
          src: Source.appwrite,
        ),
        clientTs: now,
      );

      // ليالي ما بعد النقل بسعر الغرفة الجديدة وتعديلات مقطعها،
      // والماضي مجمّد بسعر غرفته — تُرفع المعدلة والإجماليات.
      await _recalculateBookingNights(bookingId, enqueueOutbox: true);
      dlog(
        () =>
            'نقل بالمقاطع للحجز #$bookingId إلى $newRoomNumber '
            '(${actions.length} إجراء تعديل، قرار: ${decision?.name})',
      );
    });
  }

  /// تعديلات نشطة باتحاد روابط الحجز — لا سجلات يتيمة عند
  /// اختلاف bookingLocalId بين الأجهزة.
  Future<List<BookingPriceAdjustment>> _activeAdjustmentsForBooking(
    Booking booking,
  ) async {
    final uuidCandidates = BookingPaymentMatcher.uuidCandidates(
      booking.localUuid,
    );
    final rows =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) =>
                    a.bookingLocalId.equals(booking.id) |
                    a.bookingLocalUuid.isIn(uuidCandidates) |
                    a.bookingUuid.isIn(uuidCandidates),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();
    final byUuid = <String, BookingPriceAdjustment>{};
    for (final row in rows) {
      byUuid[row.localUuid] = _normalizedAdjustment(row);
    }
    return byUuid.values.toList(growable: false);
  }

  /// إعادة بناء ورفع الليالي المعدلة وإجماليات الحجز عند تعديل
  /// سعر (قرار المالك) — لخدمة تسوية الضيف ونقل الغرفة.
  Future<void> recalculateBookingNightsForPriceChange(
    int bookingId, {
    bool enqueueOutbox = true,
    DateTime? now,
  }) => _recalculateBookingNights(
    bookingId,
    enqueueOutbox: enqueueOutbox,
    now: now,
  );

  /// إعادة بناء كنونية لليالي الحجز وإجمالياته.
  ///
  /// `enqueueOutbox` true عند إنشاء/تعديل/إلغاء تعديل سعر أو
  /// تفاوض فقط (قرار المالك، نظير Kotlin): تُرفع الليالي المتغيرة/
  /// الجديدة/المحياة/المحذوفة وإجماليات الحجز بعلامة تعديل
  /// السعر. بعد كل مزامنة/توليد يبقى false فلا صدى رفع عبر الأجهزة.
  Future<void> _recalculateBookingNights(
    int bookingId, {
    bool enqueueOutbox = false,
    DateTime? now,
  }) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) {
      return;
    }

    // لقطات ما قبل إعادة البناء: أساس الدمج الثلاثي لليالي
    // المتغيرة، وكشف المتغير فعلاً (غير المتغيرة تُتخطى بلا
    // عملية — نظير rebuildActiveNights في Kotlin).
    final outboxDao = OutboxDao(db);
    final beforeByUuid = enqueueOutbox
        ? <String, BookingNight>{
            for (final night in await _nightsForBooking(booking))
              night.localUuid: night,
          }
        : const <String, BookingNight>{};

    await (derivedFieldsService ?? BookingDerivedFieldsService(db))
        .refreshForBooking(
          booking,
          now: now,
          forceRebuild: true,
          enqueueOutbox: enqueueOutbox,
          uploadBookingTotals: enqueueOutbox,
        );

    if (enqueueOutbox) {
      await _enqueueRebuiltNights(booking, beforeByUuid, outboxDao);
    }

    dlog(() => '🔄 تم إعادة حساب الحجز #$bookingId');
  }

  bool _nightChanged(BookingNight before, BookingNight after) =>
      before.deletedAt != after.deletedAt ||
      before.nightlyRate != after.nightlyRate ||
      before.baseRate != after.baseRate ||
      before.adjustment != after.adjustment ||
      before.finalRate != after.finalRate ||
      before.appliedAdjustmentUuid != after.appliedAdjustmentUuid ||
      before.appliedAdjustmentsJson != after.appliedAdjustmentsJson ||
      before.sequence != after.sequence ||
      before.bookingUuidCache != after.bookingUuidCache ||
      before.bookingLocalId != after.bookingLocalId;

  /// يدرج عمليات outbox لليالي إعادة البناء المتغيرة فقط:
  /// جديدة create، متغيرة/محياة update، زائدة delete — حمولة
  /// صف كاملة بعلامة تعديل السعر وأساس ما قبل البناء للتحديث.
  Future<void> _enqueueRebuiltNights(
    Booking booking,
    Map<String, BookingNight> beforeByUuid,
    OutboxDao outboxDao,
  ) async {
    final after = await _nightsForBooking(booking);
    final now = Time.nowEpoch();
    final items = <Map<String, dynamic>>[];
    for (final night in after) {
      final before = beforeByUuid[night.localUuid];
      if (before != null && !_nightChanged(before, night)) {
        continue;
      }
      final op = night.deletedAt != null
          ? 'delete'
          : (before == null ? 'create' : 'update');
      items.add(<String, dynamic>{
        'entity': 'booking_nights',
        'op': op,
        'localUuid': night.localUuid,
        'payload': _nightPayload(outboxDao, night),
        if (before != null && op == 'update')
          'basePayload': _nightPayload(outboxDao, before)
            ..remove(uploadBookingTotalsKey),
        'clientTs': now,
        'allowBookingNights': true,
      });
    }
    if (items.isNotEmpty) {
      await outboxDao.mergeBatch(items);
    }
  }

  /// حذف بلا يتامى عند حذف حجز (نظير
  /// `softDeleteAdjustmentsAndNightsForBooking` في Kotlin):
  /// تعديلات السعر الحية ثم الليالي الحية حذفاً ناعماً مع
  /// tombstone outbox لكل صف، داخل معاملة واحدة تنضم لمعاملة
  /// حذف الحجز/الضيف عند المستدعي. المطابقة بالرقمي المحلي
  /// أو رابط UUID العالمي معاً.
  Future<({int adjustments, int nights})>
  softDeleteAdjustmentsAndNightsForBooking(Booking booking) async {
    return db.transaction(() async {
      final now = Time.nowEpoch();
      final nowIso = DateTime.fromMillisecondsSinceEpoch(
        now * 1000,
        isUtc: true,
      ).toIso8601String();
      final outboxDao = OutboxDao(db);
      final uuidCandidates = BookingPaymentMatcher.uuidCandidates(
        booking.localUuid,
      );
      final items = <Map<String, dynamic>>[];

      final adjustments =
          await (db.select(db.bookingPriceAdjustments)
                ..where(
                  (a) =>
                      a.bookingLocalId.equals(booking.id) |
                      a.bookingLocalUuid.isIn(uuidCandidates) |
                      a.bookingUuid.isIn(uuidCandidates),
                )
                ..where((a) => a.deletedAt.isNull())
                ..orderBy([(a) => OrderingTerm.asc(a.id)]))
              .get();
      for (final current in adjustments) {
        await (db.update(
          db.bookingPriceAdjustments,
        )..where((a) => a.localUuid.equals(current.localUuid))).write(
          BookingPriceAdjustmentsCompanion(
            isActive: const Value(false),
            deletedAt: Value(now),
            deletedAtIso: Value(nowIso),
            appliedAt: Value(normalizeAppliedAtSeconds(current.appliedAt)),
            updatedAt: Value(now),
            updatedAtIso: Value(nowIso),
            lastModified: Value(now),
            lastModifiedEpoch: Value(now),
            version: Value(current.version + 1),
            origin: const Value('local'),
          ),
        );
        final fresh = await (db.select(
          db.bookingPriceAdjustments,
        )..where((a) => a.localUuid.equals(current.localUuid))).getSingle();
        items.add(<String, dynamic>{
          'entity': 'booking_price_adjustments',
          'op': 'delete',
          'localUuid': current.localUuid,
          'payload': _adjustmentPayload(outboxDao, fresh),
          'clientTs': now,
        });
      }

      final nights = (await _nightsForBooking(
        booking,
      )).where((n) => n.deletedAt == null).toList(growable: false);
      for (final current in nights) {
        await (db.update(
          db.bookingNights,
        )..where((n) => n.localUuid.equals(current.localUuid))).write(
          BookingNightsCompanion(
            bookingUuidCache: Value(
              (current.bookingUuidCache?.trim().isNotEmpty ?? false)
                  ? current.bookingUuidCache
                  : booking.localUuid,
            ),
            deletedAt: Value(now),
            deletedAtIso: Value(nowIso),
            updatedAt: Value(now),
            updatedAtIso: Value(nowIso),
            lastModified: Value(now),
            lastModifiedEpoch: Value(now),
            version: Value(current.version + 1),
            origin: const Value('local'),
          ),
        );
        final fresh = await (db.select(
          db.bookingNights,
        )..where((n) => n.localUuid.equals(current.localUuid))).getSingle();
        items.add(<String, dynamic>{
          'entity': 'booking_nights',
          'op': 'delete',
          'localUuid': current.localUuid,
          'payload': _nightPayload(outboxDao, fresh),
          'clientTs': now,
          'allowBookingNights': true,
        });
      }

      if (items.isNotEmpty) {
        await outboxDao.mergeBatch(items);
      }
      return (adjustments: adjustments.length, nights: nights.length);
    });
  }

  /// إعادة حساب تابعة لسحب مزامنة: البيانات مصدرها البعيد أصلاً، لذا
  /// لا نعيد دفع الحقول المشتقة إلى outbox وإلا صرنا صدى تحديثات عبر
  /// الأجهزة. (مواءمة مع تحصين c1dd9003 في فرع refactor — 2026-10-30.)
  Future<void> recalculateAfterSync(int bookingId) async {
    // enqueueOutbox يبقى false: لا رفع بعد مزامنة.
    await _recalculateBookingNights(bookingId);
  }

  Future<List<Booking>> getLongStayBookingsWithoutSurcharge({
    int minimumNights = 30,
  }) async {
    final now = DateTime.now();
    final cutoffDate = now.subtract(Duration(days: minimumNights));
    final cutoffStr = Time.dateToString(cutoffDate);

    final bookings =
        await (db.select(db.bookings)
              ..where((b) => b.deletedAt.isNull())
              ..where((b) => b.actualCheckout.isNull())
              ..where((b) => b.checkinDate.isSmallerOrEqualValue(cutoffStr)))
            .get();

    final result = <Booking>[];

    // ✅ تحسين أداء: batch lookup بدل N+1 — جلب كل التعديلات مرة واحدة
    final bookingIds = bookings.map((b) => b.id).toSet();
    final allSurcharges =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.bookingLocalId.isIn(bookingIds))
              ..where(
                (a) => a.adjustmentType.equals(AdjustmentType.surcharge.value),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();
    final surchargeBookingIds = allSurcharges
        .map((a) => a.bookingLocalId)
        .whereType<int>()
        .toSet();

    for (final booking in bookings) {
      if (!surchargeBookingIds.contains(booking.id)) {
        result.add(booking);
      }
    }

    return result;
  }

  Future<LostRevenueReport> generateLostRevenueReport({
    String? fromHotelDay,
    String? toHotelDay,
  }) async {
    final query = db.select(db.bookingPriceAdjustments)
      ..where((a) => a.deletedAt.isNull());

    if (fromHotelDay != null) {
      query.where(
        (a) => a.effectiveHotelDay.isBiggerOrEqualValue(fromHotelDay),
      );
    }
    if (toHotelDay != null) {
      query.where((a) => a.effectiveHotelDay.isSmallerOrEqualValue(toHotelDay));
    }

    final adjustments = await query.get();

    final bookingIds = adjustments
        .map((a) => a.bookingLocalId)
        .whereType<int>()
        .toSet();

    double totalPotentialRevenue = 0;
    double totalActualRevenue = 0;
    double totalLostRevenue = 0;
    double totalGainedRevenue = 0;
    final bookingDetails = <BookingLostRevenue>[];

    // ✅ تحسين أداء: batch lookup بدل N+1 — جلب كل الحجوزات والغرف والليالي مرة واحدة
    final bookingList = await (db.select(
      db.bookings,
    )..where((b) => b.id.isIn(bookingIds))).get();
    final bookingMap = {for (final b in bookingList) b.id: b};

    final roomNumbers = bookingList.map((b) => b.roomNumber).toSet();
    final roomList = await (db.select(
      db.rooms,
    )..where((r) => r.roomNumber.isIn(roomNumbers))).get();
    final roomMap = {for (final r in roomList) r.roomNumber: r};

    final nightsList = await (db.select(
      db.bookingNights,
    )..where((n) => n.bookingLocalId.isIn(bookingIds))).get();
    final nightsMap = <int, List<BookingNight>>{};
    for (final night in nightsList) {
      nightsMap.putIfAbsent(night.bookingLocalId, () => []).add(night);
    }

    for (final bookingId in bookingIds) {
      final booking = bookingMap[bookingId];
      if (booking == null) {
        continue;
      }

      final room = roomMap[booking.roomNumber];
      if (room == null) {
        continue;
      }

      final nights = nightsMap[bookingId] ?? const [];

      final bookingAdjustments = adjustments
          .where((a) => a.bookingLocalId == bookingId)
          .toList();

      final double potentialRevenue = nights.length * room.price;
      final double actualRevenue = nights.fold<double>(
        0,
        (sum, n) => sum + n.nightlyRate,
      );
      double lostRevenue = 0;
      double gainedRevenue = 0;

      final adjustmentSummaries = <AdjustmentSummary>[];

      for (final adj in bookingAdjustments) {
        final effectiveDate = DateTime.parse(adj.effectiveHotelDay);
        final endDate = adj.endHotelDay != null
            ? DateTime.parse(adj.endHotelDay!)
            : null;

        int nightsAffected = 0;
        for (final night in nights) {
          final nightDate = DateTime.parse(night.hotelDayKey);
          if (!nightDate.isBefore(effectiveDate) &&
              (endDate == null || !nightDate.isAfter(endDate))) {
            nightsAffected++;
          }
        }

        final type = AdjustmentType.fromValue(adj.adjustmentType ?? 0);
        final double signedAmount = adj.amount;
        final double impact = type == AdjustmentType.discount
            ? -signedAmount * nightsAffected
            : signedAmount * nightsAffected;

        if (type == AdjustmentType.discount) {
          lostRevenue += signedAmount * nightsAffected;
        } else {
          gainedRevenue += signedAmount * nightsAffected;
        }

        adjustmentSummaries.add(
          AdjustmentSummary(
            uuid: adj.localUuid,
            type: type,
            amount: adj.amount,
            effectiveHotelDay: adj.effectiveHotelDay,
            endHotelDay: adj.endHotelDay,
            nightsAffected: nightsAffected,
            totalImpact: impact,
          ),
        );
      }

      totalPotentialRevenue += potentialRevenue;
      totalActualRevenue += actualRevenue;
      totalLostRevenue += lostRevenue;
      totalGainedRevenue += gainedRevenue;

      bookingDetails.add(
        BookingLostRevenue(
          bookingId: bookingId,
          guestName: booking.guestName,
          roomNumber: booking.roomNumber,
          potentialRevenue: potentialRevenue,
          actualRevenue: actualRevenue,
          lostRevenue: lostRevenue,
          gainedRevenue: gainedRevenue,
          adjustments: adjustmentSummaries,
        ),
      );
    }

    return LostRevenueReport(
      totalPotentialRevenue: totalPotentialRevenue,
      totalActualRevenue: totalActualRevenue,
      totalLostRevenue: totalLostRevenue,
      totalGainedRevenue: totalGainedRevenue,
      bookingDetails: bookingDetails,
    );
  }

  Stream<List<BookingPriceAdjustment>> watchActiveAdjustments(
    String bookingLocalUuid,
  ) {
    return (db.select(db.bookingPriceAdjustments)
          ..where((a) => a.bookingLocalUuid.equals(bookingLocalUuid))
          ..where((a) => a.isActive.equals(true))
          ..where((a) => a.deletedAt.isNull())
          ..orderBy([(a) => OrderingTerm.asc(a.effectiveHotelDay)]))
        .watch()
        .map(
          (rows) => rows.map(_normalizedAdjustment).toList(growable: false),
        );
  }
}
