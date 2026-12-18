import 'dart:async';

import 'package:drift/drift.dart';

import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/id.dart';
import '../utils/time.dart';
import 'auto_backup_manager.dart';
import 'booking_derived_fields_service.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import 'stay_balance_calculator.dart';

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

  // ════════════════════════════════════════════════════════════════
  // ✅ التفاوض على سعر الغرفة من شاشة الدفع (قاعدة العمل 2026-11-01)
  // ════════════════════════════════════════════════════════════════

  /// أقصى زيادة تفاوضية فوق سعر الغرفة الأصلي لكل ليلة.
  /// مثال: غرفة 20,000 → الحد الأقصى لليلة 25,000.
  static const int maxNegotiatedPerNightIncrease = 5000;

  /// علامة سبب موحّدة تميّز تعديلات التفاوض القادمة من شاشة الدفع
  /// (تُستخدم لنافذة منع التكرار — لا تمسّ مسار شاشة إدارة الضيوف).
  static const String negotiatedRateReason = 'تفاوض سعر الغرفة من شاشة الدفع';

  /// نافذة (ثوانٍ) تعامَل فيها الطلبات المتطابقة كضغطة مكررة واحدة.
  static const int _negotiationDedupeWindowSec = 10;

  /// عمليات تفاوض جارية (قفل لكل حجز) — يمنع التسجيل المزدوج عند
  /// الضغط المتكرر أو الاستدعاء المتزامن لنفس الحجز.
  static final Map<String, Future<BookingPriceAdjustment>>
  _negotiationInFlight = {};

  /// يطبّق زيادة تفاوضية على سعر الليلة لكل ليالي الحجز — مسار
  /// «التفاوض على سعر الغرفة» من شاشة الدفع.
  ///
  /// القواعد:
  ///   • [amount] يدخله المستخدم المخوّل يدوياً (قيمة الزيادة المتفق
  ///     عليها لكل ليلة) — ليس مشتقاً من مبلغ الدفعة.
  ///   • سقف صارم: الزيادة + مجموع الزيادات النشطة (per_night) لا
  ///     تتجاوز [maxNegotiatedPerNightIncrease] فوق السعر الأصلي/ليلة.
  ///     للتعديلات الأكبر يبقى مسار شاشة إدارة الضيوف كما هو بلا سقف.
  ///   • تسري من يوم الدخول الفندقي وبلا تاريخ نهاية → كل ليالي الحجز
  ///     الحالية وأي ليلة تُضاف لاحقاً (بعد 14:01) تُسعَّر بالسعر المتفاوض.
  ///   • التعديل مالي فقط: لا يمسّ تاريخ المغادرة ولا عدد الليالي ولا
  ///     ينشئ دفعات — الدفعة تُسجّل منفصلة بمعاملة شاشة الدفع.
  ///   • المصدر الكنوني للسعر هو هذا السجل (booking_price_adjustments)
  ///     وليس قيم صفوف الليالي — لذا يصمد أمام أي إعادة تحديث لاحقة.
  ///
  /// يرمي [ArgumentError] عند قيمة خارج (0, 5000]، و[StateError] عند
  /// تجاوز السقف المجمّع أو عدم وجود الحجز.
  Future<BookingPriceAdjustment> applyNegotiatedRateIncrease({
    required String bookingLocalUuid,
    required int amount,
    required String appliedBy,
    String? reason,
  }) {
    // ضغطة متكررة/استدعاء متزامن لنفس الحجز → نفس النتيجة، بلا سجل مكرر
    final inFlight = _negotiationInFlight[bookingLocalUuid];
    if (inFlight != null) {
      return inFlight;
    }

    final future = _applyNegotiatedRateIncreaseImpl(
      bookingLocalUuid: bookingLocalUuid,
      amount: amount,
      appliedBy: appliedBy,
      reason: reason,
    );
    _negotiationInFlight[bookingLocalUuid] = future;
    // ✅ تنظيف صامت لا يسرّب أخطاء التنفيذ إلى الـ zone كخطأ غير معالَج
    // (المستدعي يرى الخطأ عبر future نفسه — expectLater/try-catch الشاشة).
    // ⚠️ جسم الكتلة إلزامي: Map.remove يُعيد الـ Future المحذوف، ولو أُعيد
    // من whenComplete كـ arrow لسلسلت خطأه على هذه السلسلة غير المنتظرة.
    unawaited(
      future.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        _negotiationInFlight.remove(bookingLocalUuid);
      }),
    );
    return future;
  }

  /// @visibleForTesting — يفرّغ أقفال التفاوض الجارية بين الاختبارات
  /// (الخريطة static وتُشارك عبر نسخ قاعدة البيانات المؤقتة).
  static void debugClearNegotiationGuardsForTest() {
    _negotiationInFlight.clear();
  }

  Future<BookingPriceAdjustment> _applyNegotiatedRateIncreaseImpl({
    required String bookingLocalUuid,
    required int amount,
    required String appliedBy,
    String? reason,
  }) async {
    if (amount <= 0) {
      throw ArgumentError('قيمة الزيادة يجب أن تكون أكبر من صفر');
    }
    if (amount > maxNegotiatedPerNightIncrease) {
      throw ArgumentError(
        'الزيادة التفاوضية لا يجوز أن تتجاوز $maxNegotiatedPerNightIncrease '
        'ريال فوق سعر الغرفة الأصلي لكل ليلة (المُدخل: $amount)',
      );
    }

    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.localUuid.equals(bookingLocalUuid))).getSingleOrNull();
    if (booking == null) {
      throw StateError('Booking not found: $bookingLocalUuid');
    }

    final now = Time.nowEpoch();

    // ─── نافذة منع التكرار: نفس الزيادة لنفس الحجز خلال ثوانٍ قليلة
    // تُعامَل كضغطة مكررة واحدة (تُعيد السجل الموجود نفسه).
    final recentDuplicate =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.bookingLocalUuid.equals(bookingLocalUuid))
              ..where(
                (a) => a.adjustmentType.equals(AdjustmentType.surcharge.value),
              )
              ..where(
                (a) => a.adjustmentMode.equals(AdjustmentMode.perNight.value),
              )
              ..where((a) => a.amount.equals(amount.toDouble()))
              ..where((a) => a.reason.equals(negotiatedRateReason))
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull())
              ..where(
                (a) => a.createdAt.isBiggerOrEqualValue(
                  now - _negotiationDedupeWindowSec,
                ),
              )
              ..limit(1))
            .get();
    if (recentDuplicate.isNotEmpty) {
      dlog(() => '♻️ تكرار تفاوض خلال النافذة — إعادة السجل الموجود');
      return recentDuplicate.first;
    }

    // ─── سقف السعر الكلّي: (زيادات per_night النشطة + المُدخلة) ≤ 5000
    // فوق السعر الأصلي — أي سعر الليلة النهائي لا يتجاوز الأصلي + 5000.
    final existingPerNight = await _sumActivePerNightSurcharges(
      bookingLocalUuid,
    );
    if (existingPerNight + amount > maxNegotiatedPerNightIncrease) {
      throw StateError(
        'سعر الليلة النهائي يتجاوز الحد — الزيادات النشطة '
        '($existingPerNight) + المُدخل ($amount) = '
        '${existingPerNight + amount} > $maxNegotiatedPerNightIncrease. '
        'للتعديلات الأكبر استخدم شاشة إدارة الضيوف في الإعدادات',
      );
    }

    // تسري من يوم الدخول الفندقي (أول ليلة) وبلا نهاية: كل ليالي الحجز
    final checkin = DateTime.tryParse(booking.checkinDate);
    final effectiveHotelDay = checkin != null
        ? HotelTimeEngine.getHotelDayKey(dateTime: checkin)
        : HotelTimeEngine.getHotelDayKey();

    return _createAdjustment(
      booking: booking,
      amount: amount,
      type: AdjustmentType.surcharge,
      mode: AdjustmentMode.perNight,
      effectiveHotelDay: effectiveHotelDay,
      endHotelDay: null,
      reason: reason ?? negotiatedRateReason,
      appliedBy: appliedBy,
      appliedAt: now,
    );
  }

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

    final room = await (db.select(
      db.rooms,
    )..where((r) => r.roomNumber.equals(booking.roomNumber))).getSingleOrNull();
    if (room == null) {
      throw StateError('Room not found: ${booking.roomNumber}');
    }

    final compactUuid = booking.localUuid.replaceAll('-', '');
    final uuidVariants = <String>{
      booking.localUuid,
      if (compactUuid.isNotEmpty) compactUuid,
    }.toList(growable: false);

    final nights =
        await (db.select(db.bookingNights)
              ..where(
                (n) =>
                    n.bookingLocalId.equals(bookingId) |
                    n.bookingUuidCache.isIn(uuidVariants),
              )
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => OrderingTerm.asc(n.hotelDayKey)]))
            .get();

    final effectiveDate = DateTime.parse(effectiveHotelDay);
    final endDate = endHotelDay != null ? DateTime.parse(endHotelDay) : null;

    double originalTotal = 0;
    double adjustedTotal = 0;
    int nightsAffected = 0;
    final breakdown = <NightBreakdown>[];

    // إذا لم تكن سجلات الليالي مبنية بعد، نشتق الليالي بقاعدة الساعة 14:00 (Time.nightsWithCutoff)
    final List<({String hotelDayKey, double nightlyRate})> effectiveNights;
    if (nights.isNotEmpty) {
      effectiveNights = nights
          .map((n) => (hotelDayKey: n.hotelDayKey, nightlyRate: n.nightlyRate))
          .toList(growable: false);
    } else {
      final checkin =
          DateTime.tryParse(booking.checkinDate) ?? DateTime.now();
      final endInstant =
          DateTime.tryParse(
            booking.actualCheckout ?? booking.checkoutDate ?? '',
          ) ??
          DateTime.now();
      final count = Time.nightsWithCutoff(checkin, checkout: endInstant);
      final firstHotelDay = HotelTimeEngine.getHotelDay(checkin);
      effectiveNights = List.generate(count, (i) {
        final day = firstHotelDay.add(Duration(days: i));
        return (hotelDayKey: Time.dateToString(day), nightlyRate: room.price);
      });
    }

    final nightsInRange = effectiveNights.where((night) {
      final nightDate = DateTime.parse(night.hotelDayKey);
      return !nightDate.isBefore(effectiveDate) &&
          (endDate == null || !nightDate.isAfter(endDate));
    }).toList();

    for (final night in effectiveNights) {
      final nightDate = DateTime.parse(night.hotelDayKey);
      final isInRange =
          !nightDate.isBefore(effectiveDate) &&
          (endDate == null || !nightDate.isAfter(endDate));

      final double baseRate = night.nightlyRate;
      double adjustmentAmount = 0;
      double finalRate = baseRate;

      if (isInRange) {
        adjustmentAmount = _calculateAdjustmentAmount(
          baseRate: baseRate,
          amount: amount,
          type: type,
          mode: mode,
          totalNights: nightsInRange.length,
        );
        final minAllowedRate = baseRate > 0 ? 0.01 : 0.0;
        finalRate = (baseRate + adjustmentAmount).clamp(
          minAllowedRate,
          baseRate * 3,
        );
        nightsAffected++;
      }

      originalTotal += baseRate;
      adjustedTotal += finalRate;

      breakdown.add(
        NightBreakdown(
          hotelDayKey: night.hotelDayKey,
          baseRate: baseRate,
          adjustment: adjustmentAmount,
          finalRate: finalRate,
        ),
      );
    }

    return AdjustmentPreview(
      originalTotal: originalTotal,
      adjustedTotal: adjustedTotal,
      difference: adjustedTotal - originalTotal,
      nightsAffected: nightsAffected,
      nightlyBreakdown: breakdown,
    );
  }

  double _calculateAdjustmentAmount({
    required double baseRate,
    required int amount,
    required AdjustmentType type,
    required AdjustmentMode mode,
    required int totalNights,
  }) {
    final sign = type == AdjustmentType.discount ? -1.0 : 1.0;

    switch (mode) {
      case AdjustmentMode.perNight:
        return sign * amount.toDouble();
      case AdjustmentMode.total:
        if (totalNights <= 0) {
          return 0;
        }
        return sign * (amount.toDouble() / totalNights);
    }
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

  Future<BookingPriceAdjustment> applyTemporaryAdjustment({
    required String bookingLocalUuid,
    required int amount,
    required AdjustmentType type,
    required String effectiveHotelDay,
    String? endHotelDay,
    String? reason,
    String? appliedBy,
    AdjustmentMode mode = AdjustmentMode.perNight,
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

    return _createAdjustment(
      booking: booking,
      amount: amount,
      type: type,
      mode: mode,
      effectiveHotelDay: effectiveHotelDay,
      endHotelDay: endHotelDay,
      reason: reason,
      appliedBy: appliedBy,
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
    final room = await (db.select(db.rooms)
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
    final recordedCheckout = (booking.actualCheckout != null &&
            booking.actualCheckout!.isNotEmpty)
        ? DateTime.tryParse(booking.actualCheckout!)
        : null;
    final manualCheckout = (booking.checkoutDate != null &&
            booking.checkoutDate!.isNotEmpty)
        ? DateTime.tryParse(booking.checkoutDate!)
        : null;
    final now = DateTime.now();
    final distributionEnd = recordedCheckout != null &&
            !recordedCheckout.isAfter(now)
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

    final actives = await (db.select(db.bookingPriceAdjustments)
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
      manualHotelDay:
          manualCheckout == null ? null : hotelDayDate(manualCheckout),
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
  ({Map<String, int> perNight, Map<String, int> total})
  _legacyDiscountShares({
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
    final toDay = distributionEnd.isBefore(fromDay)
        ? fromDay
        : distributionEnd;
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
        final rangeStart = effOnly.isBefore(checkinDay)
            ? checkinDay
            : effOnly;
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


  /// النواة المشتركة لإنشاء سجل تعديل سعر: تعبئة كل الأعمدة الإلزامية،
  /// تسجيل Outbox للمزامنة، إعادة تسعير الليالي، والنسخ الاحتياطي.
  /// يستخدمها مسار شاشة إدارة الضيوف (applyTemporaryAdjustment) ومسار
  /// التفاوض من شاشة الدفع (applyNegotiatedRateIncrease) معاً.
  Future<BookingPriceAdjustment> _createAdjustment({
    required Booking booking,
    required int amount,
    required AdjustmentType type,
    required AdjustmentMode mode,
    required String effectiveHotelDay,
    required String? endHotelDay,
    required String? reason,
    required String? appliedBy,
    int? appliedAt,
  }) async {
    final bookingLocalUuid = booking.localUuid;
    final now = Time.nowEpoch();
    final uuid = IdGen.uuid();

    // ✅ قاعدة «لا ليالٍ مجانية» (تأكيد المالك 2026-11-23): منع عند
    // الإدخال — رفض أي خصم يصفّر ليلة داخل نطاقه برسالة صريحة.
    await _assertNoFreeNights(
      booking: booking,
      amount: amount,
      type: type,
      mode: mode,
      effectiveHotelDay: effectiveHotelDay,
      endHotelDay: endHotelDay,
    );

    final adjustment = BookingPriceAdjustmentsCompanion(
      localUuid: Value(uuid),
      bookingLocalUuid: Value(bookingLocalUuid),
      bookingLocalId: Value(booking.id),
      roomNumber: Value(booking.roomNumber),
      adjustmentType: Value(type.value),
      adjustmentMode: Value(mode.value),
      amount: Value(amount.toDouble()),
      effectiveHotelDay: Value(effectiveHotelDay),
      endHotelDay: Value(endHotelDay),
      isActive: const Value(true),
      reason: Value(reason),
      appliedBy: Value(appliedBy),
      appliedAt: appliedAt != null ? Value(appliedAt) : const Value.absent(),
      createdAt: Value(now),
      updatedAt: Value(now),
      lastModified: Value(now),
    );

    await db.into(db.bookingPriceAdjustments).insert(adjustment);

    // إنشاء outbox entry للمزامنة
    final outboxDao = OutboxDao(db);
    await outboxDao.merge(
      entity: 'booking_price_adjustments',
      op: 'create',
      localUuid: uuid,
      payload: {
        'bookingLocalUuid': bookingLocalUuid,
        'bookingLocalId': booking.id,
        'roomNumber': booking.roomNumber,
        'adjustmentType': type.value,
        'adjustmentMode': mode.value,
        'amount': amount.toDouble(),
        'effectiveHotelDay': effectiveHotelDay,
        'endHotelDay': endHotelDay,
        'isActive': true,
        'reason': reason,
        'appliedBy': appliedBy,
        'appliedAt': appliedAt,
      },
      clientTs: now,
    );

    await _recalculateBookingNights(booking.id);

    await AutoBackupManager.instance.onDataChange(
      'booking_price_adjustments',
      'INSERT',
      recordData: adjustment.toColumns(false),
    );

    final result = await (db.select(
      db.bookingPriceAdjustments,
    )..where((a) => a.localUuid.equals(uuid))).getSingle();

    dlog(() => '✅ تم تطبيق تعديل السعر: $uuid للحجز $bookingLocalUuid');

    return result;
  }

  /// تعديل سجل تخفيض/زيادة نشط مع الحفاظ على UUID وسجل المزامنة.
  /// لا يسمح بتعديل سجل منتهي أو محذوف حتى لا تتغير الحسابات التاريخية بصمت.
  Future<void> updateAdjustment({
    required String adjustmentUuid,
    required int amount,
    required AdjustmentMode mode,
    required String effectiveHotelDay,
    String? updatedBy,
  }) async {
    validateAdjustmentInput(
      amount: amount,
      effectiveHotelDay: effectiveHotelDay,
    );
    final now = Time.nowEpoch();

    final update = await db.transaction(() async {
      final adjustment =
          await (db.select(db.bookingPriceAdjustments)
                ..where((a) => a.localUuid.equals(adjustmentUuid))
                ..where((a) => a.deletedAt.isNull()))
              .getSingleOrNull();
      if (adjustment == null) {
        throw StateError('Adjustment not found: $adjustmentUuid');
      }
      final today = HotelTimeEngine.getHotelDayKey();
      if (!adjustment.isActive ||
          (adjustment.endHotelDay != null &&
              adjustment.endHotelDay!.isNotEmpty &&
              adjustment.endHotelDay!.compareTo(today) < 0)) {
        throw StateError('لا يمكن تعديل تعديل سعري منتهي');
      }

      final isNegotiatedRateSurcharge =
          adjustment.reason == negotiatedRateReason &&
          adjustment.adjustmentType == AdjustmentType.surcharge.value;
      if (isNegotiatedRateSurcharge) {
        if (mode != AdjustmentMode.perNight) {
          throw ArgumentError('الزيادة التفاوضية يجب أن تبقى محسوبة لكل ليلة');
        }
        if (amount > maxNegotiatedPerNightIncrease) {
          throw ArgumentError(
            'الزيادة التفاوضية لا يجوز أن تتجاوز '
            '$maxNegotiatedPerNightIncrease ريال لكل ليلة',
          );
        }

        final otherPerNightSurcharges = await _sumActivePerNightSurcharges(
          adjustment.bookingLocalUuid,
          excludingAdjustmentUuid: adjustment.localUuid,
        );
        final proposedTotal = otherPerNightSurcharges + amount;
        if (proposedTotal > maxNegotiatedPerNightIncrease) {
          throw StateError(
            'مجموع الزيادات النشطة لكل ليلة يتجاوز الحد '
            '($proposedTotal > $maxNegotiatedPerNightIncrease ريال)',
          );
        }
      }

      // ✅ قاعدة «لا ليالٍ مجانية» (تأكيد المالك 2026-11-23): منع عند
      // الإدخال في مسار التعديل أيضاً — التحقق بالقيم الجديدة مع استثناء
      // التعديل القديم من الحساب (سيُستبدل).
      final linkedBooking = await (db.select(
            db.bookings,
          )..where((b) => b.localUuid.equals(adjustment.bookingLocalUuid)))
          .getSingleOrNull();
      if (linkedBooking != null) {
        await _assertNoFreeNights(
          booking: linkedBooking,
          amount: amount,
          type: AdjustmentType.fromValue(adjustment.adjustmentType ?? 0),
          mode: mode,
          effectiveHotelDay: effectiveHotelDay,
          endHotelDay: adjustment.endHotelDay,
          excludingAdjustmentUuid: adjustment.localUuid,
        );
      }

      final update = BookingPriceAdjustmentsCompanion(
        amount: Value(amount.toDouble()),
        adjustmentMode: Value(mode.value),
        effectiveHotelDay: Value(effectiveHotelDay),
        updatedAt: Value(now),
        lastModified: Value(now),
        version: Value(adjustment.version + 1),
        appliedBy: updatedBy == null ? const Value.absent() : Value(updatedBy),
      );
      await (db.update(
        db.bookingPriceAdjustments,
      )..where((a) => a.localUuid.equals(adjustmentUuid))).write(update);
      await OutboxDao(db).merge(
        entity: 'booking_price_adjustments',
        op: 'update',
        localUuid: adjustmentUuid,
        payload: {
          'amount': amount.toDouble(),
          'adjustmentMode': mode.value,
          'effectiveHotelDay': effectiveHotelDay,
          'updatedBy': updatedBy,
        },
        clientTs: now,
      );
      if (adjustment.bookingLocalId != null) {
        await _recalculateBookingNights(adjustment.bookingLocalId!);
      }
      return update;
    });
    await AutoBackupManager.instance.onDataChange(
      'booking_price_adjustments',
      'UPDATE',
      recordData: update.toColumns(false),
    );
  }

  Future<void> cancelAdjustment({
    required String adjustmentUuid,
    String? cancelledBy,
  }) async {
    final adjustment = await (db.select(
      db.bookingPriceAdjustments,
    )..where((a) => a.localUuid.equals(adjustmentUuid))).getSingleOrNull();
    if (adjustment == null) {
      throw StateError('Adjustment not found: $adjustmentUuid');
    }

    final now = Time.nowEpoch();
    final nowIso = DateTime.now().toUtc().toIso8601String();

    // ─── الإنهاء الذكي: حصر التخفيض بالليالي السابقة فقط ───
    // بدلاً من تعطيل التخفيض بالكامل (isActive=false) مما يُزيله من
    // كل الليالي بما فيها القديمة، نضع endHotelDay = أمس (اليوم الفندقي السابق).
    // بهذا الشكل:
    //   • الليالي السابقة → تبقى بالسعر المخفّض (سبق احتسابها)
    //   • ليلة اليوم والقادمة → السعر الكامل
    //
    // ملاحظة: نضع أمس وليس اليوم لأن _isWithinRange يستخدم isAfter
    // (تضميني على كلا الطرفين)، فلو وضعنا اليوم ستُحسب ليلة اليوم
    // كمخفّضة وهذا خطأ لأن المستخدم أنهى التخفيض بنفس اليوم.
    final todayHotelDay = HotelTimeEngine.getHotelDayKey();
    final yesterdayHotelDay = Time.dateToString(
      DateTime.parse(todayHotelDay).subtract(const Duration(days: 1)),
    );

    // لا يجوز أن يكون endHotelDay قبل effectiveHotelDay
    final effectiveStart = adjustment.effectiveHotelDay;
    final String? effectiveEnd;
    if (yesterdayHotelDay.compareTo(effectiveStart) < 0) {
      // التخفيض لم يبدأ بعد أو بدأ اليوم → لا ليالي مخفّضة
      effectiveEnd = null; // سنتعامل معه بالتعطيل الكامل أدناه
    } else if (adjustment.endHotelDay != null &&
        adjustment.endHotelDay!.isNotEmpty &&
        adjustment.endHotelDay!.compareTo(yesterdayHotelDay) < 0) {
      // endHotelDay مُحدد مسبقاً وأقل من أمس → نحترمه
      effectiveEnd = adjustment.endHotelDay;
    } else {
      effectiveEnd = yesterdayHotelDay;
    }

    // إذا لم يتبقَّ أي ليلة مخفّضة → نعطّل التخفيض بالكامل
    final bool fullyCancelled =
        effectiveEnd == null ||
        // ignore: dead_null_aware_expression
        effectiveEnd.compareTo(effectiveStart ?? '') < 0;

    final update = BookingPriceAdjustmentsCompanion(
      isActive: Value(!fullyCancelled),
      endHotelDay: Value(effectiveEnd),
      cancelledAt: Value(nowIso),
      cancelledBy: Value(cancelledBy),
      updatedAt: Value(now),
      lastModified: Value(now),
      version: Value(adjustment.version + 1),
    );

    await (db.update(
      db.bookingPriceAdjustments,
    )..where((a) => a.localUuid.equals(adjustmentUuid))).write(update);

    // إنشاء outbox entry للمزامنة
    final outboxDao = OutboxDao(db);
    await outboxDao.merge(
      entity: 'booking_price_adjustments',
      op: 'update',
      localUuid: adjustmentUuid,
      payload: {
        'isActive': !fullyCancelled,
        'endHotelDay': effectiveEnd,
        'cancelledAt': nowIso,
        'cancelledBy': cancelledBy,
      },
      clientTs: now,
    );

    if (adjustment.bookingLocalId != null) {
      await _recalculateBookingNights(adjustment.bookingLocalId!);
    }

    await AutoBackupManager.instance.onDataChange(
      'booking_price_adjustments',
      'UPDATE',
      recordData: update.toColumns(false),
    );

    dlog(
      () => '⏹️ تم إنهاء تعديل السعر: $adjustmentUuid (ساري حتى $effectiveEnd)',
    );
  }

  Future<List<BookingPriceAdjustment>> getActiveAdjustments(
    String bookingLocalUuid,
  ) async {
    return (db.select(db.bookingPriceAdjustments)
          ..where((a) => a.bookingLocalUuid.equals(bookingLocalUuid))
          ..where((a) => a.isActive.equals(true))
          ..where((a) => a.deletedAt.isNull())
          ..orderBy([(a) => OrderingTerm.asc(a.effectiveHotelDay)]))
        .get();
  }

  Future<List<BookingPriceAdjustment>> getAllAdjustments(
    String bookingLocalUuid,
  ) async {
    return (db.select(db.bookingPriceAdjustments)
          ..where((a) => a.bookingLocalUuid.equals(bookingLocalUuid))
          ..where((a) => a.deletedAt.isNull())
          ..orderBy([(a) => OrderingTerm.desc(a.createdAt)]))
        .get();
  }

  /// نقل تعديلات السعر إلى غرفة جديدة عند نقل الضيف.
  ///
  /// يُحدّث roomNumber في جميع التعديلات النشطة المرتبطة بالحجز
  /// وينشئ outbox entries للمزامنة.
  ///
  /// **لماذا هذا مهم؟**
  /// `_fetchActiveAdjustments` في `EnhancedBookingCalculationService` تتحقق
  /// أن `adj.roomNumber == booking.roomNumber`. بدون هذا التحديث ستُتجاهل
  /// التعديلات بعد النقل ولن تُطبَّق على الحساب.
  Future<void> transferAdjustmentsToRoom({
    required int bookingId,
    required String newRoomNumber,
  }) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    final compactUuid = (booking?.localUuid ?? '').replaceAll('-', '');
    final uuidVariants = <String>{
      if (booking != null && booking.localUuid.isNotEmpty) booking.localUuid,
      if (compactUuid.isNotEmpty) compactUuid,
    }.toList(growable: false);

    final adjustments =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) => uuidVariants.isEmpty
                    ? a.bookingLocalId.equals(bookingId)
                    : (a.bookingLocalId.equals(bookingId) |
                          a.bookingLocalUuid.isIn(uuidVariants) |
                          a.bookingUuid.isIn(uuidVariants)),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();

    if (adjustments.isEmpty) {
      return;
    }

    final now = Time.nowEpoch();

    // ✅ تحسين أداء: تحديث جميع التعديلات في معاملة واحدة + mergeBatch
    // سابقاً: N × (update + merge) = 2N معاملة منفصلة
    // الآن: 1 معاملة للتحديث + 1 معاملة لـ mergeBatch = 2 معاملة فقط
    await db.transaction(() async {
      for (final adj in adjustments) {
        await (db.update(
          db.bookingPriceAdjustments,
        )..where((a) => a.localUuid.equals(adj.localUuid))).write(
          BookingPriceAdjustmentsCompanion(
            bookingLocalId: Value(bookingId),
            roomNumber: Value(newRoomNumber),
            updatedAt: Value(now),
            lastModified: Value(now),
            version: Value(adj.version + 1),
          ),
        );
      }
    });

    final outboxDao = OutboxDao(db);
    await outboxDao.mergeBatch(
      adjustments
          .map(
            (adj) => <String, dynamic>{
              'entity': 'booking_price_adjustments',
              'op': 'update',
              'localUuid': adj.localUuid,
              'payload': <String, dynamic>{'roomNumber': newRoomNumber},
              'clientTs': now,
            },
          )
          .toList(),
    );

    dlog(
      () =>
          'تم نقل ${adjustments.length} تعديل(ات) سعر للغرفة $newRoomNumber للحجز #$bookingId',
    );
  }

  Future<void> _recalculateBookingNights(
    int bookingId, {
    bool enqueueOutbox = true,
  }) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) {
      return;
    }

    await BookingDerivedFieldsService(db).refreshForBooking(
      booking,
      forceRebuild: true,
      enqueueOutbox: enqueueOutbox,
    );

    dlog(() => '🔄 تم إعادة حساب الحجز #$bookingId');
  }

  Future<void> recalculateAfterSync(int bookingId) async {
    await _recalculateBookingNights(bookingId, enqueueOutbox: false);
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

    // ✅ تحسين أداء: batch lookup بدل N+1 — جلب كل التعديلات مرة واحدة مع دعم UUID
    final bookingIds = bookings.map((b) => b.id).toSet();
    final bookingUuidToId = <String, int>{};
    for (final b in bookings) {
      final u = b.localUuid.trim();
      if (u.isNotEmpty) {
        bookingUuidToId[u] = b.id;
        bookingUuidToId[u.replaceAll('-', '')] = b.id;
      }
    }
    final uuidKeys = bookingUuidToId.keys.toList(growable: false);
    final allSurcharges =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) => uuidKeys.isEmpty
                    ? a.bookingLocalId.isIn(bookingIds)
                    : (a.bookingLocalId.isIn(bookingIds) |
                          a.bookingLocalUuid.isIn(uuidKeys) |
                          a.bookingUuid.isIn(uuidKeys)),
              )
              ..where(
                (a) => a.adjustmentType.equals(AdjustmentType.surcharge.value),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();
    final surchargeBookingIds = <int>{};
    for (final a in allSurcharges) {
      if (a.bookingLocalId != null && bookingIds.contains(a.bookingLocalId)) {
        surchargeBookingIds.add(a.bookingLocalId!);
      } else {
        final rawUuid = a.bookingLocalUuid.trim().isNotEmpty
            ? a.bookingLocalUuid.trim()
            : (a.bookingUuid ?? '').trim();
        final resolvedId =
            bookingUuidToId[rawUuid] ??
            bookingUuidToId[rawUuid.replaceAll('-', '')];
        if (resolvedId != null) {
          surchargeBookingIds.add(resolvedId);
        }
      }
    }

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

    final directBookingIds = adjustments
        .map((a) => a.bookingLocalId)
        .whereType<int>()
        .toSet();
    final adjustmentUuids = <String>{};
    for (final a in adjustments) {
      final u1 = a.bookingLocalUuid.trim();
      final u2 = (a.bookingUuid ?? '').trim();
      if (u1.isNotEmpty) {
        adjustmentUuids.add(u1);
        adjustmentUuids.add(u1.replaceAll('-', ''));
      }
      if (u2.isNotEmpty) {
        adjustmentUuids.add(u2);
        adjustmentUuids.add(u2.replaceAll('-', ''));
      }
    }

    double totalPotentialRevenue = 0;
    double totalActualRevenue = 0;
    double totalLostRevenue = 0;
    double totalGainedRevenue = 0;
    final bookingDetails = <BookingLostRevenue>[];

    // ✅ تحسين أداء: batch lookup بدل N+1 — جلب الحجوزات بـ id أو UUID
    final bookingList =
        await (db.select(db.bookings)..where(
              (b) => adjustmentUuids.isEmpty
                  ? b.id.isIn(directBookingIds)
                  : (b.id.isIn(directBookingIds) |
                        b.localUuid.isIn(adjustmentUuids)),
            ))
            .get();
    final bookingMap = {for (final b in bookingList) b.id: b};
    final bookingIdByUuid = <String, int>{};
    final bookingUuidVariants = <String>{};
    for (final b in bookingList) {
      final u = b.localUuid.trim();
      if (u.isNotEmpty) {
        bookingIdByUuid[u] = b.id;
        bookingIdByUuid[u.replaceAll('-', '')] = b.id;
        bookingUuidVariants.add(u);
        bookingUuidVariants.add(u.replaceAll('-', ''));
      }
    }

    int? resolveAdjustmentBookingId(BookingPriceAdjustment a) {
      if (a.bookingLocalId != null &&
          bookingMap.containsKey(a.bookingLocalId)) {
        return a.bookingLocalId;
      }
      final raw = a.bookingLocalUuid.trim().isNotEmpty
          ? a.bookingLocalUuid.trim()
          : (a.bookingUuid ?? '').trim();
      if (raw.isEmpty) return a.bookingLocalId;
      return bookingIdByUuid[raw] ??
          bookingIdByUuid[raw.replaceAll('-', '')] ??
          a.bookingLocalId;
    }

    final bookingIds = bookingMap.keys.toSet();

    final roomNumbers = bookingList.map((b) => b.roomNumber).toSet();
    final roomList = await (db.select(
      db.rooms,
    )..where((r) => r.roomNumber.isIn(roomNumbers))).get();
    final roomMap = {for (final r in roomList) r.roomNumber: r};

    final nightsList =
        await (db.select(db.bookingNights)
              ..where(
                (n) => bookingUuidVariants.isEmpty
                    ? n.bookingLocalId.isIn(bookingIds)
                    : (n.bookingLocalId.isIn(bookingIds) |
                          n.bookingUuidCache.isIn(bookingUuidVariants)),
              )
              ..where((n) => n.deletedAt.isNull()))
            .get();
    final nightsMap = <int, List<BookingNight>>{};
    for (final night in nightsList) {
      var targetId = night.bookingLocalId;
      if (!bookingMap.containsKey(targetId)) {
        final rawUuid = (night.bookingUuidCache ?? '').trim();
        targetId =
            bookingIdByUuid[rawUuid] ??
            bookingIdByUuid[rawUuid.replaceAll('-', '')] ??
            targetId;
      }
      nightsMap.putIfAbsent(targetId, () => []).add(night);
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

      final storedNights = nightsMap[bookingId] ?? const [];
      final List<({String hotelDayKey, double rate})> effectiveNights;
      if (storedNights.isNotEmpty) {
        effectiveNights = storedNights
            .map(
              (n) => (
                hotelDayKey: n.hotelDayKey,
                rate: n.finalRate > 0 ? n.finalRate : n.nightlyRate,
              ),
            )
            .toList(growable: false);
      } else {
        final checkin = DateTime.tryParse(booking.checkinDate) ?? DateTime.now();
        final endInstant =
            DateTime.tryParse(
              booking.actualCheckout ?? booking.checkoutDate ?? '',
            ) ??
            DateTime.now();
        final count = Time.nightsWithCutoff(checkin, checkout: endInstant);
        final firstHotelDay = HotelTimeEngine.getHotelDay(checkin);
        effectiveNights = List.generate(count, (i) {
          final day = firstHotelDay.add(Duration(days: i));
          return (hotelDayKey: Time.dateToString(day), rate: room.price);
        });
      }

      final bookingAdjustments = adjustments
          .where((a) => resolveAdjustmentBookingId(a) == bookingId)
          .toList();

      final double potentialRevenue = effectiveNights.length * room.price;
      final double actualRevenue = effectiveNights.fold<double>(
        0,
        (sum, n) => sum + n.rate,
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
        for (final night in effectiveNights) {
          final nightDate = DateTime.parse(night.hotelDayKey);
          if (!nightDate.isBefore(effectiveDate) &&
              (endDate == null || !nightDate.isAfter(endDate))) {
            nightsAffected++;
          }
        }

        final type = AdjustmentType.fromValue(adj.adjustmentType ?? 0);
        final mode = AdjustmentMode.fromValue(adj.adjustmentMode);
        final double signedAmount = adj.amount;
        final double totalAdjustmentMagnitude = mode == AdjustmentMode.total
            ? (nightsAffected > 0 ? signedAmount : 0.0)
            : signedAmount * nightsAffected;
        final double impact = type == AdjustmentType.discount
            ? -totalAdjustmentMagnitude
            : totalAdjustmentMagnitude;

        if (type == AdjustmentType.discount) {
          lostRevenue += totalAdjustmentMagnitude;
        } else {
          gainedRevenue += totalAdjustmentMagnitude;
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
        .watch();
  }
}
