import 'dart:async';

import 'package:drift/drift.dart';

import '../utils/booking_payment_matcher.dart';
import '../utils/debug_log.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/id.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import 'adapters/source.dart';
import 'auth_local_store.dart';
import 'auto_backup_manager.dart';
import 'booking_derived_fields_service.dart';
import 'daos/outbox_dao.dart';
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

    // ذرّية التفاوض (نظير Kotlin): الفحوص وسجل التعديل وإعادة
    // البناء الكنونية لليالي وإجماليات الحجز في معاملة واحدة —
    // إما تُكتب كلها أو لا شيء.
    return db.transaction(
      () => _applyNegotiatedRateAdjustmentInTransaction(
        bookingLocalUuid: bookingLocalUuid,
        amount: amount,
        type: type,
        appliedBy: appliedBy,
        reason: reason,
        now: now,
        cap: cap,
      ),
    );
  }

  Future<NegotiatedRateAdjustmentResult>
  _applyNegotiatedRateAdjustmentInTransaction({
    required String bookingLocalUuid,
    required int amount,
    required AdjustmentType type,
    required String appliedBy,
    required String reason,
    required DateTime? now,
    required int cap,
  }) async {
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
              ..where((a) => a.deletedAt.isNull()))
            .get();
    // نافذة منع التكرار على appliedAt المطبَّع بالثواني (نظير
    // appliedAtMillis في Kotlin): صف إرثي بميلي لا يكسر النافذة
    // ولا يطابق للأبد. غياب appliedAt يسقط إلى createdAt المطبَّع.
    final duplicates = recentDuplicate
        .where((a) {
          final applied =
              normalizeAppliedAtSeconds(a.appliedAt) ??
              normalizeAppliedAtSeconds(a.createdAt);
          return applied != null &&
              applied >= nowEpoch - _negotiationDedupeWindowSec;
        })
        .toList(growable: false);
    final duplicate = duplicates.isEmpty ? null : duplicates.first;
    if (duplicate != null) {
      dlog(() => '♻️ تكرار تفاوض خلال النافذة — إعادة السجل الموجود');
      return NegotiatedRateAdjustmentResult(
        adjustment: _normalizedAdjustment(duplicate),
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
    // تخفيض سعري = خصم ببوابة payments.discount الصريح أو
    // المدير — حارس خدمة. الزيادة لا تُحجب بهذه البوابة.
    if (type == AdjustmentType.discount) {
      await AuthLocalStore().requireSessionPermission(
        'payments',
        'discount',
        'ليست لديك صلاحية خصم مبلغ — راجع مدير النظام',
      );
    }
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
    final now = normalizeAppliedAtSeconds(recordedAt) ?? Time.nowEpoch();
    // applied_at بالثواني دائماً (عقد Kotlin/الـWorker): غيابه
    // يُختم بلحظة الإنشاء، وقيمة ميلي تُطبَّع قبل الحفظ والرفع.
    final effectiveAppliedAt = normalizeAppliedAtSeconds(appliedAt) ?? now;
    final uuid = IdGen.uuid();

    // ذرّية الإنشاء: سجل التعديل + outbox + إعادة بناء الليالي
    // الكنونية ورفعها مع إجماليات الحجز في معاملة واحدة.
    final created = await db.transaction(() async {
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
        appliedAt: Value(effectiveAppliedAt),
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
          'appliedAt': effectiveAppliedAt,
          'lastModified': now,
          'lastModifiedEpoch': now,
        },
        clientTs: now,
      );

      // قرار المالك: عند إنشاء تعديل سعر (أو تفاوض) تُرفع الليالي
      // المعاد بناؤها وإجماليات الحجز في هذا الحدث فقط.
      await _recalculateBookingNights(
        booking.id,
        enqueueOutbox: true,
        now: recalculateNow,
      );

      final result = await (db.select(
        db.bookingPriceAdjustments,
      )..where((a) => a.localUuid.equals(uuid))).getSingle();
      return (result: _normalizedAdjustment(result), companion: adjustment);
    });

    await AutoBackupManager.instance.onDataChange(
      'booking_price_adjustments',
      'INSERT',
      recordData: created.companion.toColumns(false),
    );

    dlog(() => '✅ تم تطبيق تعديل السعر: $uuid للحجز $bookingLocalUuid');

    return created.result;
  }

  Future<void> cancelAdjustment({
    required String adjustmentUuid,
    String? cancelledBy,
  }) async {
    // ذرّية الإلغاء: التعديل + outbox + إعادة بناء الليالي
    // ورفعها مع إجماليات الحجز في معاملة واحدة.
    final cancelled = await db.transaction(() async {
      final adjustment = await (db.select(
        db.bookingPriceAdjustments,
      )..where((a) => a.localUuid.equals(adjustmentUuid))).getSingleOrNull();
      if (adjustment == null) {
        throw StateError('Adjustment not found: $adjustmentUuid');
      }
      // إنهاء تخفيض بصلاحية payments.discount أو المدير — نظير
      // حارس الإنشاء/التعديل؛ الزيادة لا تُحجب بهذه البوابة.
      if (AdjustmentType.fromValue(adjustment.adjustmentType ?? 0) ==
          AdjustmentType.discount) {
        await AuthLocalStore().requireSessionPermission(
          'payments',
          'discount',
          'ليست لديك صلاحية خصم مبلغ — راجع مدير النظام',
        );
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
        appliedAt: Value(normalizeAppliedAtSeconds(adjustment.appliedAt)),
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
        payload: _adjustmentPayload(outboxDao, fresh),
        clientTs: now,
      );

      final bookingId = await _resolveBookingId(adjustment);
      if (bookingId != null) {
        await _recalculateBookingNights(bookingId, enqueueOutbox: true);
      }
      return (update: update, effectiveEnd: effectiveEnd);
    });

    await AutoBackupManager.instance.onDataChange(
      'booking_price_adjustments',
      'UPDATE',
      recordData: cancelled.update.toColumns(false),
    );

    dlog(
      () =>
          '⏹️ تم إنهاء تعديل السعر: $adjustmentUuid '
          '(ساري حتى ${cancelled.effectiveEnd})',
    );
  }

  /// معرّف الحجز المحلي من المؤشر الرقمي أو الرابط العالمي UUID
  /// (صف مسحوب قد يحمل booking_local_id فارغاً).
  Future<int?> _resolveBookingId(BookingPriceAdjustment adjustment) async {
    if (adjustment.bookingLocalId != null) return adjustment.bookingLocalId;
    final booking =
        await (db.select(
              db.bookings,
            )..where((b) => b.localUuid.equals(adjustment.bookingLocalUuid)))
            .getSingleOrNull();
    return booking?.id;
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
      if (AdjustmentType.fromValue(adjustment.adjustmentType ?? 0) ==
          AdjustmentType.discount) {
        await AuthLocalStore().requireSessionPermission(
          'payments',
          'discount',
          'ليست لديك صلاحية خصم مبلغ — راجع مدير النظام',
        );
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
        appliedAt: Value(normalizeAppliedAtSeconds(adjustment.appliedAt)),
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
        payload: _adjustmentPayload(outboxDao, fresh),
        clientTs: now,
      );
      final bookingId = await _resolveBookingId(adjustment);
      if (bookingId != null) {
        // تعديل سعر: تُرفع الليالي المعاد بناؤها وإجماليات الحجز.
        await _recalculateBookingNights(bookingId, enqueueOutbox: true);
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
    final rows =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.bookingLocalUuid.equals(bookingLocalUuid))
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull())
              ..orderBy([(a) => OrderingTerm.asc(a.effectiveHotelDay)]))
            .get();
    // appliedAt يُقرأ بالثواني دائماً (تطبيع ميلي إرثي).
    return rows.map(_normalizedAdjustment).toList(growable: false);
  }

  Future<List<BookingPriceAdjustment>> getAllAdjustments(
    String bookingLocalUuid,
  ) async {
    final rows =
        await (db.select(db.bookingPriceAdjustments)
              ..where((a) => a.bookingLocalUuid.equals(bookingLocalUuid))
              ..where((a) => a.deletedAt.isNull())
              ..orderBy([(a) => OrderingTerm.desc(a.createdAt)]))
            .get();
    return rows.map(_normalizedAdjustment).toList(growable: false);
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
            appliedAt: Value(normalizeAppliedAtSeconds(adj.appliedAt)),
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
              'payload': _adjustmentPayload(outboxDao, adj),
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

  /// إعادة بناء كنونية لليالي الحجز وإجمالياته.
  ///
  /// [enqueueOutbox] true عند إنشاء/تعديل/إلغاء تعديل سعر أو
  /// تفاوض فقط (قرار المالك، نظير Kotlin): تُرفع الليالي المتغيرة/
  /// الجديدة/المحياة/المحذوفة وإجماليات الحجز بعلامة
  /// [uploadBookingTotalsKey]. بعد كل مزامنة/توليد يبقى false
  /// فلا صدى رفع عبر الأجهزة.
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
