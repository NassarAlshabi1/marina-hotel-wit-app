import 'dart:async';

import 'package:drift/drift.dart';

import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/id.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import 'adapters/source.dart';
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

class NegotiatedRateAdjustmentResult {
  const NegotiatedRateAdjustmentResult({
    required this.adjustment,
    required this.isDuplicate,
  });

  final BookingPriceAdjustment adjustment;
  final bool isDuplicate;
}

class _NegotiationFlight {
  const _NegotiationFlight({required this.signature, required this.future});

  final String signature;
  final Future<NegotiatedRateAdjustmentResult> future;
}

class BookingPriceAdjustmentService {
  BookingPriceAdjustmentService(this.db, {this.derivedFieldsService});
  final AppDatabase db;
  final BookingDerivedFieldsService? derivedFieldsService;

  // ════════════════════════════════════════════════════════════════
  // ✅ التفاوض على سعر الغرفة من شاشة الدفع (قاعدة العمل 2026-11-01)
  // ════════════════════════════════════════════════════════════════

  /// سقفا التفاوض لكل ليلة؛ مسار إدارة الضيوف لا يتغير.
  static const int maxNegotiatedPerNightIncrease = 5000;
  static const int maxNegotiatedPerNightDecrease = 3000;

  /// علامة سبب موحّدة لتعديلات التفاوض من شاشة الدفع.
  static const String negotiatedRateReason = 'تفاوض سعر الغرفة من شاشة الدفع';

  /// نافذة (ثوانٍ) تعامَل فيها الطلبات المتطابقة كضغطة مكررة واحدة.
  static const int _negotiationDedupeWindowSec = 10;

  /// قفل لكل حجز؛ لا يعيد نتيجة عملية مختلفة بصمت.
  static final Map<String, _NegotiationFlight> _negotiationInFlight = {};

  /// توافق خلفي لمسار فائض الدفعة الذي يسمح بالزيادة فقط.
  Future<BookingPriceAdjustment> applyNegotiatedRateIncrease({
    required String bookingLocalUuid,
    required int amount,
    required String appliedBy,
    String? reason,
    DateTime? now,
  }) async => (await applyNegotiatedRateAdjustment(
    bookingLocalUuid: bookingLocalUuid,
    amount: amount,
    type: AdjustmentType.surcharge,
    appliedBy: appliedBy,
    reason: reason,
    now: now,
  )).adjustment;

  /// يطبّق زيادة أو تخفيضًا تفاوضيًا على سعر الليلة للحجز النشط فقط.
  /// الزيادة النشطة التراكمية لا تتجاوز 5,000، والتخفيض النشط التراكمي
  /// لا يتجاوز 3,000 ريال لكل ليلة. [now] يثبت لحظة الحساب بين المعاينة
  /// والحفظ كي لا يضيف إعادة التسعير ليلة عبر حد اليوم الفندقي.
  Future<NegotiatedRateAdjustmentResult> applyNegotiatedRateAdjustment({
    required String bookingLocalUuid,
    required int amount,
    required AdjustmentType type,
    required String appliedBy,
    String? reason,
    DateTime? now,
  }) {
    final normalizedReason = reason?.trim().isNotEmpty == true
        ? reason!.trim()
        : negotiatedRateReason;
    final signature = '${type.value}|$amount|$normalizedReason';
    final inFlight = _negotiationInFlight[bookingLocalUuid];
    if (inFlight != null) {
      if (inFlight.signature != signature) {
        throw StateError('يوجد تفاوض آخر قيد الحفظ لهذا الحجز');
      }
      return inFlight.future.then(
        (result) => NegotiatedRateAdjustmentResult(
          adjustment: result.adjustment,
          isDuplicate: true,
        ),
      );
    }

    final future = _applyNegotiatedRateAdjustmentImpl(
      bookingLocalUuid: bookingLocalUuid,
      amount: amount,
      type: type,
      appliedBy: appliedBy,
      reason: normalizedReason,
      now: now,
    );
    final flight = _NegotiationFlight(signature: signature, future: future);
    _negotiationInFlight[bookingLocalUuid] = flight;
    unawaited(
      future.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        if (identical(_negotiationInFlight[bookingLocalUuid], flight)) {
          _negotiationInFlight.remove(bookingLocalUuid);
        }
      }),
    );
    return future;
  }

  /// @visibleForTesting — يفرّغ أقفال التفاوض الجارية بين الاختبارات
  /// (الخريطة static وتُشارك عبر نسخ قاعدة البيانات المؤقتة).
  static void debugClearNegotiationGuardsForTest() {
    _negotiationInFlight.clear();
  }

  Future<NegotiatedRateAdjustmentResult> _applyNegotiatedRateAdjustmentImpl({
    required String bookingLocalUuid,
    required int amount,
    required AdjustmentType type,
    required String appliedBy,
    required String reason,
    DateTime? now,
  }) async {
    if (amount <= 0) {
      throw ArgumentError('قيمة التفاوض يجب أن تكون أكبر من صفر');
    }
    final cap = type == AdjustmentType.surcharge
        ? maxNegotiatedPerNightIncrease
        : maxNegotiatedPerNightDecrease;
    if (amount > cap) {
      throw ArgumentError(
        '${type == AdjustmentType.surcharge ? 'الزيادة' : 'التخفيض'} '
        'التفاوضي لا يجوز أن يتجاوز $cap ريال لكل ليلة (المُدخل: $amount)',
      );
    }

    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.localUuid.equals(bookingLocalUuid))).getSingleOrNull();
    if (booking == null) {
      throw StateError('Booking not found: $bookingLocalUuid');
    }
    final hasActualCheckout = booking.actualCheckout?.trim().isNotEmpty == true;
    if (hasActualCheckout || !StatusUtils.isBookingActive(booking)) {
      throw StateError('لا يمكن التفاوض على سعر حجز غير نشط أو مسجل المغادرة');
    }

    final effectiveNow = now ?? DateTime.now();
    final nowEpoch = effectiveNow.millisecondsSinceEpoch ~/ 1000;

    // نافذة منع التكرار تطابق النوع والمبلغ والسبب الفعلي، بما في ذلك
    // الأسباب المخصصة، كي لا تضيع عملية جديدة أو يتكرر السجل.
    final recentDuplicate =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.bookingLocalUuid.equals(bookingLocalUuid))
              ..where((a) => a.adjustmentType.equals(type.value))
              ..where(
                (a) => a.adjustmentMode.equals(AdjustmentMode.perNight.value),
              )
              ..where((a) => a.amount.equals(amount.toDouble()))
              ..where((a) => a.reason.equals(reason))
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull())
              ..where(
                (a) => a.createdAt.isBiggerOrEqualValue(
                  nowEpoch - _negotiationDedupeWindowSec,
                ),
              )
              ..limit(1))
            .get();
    if (recentDuplicate.isNotEmpty) {
      dlog(() => '♻️ تكرار تفاوض خلال النافذة — إعادة السجل الموجود');
      return NegotiatedRateAdjustmentResult(
        adjustment: recentDuplicate.first,
        isDuplicate: true,
      );
    }

    final activePerNightAdjustments =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.bookingLocalUuid.equals(bookingLocalUuid))
              ..where(
                (a) => a.adjustmentMode.equals(AdjustmentMode.perNight.value),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();
    final existingIncrease = activePerNightAdjustments
        .where((a) => a.adjustmentType == AdjustmentType.surcharge.value)
        .fold<int>(0, (sum, a) => sum + a.amount.round());
    final existingDecrease = activePerNightAdjustments
        .where((a) => a.adjustmentType == AdjustmentType.discount.value)
        .fold<int>(0, (sum, a) => sum + a.amount.round());
    final existingOfType = type == AdjustmentType.surcharge
        ? existingIncrease
        : existingDecrease;
    if (existingOfType + amount > cap) {
      throw StateError(
        'التعديل التراكمي يتجاوز الحد — التعديلات النشطة '
        '($existingOfType) + المُدخل ($amount) = ${existingOfType + amount} '
        '> $cap ريال لليلة',
      );
    }

    final room = await (db.select(
      db.rooms,
    )..where((r) => r.roomNumber.equals(booking.roomNumber))).getSingleOrNull();
    final baseRate = room?.price.round() ?? 0;
    final finalRate =
        baseRate +
        existingIncrease -
        existingDecrease +
        (type == AdjustmentType.surcharge ? amount : -amount);
    if (finalRate < 0) {
      throw StateError('لا يمكن أن يصبح سعر الليلة سالبًا');
    }

    // تسري من يوم الدخول الفندقي (أول ليلة) وبلا نهاية: كل ليالي الحجز
    final checkin = DateTime.tryParse(booking.checkinDate);
    final effectiveHotelDay = checkin != null
        ? HotelTimeEngine.getHotelDayKey(dateTime: checkin)
        : HotelTimeEngine.getHotelDayKey();

    final adjustment = await _createAdjustment(
      booking: booking,
      amount: amount,
      type: type,
      mode: AdjustmentMode.perNight,
      effectiveHotelDay: effectiveHotelDay,
      endHotelDay: null,
      reason: reason,
      appliedBy: appliedBy,
      appliedAt: nowEpoch,
      recordedAt: nowEpoch,
      recalculateNow: effectiveNow,
    );
    return NegotiatedRateAdjustmentResult(
      adjustment: adjustment,
      isDuplicate: false,
    );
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

    final nights =
        await (db.select(db.bookingNights)
              ..where((n) => n.bookingLocalId.equals(bookingId))
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => OrderingTerm.asc(n.hotelDayKey)]))
            .get();

    final effectiveDate = DateTime.parse(effectiveHotelDay);
    final endDate = endHotelDay != null ? DateTime.parse(endHotelDay) : null;

    double originalTotal = 0;
    double adjustedTotal = 0;
    int nightsAffected = 0;
    final breakdown = <NightBreakdown>[];

    final nightsInRange = nights.where((night) {
      final nightDate = DateTime.parse(night.hotelDayKey);
      return !nightDate.isBefore(effectiveDate) &&
          (endDate == null || !nightDate.isAfter(endDate));
    }).toList();

    for (final night in nights) {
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
        // ✅ (قاعدة «لا ليالٍ مجانية» — تأكيد المالك 2026-11-23) المعاينة
        // نفسها لا تعرض ليلة بسعر 0.0: الحد الأدنى 0.01 — نفس العتبة التي
        // يفرضها مسار التطبيق (_assertNoFreeNights) — بدل clamp(0.0) الذي
        // كان يعرض ليلة مجانية ترفضها قاعدة الإدخال (اختبار الحد الأدنى).
        finalRate = (baseRate + adjustmentAmount).clamp(0.01, baseRate * 3);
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

  /// ✅ قاعدة الفندق المُثبتة (تأكيد المالك 2026-11-23): «لا ليالٍ مجانية»
  /// — أي خصم (per_night أو توزيع total) يجعل السعر الفعلي لأي ليلة في
  /// نطاقه ≤ 0 يُرفض عند الإدخال برسالة صريحة للمستخدم. الزيادات
  /// (surcharges) لا يمكنها تصفير ليلة فلا يفحصها هذا الحارس.
  ///
  /// المحاكاة بنفس منطق الحاسبة الموحدة (StayBalanceCalculator.
  /// buildPerNightAdjustments): سعر الغرفة الأساسي − الخصم الليلي القديم
  /// (booking.discount غير الكلي) + خريطة كل التعديلات النشطة (بعد إضافة
  /// التعديل قيد الإنشاء/التعديل). حارس الحساب (anomalyNights) يبقى خط
  /// الدفاع الثاني لأي بيانات قديمة/مسحوبة.
  Future<void> _assertNoFreeNights({
    required Booking booking,
    required int amount,
    required AdjustmentType type,
    required AdjustmentMode mode,
    required String effectiveHotelDay,
    String? endHotelDay,
    String? excludingAdjustmentUuid,
  }) async {
    if (type != AdjustmentType.discount) {
      return; // الزيادات لا تصفّر ليالٍ
    }
    if (amount <= 0) {
      return; // ترفضه تحققات أسبق
    }

    // 1) السعر الأساسي — نفس مصدر المحرك الموحد (سعر الغرفة)
    final room =
        await (db.select(db.rooms)
              ..where((r) => r.roomNumber.equals(booking.roomNumber))
              ..where((r) => r.deletedAt.isNull()))
            .getSingleOrNull();
    final baseRate = (room?.price ?? 0).round();
    if (baseRate <= 0) {
      // لا يمكن التحقق دون سعر أساسي — حارس الحساب سيلتقطه عند التنفيذ
      return;
    }

    // 2) نطاق الإقامة للفحص والتوزيع
    final checkin = DateTime.tryParse(booking.checkinDate);
    if (checkin == null) {
      return;
    }
    final checkinOnly = DateTime(checkin.year, checkin.month, checkin.day);
    final recordedCheckout =
        (booking.actualCheckout != null && booking.actualCheckout!.isNotEmpty)
        ? DateTime.tryParse(booking.actualCheckout!)
        : null;
    final manualCheckout =
        (booking.checkoutDate != null && booking.checkoutDate!.isNotEmpty)
        ? DateTime.tryParse(booking.checkoutDate!)
        : null;
    final now = DateTime.now();
    DateTime hotelDayDate(DateTime instant) => DateTime.parse(
      HotelTimeEngine.getHotelDayKey(dateTime: instant),
    );
    final distributionEnd =
        recordedCheckout != null && !recordedCheckout.isAfter(now)
        ? hotelDayDate(recordedCheckout)
        : hotelDayDate(now);

    // 3) التعديلات النشطة الحالية (مع استثناء قيد التعديل)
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
    final relevant = actives
        .where((a) => a.localUuid != excludingAdjustmentUuid)
        .toList();

    // 4) خريطة لكل ليلة بنفس منطق الحاسبة الموحدة + التعديل الجديد فوقها
    // (نسخة قابلة للتعديل: الدالة قد تعيد const {} عند فراغ القائمة)
    final map = Map<String, double>.from(
      StayBalanceCalculator.buildPerNightAdjustments(
        relevant,
        checkinOnly,
        manualCheckout,
        distributionEnd: distributionEnd,
      ),
    );
    final effDate = DateTime.tryParse(effectiveHotelDay);
    if (effDate != null) {
      final effOnly = DateTime(effDate.year, effDate.month, effDate.day);
      final endParsed = (endHotelDay != null && endHotelDay.isNotEmpty)
          ? DateTime.tryParse(endHotelDay)
          : null;
      final endOnly = endParsed != null
          ? DateTime(endParsed.year, endParsed.month, endParsed.day)
          : null;
      if (mode == AdjustmentMode.total) {
        final rangeStart = effOnly.isBefore(checkinOnly)
            ? checkinOnly
            : effOnly;
        final rangeEnd = (endOnly != null && endOnly.isBefore(distributionEnd))
            ? endOnly
            : distributionEnd;
        int nights = rangeEnd.difference(rangeStart).inDays + 1;
        if (nights > 0) {
          if (nights > 365) nights = 365;
          final basePart = amount ~/ nights;
          final remainder = amount % nights;
          for (int i = 0; i < nights; i++) {
            final key = Time.dateToString(rangeStart.add(Duration(days: i)));
            map[key] =
                (map[key] ?? 0.0) -
                (basePart + (i < remainder ? 1 : 0)).toDouble();
          }
        }
      } else {
        final perNightEnd =
            endOnly ??
            manualCheckout ??
            checkinOnly.add(const Duration(days: 365));
        DateTime night = effOnly;
        int safety = 0;
        while (!night.isAfter(perNightEnd) && safety < 365) {
          final key = Time.dateToString(night);
          map[key] = (map[key] ?? 0.0) - amount.toDouble();
          night = night.add(const Duration(days: 1));
          safety++;
        }
      }
    }

    // 5) الخصم الليلي القديم (booking.discount غير الكلي) يخفض السعر الأساسي
    final legacyPerNight = booking.discountType != 'total'
        ? booking.discount.round()
        : 0;
    final effectiveBase = baseRate - legacyPerNight;

    // 6) أي ليلة يصبح سعرها الفعلي ≤ 0 → رفض صريح (لا مجانية ولا عبور)
    final violating = <String>[];
    for (final entry in map.entries) {
      final adjSum = entry.value;
      if (adjSum >= 0) continue; // لا خصم صافياً على هذه الليلة
      if (effectiveBase + adjSum <= 0) {
        violating.add(entry.key);
      }
    }
    if (violating.isNotEmpty) {
      violating.sort();
      final shown = violating.take(3).join('، ');
      throw ArgumentError(
        'قاعدة الفندق: لا ليالٍ مجانية إطلاقاً — هذا الخصم يجعل السعر الفعلي '
        'لليالٍ ($shown${violating.length > 3 ? ' و${violating.length - 3} أخرى' : ''}) '
        'صفراً أو أقل (السعر الأساسي الفعلي $effectiveBase). '
        'خفّض قيمة الخصم أو قصّر نطاقه.',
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
    int? recordedAt,
    DateTime? recalculateNow,
  }) async {
    final bookingLocalUuid = booking.localUuid;
    final now = recordedAt ?? Time.nowEpoch();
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
      // ✅ (إصلاح جذري — لماذا لا يُسحَب booking_price_adjustments)
      // booking_uuid هو المفتاح العالمي (uuid-cache) الذي يحل رابط
      // الحجز على الأجهزة الأخرى — بدون تخزينه هنا يبقى NULL في الصف
      // وفي الحمولة، فتفشل ترجمة FK والشفاء (healFromCache) عند
      // السحب وتؤجّل الصفوف للأبد (نفس عقد booking_nights.bookingUuidCache).
      bookingUuid: Value(bookingLocalUuid),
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
        // ✅ (نفس الإصلاح الجذري) الرابط المحمول booking_uuid يجب أن
        // يرتفع مع الإنشاء — غيابه كان يقطع حل FK عند السحب على بقية
        // الأجهزة (uuidCacheColumn في fk_rules).
        'bookingUuid': bookingLocalUuid,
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
        'lastModified': now,
        'lastModifiedEpoch': now,
      },
      clientTs: now,
    );

    await _recalculateBookingNights(booking.id, now: recalculateNow);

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
        effectiveEnd == null || effectiveEnd.compareTo(effectiveStart) < 0;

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
    // ✅ (عقد OutboxDao.merge — الاستبدال مقصود) لقطة صف كاملة بعد
    // التحديث بدل الحمولة الجزئية: الجزئية كانت تستبدل حمولة الإنشاء
    // المعلّقة (إن لم يُرفع الإنشاء بعد) فيصل الإلغاء إلى D1 كسطر بلا
    // booking_uuid/amount أصلاً — نفس نمط فقدان البيانات الموثّق في
    // OutboxDao.merge (أُصلح PaymentVoidService على هذا الأساس).
    final outboxDao = OutboxDao(db);
    final fresh = await (db.select(
      db.bookingPriceAdjustments,
    )..where((a) => a.localUuid.equals(adjustmentUuid))).getSingle();
    await outboxDao.merge(
      entity: 'booking_price_adjustments',
      op: 'update',
      localUuid: adjustmentUuid,
      payload: outboxDao.adapters.bookingPriceAdjustments.toJsonForSource(
        fresh,
        src: Source.appwrite,
      ),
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

  /// يحدّث تعديلًا سعريًا نشطًا في مكانه دون إنشاء سجل مكرر، ويعيد احتساب
  /// الليالي المتأثرة. الزيادة التفاوضية (من شاشة الدفع) تخضع لقيود
  /// إضافية: البقاء لكل ليلة وعدم تجاوز السقف الفردي أو التراكمي.
  Future<void> updateAdjustment({
    required String adjustmentUuid,
    required int amount,
    required AdjustmentMode mode,
    required String effectiveHotelDay,
    String? updatedBy,
  }) async {
    if (amount <= 0) {
      throw ArgumentError('يجب أن تكون قيمة التعديل أكبر من صفر');
    }
    if (effectiveHotelDay.trim().isEmpty) {
      throw ArgumentError('تاريخ بداية التعديل مطلوب');
    }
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
      // ✅ قاعدة «لا ليالٍ مجانية»: منع عند الإدخال في مسار التعديل أيضاً —
      // التحقق بالقيم الجديدة مع استثناء التعديل القديم من الحساب.
      final linkedBooking =
          await (db.select(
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
      // ✅ (عقد OutboxDao.merge — الاستبدال مقصود) لقطة صف كاملة بعد
      // التحديث: الحمولة الجزئية السابقة كانت تستبدل حمولة الإنشاء
      // المعلّقة (فقدان booking_uuid/amount على D1 إن لم يُرفع بعد)،
      // ومفتاح updatedBy لم يكن عموداً أصلاً فيُسقَط خادمياً — appliedBy
      // يصل الآن ضمن اللقطة.
      final outboxDao = OutboxDao(db);
      final fresh = await (db.select(
        db.bookingPriceAdjustments,
      )..where((a) => a.localUuid.equals(adjustmentUuid))).getSingle();
      await outboxDao.merge(
        entity: 'booking_price_adjustments',
        op: 'update',
        localUuid: adjustmentUuid,
        payload: outboxDao.adapters.bookingPriceAdjustments.toJsonForSource(
          fresh,
          src: Source.appwrite,
        ),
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
    if (booking == null) {
      return;
    }
    final bookingUuid = booking.localUuid;

    // ✅ (لا سجلات يتيمة — UUID أولاً) المطابقة عبر المعرف المحمول
    // bookingLocalUuid إضافة إلى المؤشر المحلي bookingLocalId: الصفوف
    // المسحوبة من جهاز آخر قد تحمل booking_local_id=NULL (يُترك فارغاً
    // عمداً عند فشل الترجمة) بينما رابطها العالمي سليم — كانت تُستبعد
    // من النقل فيبقى التعديل على رقم الغرفة القديم (اختبار النقل عبر
    // UUID عند اختلاف bookingLocalId).
    final adjustments =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) =>
                    a.bookingLocalId.equals(bookingId) |
                    a.bookingLocalUuid.equals(bookingUuid),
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
            roomNumber: Value(newRoomNumber),
            // ✅ إعادة ربط المؤشر المحلي المنكسر (UUID هو المرجع
            // العالمي — نفس قرار المواءمة عبر الأجهزة).
            bookingLocalId: Value(bookingId),
            updatedAt: Value(now),
            lastModified: Value(now),
            version: Value(adj.version + 1),
          ),
        );
      }
    });

    // ✅ (عقد OutboxDao.merge — الاستبدال مقصود) لقطة صف كاملة بعد
    // التحديث بدل الحمولة الجزئية {'roomNumber'}: الجزئية كانت تستبدل
    // حمولة إنشاء معلّقة بلا booking_uuid/amount — نفس نمط فقدان البيانات
    // الموثّق في OutboxDao.merge.
    final outboxDao = OutboxDao(db);
    final freshRows =
        await (db.select(
              db.bookingPriceAdjustments,
            )..where(
              (a) => a.localUuid.isIn(
                adjustments.map((a) => a.localUuid).toList(),
              ),
            ))
            .get();
    await outboxDao.mergeBatch(
      freshRows
          .map(
            (adj) => <String, dynamic>{
              'entity': 'booking_price_adjustments',
              'op': 'update',
              'localUuid': adj.localUuid,
              'payload': outboxDao.adapters.bookingPriceAdjustments
                  .toJsonForSource(
                    adj,
                    src: Source.appwrite,
                  ),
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
    DateTime? now,
  }) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) {
      return;
    }

    await BookingDerivedFieldsService(db).refreshForBooking(
      booking,
      now: now,
      forceRebuild: true,
      enqueueOutbox: enqueueOutbox,
    );

    dlog(() => '🔄 تم إعادة حساب الحجز #$bookingId');
  }

  /// إعادة حساب تابعة لسحب مزامنة: البيانات مصدرها البعيد أصلاً، لذا
  /// لا نعيد دفع الحقول المشتقة إلى outbox وإلا صرنا صدى تحديثات عبر
  /// الأجهزة. (مواءمة مع تحصين c1dd9003 في فرع refactor — 2026-10-30.)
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
        .watch();
  }
}
