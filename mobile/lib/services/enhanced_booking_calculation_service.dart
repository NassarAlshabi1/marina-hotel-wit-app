import 'dart:convert';

import 'package:drift/drift.dart' as d;

import '../models/financial_models.dart';
import 'daos/outbox_dao.dart';
import 'daos/bookings_dao.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/hotel_timezone.dart';
import '../utils/id.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import 'device_identity.dart';
import 'local_db.dart';

class BookingCalculationResult {
  const BookingCalculationResult({
    required this.breakdown,
    required this.financialSummary,
    required this.checkin,
    required this.checkout,
    required this.bookingActive,
    required this.stayDurationIso,
    required this.lastNightEpoch,
    required this.hotelDayCheckin,
    required this.hotelDayCheckout,
  });
  final List<NightlyBreakdown> breakdown;
  final FinancialSummary financialSummary;
  final DateTime checkin;
  final DateTime checkout;
  final bool bookingActive;
  final String stayDurationIso;
  final int? lastNightEpoch;
  final String hotelDayCheckin;
  final String hotelDayCheckout;
}

class EnhancedBookingCalculationService {
  EnhancedBookingCalculationService(this.db, [OutboxDao? outboxDao])
    : _outboxDao = outboxDao ?? OutboxDao(db);

  final AppDatabase db;
  final OutboxDao _outboxDao;

  Future<BookingCalculationResult> calculateForBooking(
    Booking booking, {
    DateTime? now,
  }) async {
    // لحظة الحساب الموحدة بتوقيت الفندق (Asia/Aden) — أو اللحظة
    // الممررة من دورة مزامنة/مقارنة واحدة بدل لحظات متفرقة.
    final moment = now ?? HotelTimeEngine.calculationMoment();
    final context = _resolveDateRange(booking, moment);
    final breakdown = await _buildNightlyBreakdown(booking, context: context);

    final summary = await _buildFinancialSummary(
      booking,
      breakdown: breakdown,
      totalNights: breakdown.length,
    );

    final stayDurationIso =
        '${context.checkin.toIso8601String()}/${context.checkout.toIso8601String()}';
    final lastNightEpoch = _resolveLastNightEpoch(breakdown, context.checkout);

    return BookingCalculationResult(
      breakdown: breakdown,
      financialSummary: summary,
      checkin: context.checkin,
      checkout: context.checkout,
      bookingActive: context.bookingActive,
      stayDurationIso: stayDurationIso,
      lastNightEpoch: lastNightEpoch,
      hotelDayCheckin: HotelTimeEngine.getHotelDayKey(
        dateTime: context.checkin,
      ),
      hotelDayCheckout: HotelTimeEngine.getHotelDayKey(
        dateTime: context.checkout,
      ),
    );
  }

  Future<List<NightlyBreakdown>> calculateNightlyBreakdown(
    Booking booking, {
    DateTime? now,
  }) async {
    final context = _resolveDateRange(
      booking,
      now ?? HotelTimeEngine.calculationMoment(),
    );
    return _buildNightlyBreakdown(booking, context: context);
  }

  Future<FinancialSummary> calculateFinancials(
    Booking booking, {
    DateTime? now,
    List<NightlyBreakdown>? breakdown,
  }) async {
    final resolvedBreakdown =
        breakdown ?? await calculateNightlyBreakdown(booking, now: now);
    return _buildFinancialSummary(
      booking,
      breakdown: resolvedBreakdown,
      totalNights: resolvedBreakdown.length,
    );
  }

  /// Prices a manual extension as the difference between the same booking's
  /// canonical totals before and after adding nights. This keeps discounts and
  /// dated price adjustments consistent with the stay ledger.
  Future<int> calculateManualExtensionCharge(
    Booking booking, {
    required DateTime currentCheckout,
    required DateTime newCheckout,
    required int additionalNights,
  }) async {
    if (additionalNights <= 0 || !newCheckout.isAfter(currentCheckout)) {
      throw ArgumentError('Invalid manual extension date range');
    }
    final baselineBooking = booking.copyWith(
      status: 'مكتمل',
      checkoutDate: d.Value(currentCheckout.toIso8601String()),
      actualCheckout: const d.Value(null),
    );
    final extendedBooking = booking.copyWith(
      status: 'مكتمل',
      checkoutDate: d.Value(newCheckout.toIso8601String()),
      actualCheckout: const d.Value(null),
    );
    final baseline = await calculateFinancials(
      baselineBooking,
      now: newCheckout,
    );
    final extended = await calculateFinancials(
      extendedBooking,
      now: newCheckout,
    );
    final charge = extended.totalDue - baseline.totalDue;
    if (baseline.totalNights <= 0 ||
        extended.totalNights - baseline.totalNights != additionalNights ||
        charge <= 0) {
      throw StateError(
        'Unable to calculate a positive, exact extension charge',
      );
    }
    return charge;
  }

  /// Calculates the consumed stay cost using canonical nightly rates and
  /// discounts, including the fallback path when persisted booking-night rows
  /// are absent or fail integrity validation.
  Future<int> calculateActualStayCost(
    Booking booking, {
    required DateTime actualCheckout,
    required int actualNights,
  }) async {
    if (actualNights <= 0) {
      throw ArgumentError.value(actualNights, 'actualNights');
    }
    final completedBooking = booking.copyWith(
      status: 'مكتمل',
      actualCheckout: d.Value(actualCheckout.toIso8601String()),
    );
    final breakdown = await calculateNightlyBreakdown(
      completedBooking,
      now: actualCheckout,
    );
    if (breakdown.length != actualNights ||
        breakdown.any((night) => night.baseRate <= 0 || night.finalRate < 0)) {
      throw StateError('Unable to calculate exact actual stay pricing');
    }
    final financials = await calculateFinancials(
      completedBooking,
      now: actualCheckout,
      breakdown: breakdown,
    );
    return financials.totalDue;
  }

  Future<void> updateNightlyRecords(
    Booking booking, {
    DateTime? now,
    bool forceRebuild = true,
    List<NightlyBreakdown>? breakdown,
    bool inTransaction = false,
    bool enqueueOutbox = true,
  }) async {
    final context = _resolveDateRange(
      booking,
      now ?? HotelTimeEngine.calculationMoment(),
    );
    final resolvedBreakdown =
        breakdown ?? await _buildNightlyBreakdown(booking, context: context);
    await _replaceBookingNights(
      booking: booking,
      breakdown: resolvedBreakdown,
      forceRebuild: forceRebuild,
      inTransaction: inTransaction,
      enqueueOutbox: enqueueOutbox,
    );
  }

  Future<void> recalculateAfterSync(int bookingId, {DateTime? now}) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) {
      return;
    }

    final calculation = await calculateForBooking(booking, now: now);
    await _replaceBookingNights(
      booking: booking,
      breakdown: calculation.breakdown,
      forceRebuild: true,
      enqueueOutbox: false,
    );

    final summary = calculation.financialSummary;
    final remaining = summary.remainingBalance;
    final isFullyPaid = remaining <= 0;

    final int stamp = Time.nowEpoch();
    final String stampIso = DateTime.now().toUtc().toIso8601String();

    await (db.update(db.bookings)..where((b) => b.id.equals(booking.id))).write(
      BookingsCompanion(
        totalDueCached: d.Value(summary.totalDue.toDouble()),
        totalPaidCached: d.Value(summary.totalPaid.toDouble()),
        remainingBalanceCached: d.Value(remaining.toDouble()),
        isFullyPaid: d.Value(isFullyPaid),
        calculatedNights: d.Value(summary.totalNights),
        totalNightsCached: d.Value(summary.totalNights),
        stayDurationIso: d.Value(calculation.stayDurationIso),
        lastNightEpoch: d.Value(calculation.lastNightEpoch),
        hotelDayCheckin: d.Value(calculation.hotelDayCheckin),
        hotelDayCheckout: d.Value(calculation.hotelDayCheckout),
        updatedAt: d.Value(stamp),
        // ✅ لا نحدّث lastModified للحقول المشتقة — نفس السبب
        // المذكور في BookingDerivedFieldsService.refreshForBooking
        updatedAtIso: d.Value(stampIso),
      ),
    );
  }

  /// Re-prices a checked-out stay from its stored nights instead of the
  /// room's current price, so the historical nightly base rate is kept while
  /// adjustments and discounts edited after checkout are still applied.
  ///
  /// Nights whose adjustment changed are updated in place (same `localUuid`).
  /// Returns null when the booking has no stored nights on this device.
  /// Must run inside the caller's transaction.
  Future<FinancialSummary?> refreshCompletedStay(
    Booking booking, {
    bool enqueueOutbox = true,
  }) async {
    // الربط بالرقم المحلي وUUID بصيغتيه (مشروطة/مضغوطة بلا شرطات)
    // حتى لا تضيع ليالٍ وصلت بالمزامنة قبل ربط رقمها المحلي.
    final nights =
        await (db.select(db.bookingNights)
              ..where(
                (n) =>
                    n.bookingLocalId.equals(booking.id) |
                    n.bookingUuidCache.isIn(
                      IdGen.uuidVariants(booking.localUuid),
                    ),
              )
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => d.OrderingTerm.asc(n.hotelDayKey)]))
            .get();
    if (nights.isEmpty) {
      return null;
    }

    final adjustments = await _fetchActiveAdjustments(booking);
    final legacyDiscount = booking.discountType == 'total'
        ? 0
        : _asInt(booking.discount);
    final hasCurrentAdjustmentSource =
        adjustments.isNotEmpty || legacyDiscount > 0;
    final legacyDiscountStart = _parseDateTime(booking.discountStartDate);
    final segments = <_NightSegment>[
      for (final night in nights)
        _NightSegment(
          hotelDayKey: night.hotelDayKey,
          start: _parseDateTime(night.nightStart) ?? DateTime(0),
          end: _parseDateTime(night.nightEnd) ?? DateTime(0),
        ),
    ];

    final nowUtc = DateTime.now().toUtc();
    final stamp = nowUtc.millisecondsSinceEpoch ~/ 1000;
    final stampIso = nowUtc.toIso8601String();
    final breakdown = <NightlyBreakdown>[];
    final changed = <BookingNight>[];

    for (var i = 0; i < nights.length; i++) {
      final night = nights[i];
      final segment = segments[i];
      final baseRate = _storedBaseRate(night);
      final nightDate = DateTime.tryParse(night.hotelDayKey);
      final nightAdjustments = nightDate == null
          ? (total: night.adjustment.round(), applied: <AppliedAdjustment>[])
          : _adjustmentsForNight(
              nightDate: nightDate,
              segments: segments,
              adjustments: adjustments,
              legacyDiscount: legacyDiscount,
              legacyDiscountStart: legacyDiscountStart,
            );
      // When no active adjustment source exists, the stored per-night
      // adjustment is historical data from the synced night itself. Do not
      // erase it during a pull-triggered refresh merely because its source
      // record has not arrived (or is not modeled on this device).
      final adjustmentTotal = hasCurrentAdjustmentSource
          ? nightAdjustments.total
          : night.adjustment.round();
      final applied = hasCurrentAdjustmentSource
          ? nightAdjustments.applied
          : <AppliedAdjustment>[];
      final finalRate = (baseRate + adjustmentTotal).clamp(0, baseRate * 100);
      breakdown.add(
        NightlyBreakdown(
          hotelDayKey: night.hotelDayKey,
          nightStart: segment.start,
          nightEnd: segment.end,
          baseRate: baseRate,
          adjustmentAmount: adjustmentTotal,
          finalRate: finalRate,
          appliedAdjustments: applied,
        ),
      );

      final unchanged =
          night.finalRate.round() == finalRate &&
          night.nightlyRate.round() == finalRate &&
          night.adjustment.round() == adjustmentTotal &&
          night.baseRate.round() == baseRate;
      if (unchanged) {
        continue;
      }
      await (db.update(
        db.bookingNights,
      )..where((n) => n.id.equals(night.id))).write(
        BookingNightsCompanion(
          baseRate: d.Value(baseRate.toDouble()),
          adjustment: d.Value(adjustmentTotal.toDouble()),
          finalRate: d.Value(finalRate.toDouble()),
          nightlyRate: d.Value(finalRate.toDouble()),
          appliedAdjustmentUuid: hasCurrentAdjustmentSource
              ? d.Value(applied.length == 1 ? applied.first.uuid : null)
              : const d.Value.absent(),
          appliedAdjustmentsJson: hasCurrentAdjustmentSource
              ? d.Value(
                  applied.isEmpty
                      ? null
                      : jsonEncode(applied.map((a) => a.toJson()).toList()),
                )
              : const d.Value.absent(),
          updatedAt: d.Value(stamp),
          updatedAtIso: d.Value(stampIso),
          // A pull-triggered refresh must not make derived rows look like
          // newer local edits; only user-driven refreshes are pushed.
          lastModified: enqueueOutbox ? d.Value(stamp) : const d.Value.absent(),
          lastModifiedEpoch: enqueueOutbox
              ? d.Value(stamp)
              : const d.Value.absent(),
        ),
      );
      changed.add(night);
    }

    if (enqueueOutbox && changed.isNotEmpty) {
      await _outboxDao.mergeBatch([
        for (final night in changed)
          <String, dynamic>{
            'entity': 'booking_nights',
            'op': 'update',
            'localUuid': night.localUuid,
            'payload': <String, dynamic>{'localUuid': night.localUuid},
            'clientTs': stamp,
          },
      ]);
    }

    return _buildFinancialSummary(
      booking,
      breakdown: breakdown,
      totalNights: breakdown.length,
    );
  }

  /// Nightly base rate as it was when the night was recorded. Older rows may
  /// only carry the final rate, so the stored adjustment is backed out of it.
  int _storedBaseRate(BookingNight night) {
    final base = night.baseRate.round();
    if (base > 0) {
      return base;
    }
    final recordedFinal = night.finalRate > 0
        ? night.finalRate.round()
        : night.nightlyRate.round();
    final derived = recordedFinal - night.adjustment.round();
    return derived < 0 ? 0 : derived;
  }

  Future<List<NightlyBreakdown>> _buildNightlyBreakdown(
    Booking booking, {
    required _BookingDateRange context,
  }) async {
    final room =
        await (db.select(db.rooms)
              ..where((r) => r.roomNumber.equals(booking.roomNumber))
              ..where((r) => r.deletedAt.isNull()))
            .getSingleOrNull();
    final int currentRoomRate = _asInt(room?.price ?? 0);

    // ✅ تقسيم الإقامة عند النقل/تغيير السعر (قرار المالك): الليالي
    // المنقضية (قبل اليوم الفندقي الجاري) تحتفظ بـ baseRate المخزّن في
    // دفتر الليالي — سعر الغرفة التي قضاها فيها فعلاً — ولا تُعاد
    // تسعيرها بسعر الغرفة الجديدة. ليلة اليوم الجاري والقادمة بسعر
    // الغرفة الحالية، فيسري النقل/تغيير السعر من ليلة يومه فقط.
    // ليلة منقضية بلا سجل مخزّن (جهاز لم يصله الدفتر) تسقط احتياطياً
    // إلى سعر الغرفة الحالية — لا مصدر آخر لها على هذا الجهاز.
    final currentHotelDayKey = HotelTimeEngine.getHotelDayKey(
      dateTime: context.moment,
    );
    final storedBaseRates = await _storedNightBaseRates(booking);
    final pendingPriceChange = room == null
        ? null
        : await _pendingRoomPriceChange(room, currentRoomRate);

    int baseRateForNight(String nightKey) {
      if (nightKey.compareTo(currentHotelDayKey) < 0) {
        final stored = storedBaseRates[nightKey];
        if (stored != null && stored > 0) {
          return stored;
        }
        return currentRoomRate;
      }
      // تغيير سعر مجدول بتاريخ سريان مستقبلي: قبل تاريخه يبقى السعر
      // السابق، ومن تاريخه يسري الجديد — لا من لحظة إدخاله.
      if (pendingPriceChange != null &&
          nightKey.compareTo(pendingPriceChange.effectiveHotelDay) < 0) {
        return pendingPriceChange.previousRate;
      }
      return currentRoomRate;
    }

    final adjustments = await _fetchActiveAdjustments(booking);
    final legacyDiscount = booking.discountType == 'total'
        ? 0
        : _asInt(booking.discount);
    final legacyDiscountStart = _parseDateTime(booking.discountStartDate);
    final plannedCheckout = _parseDateTime(booking.checkoutDate);
    final plannedCheckoutHotelDay = plannedCheckout == null
        ? null
        : DateTime.parse(
            HotelTimeEngine.getHotelDayKey(dateTime: plannedCheckout),
          );

    final segments = _buildNightSegments(context.checkin, context.checkout);
    final breakdown = <NightlyBreakdown>[];

    for (final segment in segments) {
      final nightKey = segment.hotelDayKey;
      final nightDate = DateTime.parse(nightKey);
      final baseRate = baseRateForNight(nightKey);

      final nightAdjustments = _adjustmentsForNight(
        nightDate: nightDate,
        segments: segments,
        adjustments: adjustments,
        legacyDiscount: legacyDiscount,
        legacyDiscountStart: legacyDiscountStart,
        plannedCheckoutHotelDay: plannedCheckoutHotelDay,
      );
      final applied = nightAdjustments.applied;
      final adjustmentTotal = nightAdjustments.total;

      final int finalRate = (baseRate + adjustmentTotal).clamp(
        0,
        baseRate * 100,
      );

      breakdown.add(
        NightlyBreakdown(
          hotelDayKey: nightKey,
          nightStart: segment.start,
          nightEnd: segment.end,
          baseRate: baseRate,
          adjustmentAmount: adjustmentTotal,
          finalRate: finalRate,
          appliedAdjustments: applied,
        ),
      );
    }

    if (breakdown.isEmpty) {
      final fallbackKey = Time.dateToString(
        DateTime(
          context.checkin.year,
          context.checkin.month,
          context.checkin.day,
        ),
      );
      final baseRate = baseRateForNight(fallbackKey);
      breakdown.add(
        NightlyBreakdown(
          hotelDayKey: fallbackKey,
          nightStart: context.checkin,
          nightEnd: context.checkout,
          baseRate: baseRate,
          adjustmentAmount: 0,
          finalRate: baseRate,
          appliedAdjustments: const [],
        ),
      );
    }

    return breakdown;
  }

  /// baseRate المخزّن لكل ليلة في دفتر الليالي (مفتاح اليوم الفندقي).
  /// الربط بالرقم المحلي وUUID معاً (مع صيغته المضغوطة) حتى لا تضيع
  /// ليالٍ وصلت بالمزامنة قبل ربط رقمها المحلي.
  Future<Map<String, int>> _storedNightBaseRates(Booking booking) async {
    final uuidVariants = IdGen.uuidVariants(booking.localUuid);
    final nights =
        await (db.select(db.bookingNights)
              ..where(
                (n) =>
                    n.bookingLocalId.equals(booking.id) |
                    n.bookingUuidCache.isIn(uuidVariants),
              )
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => d.OrderingTerm.asc(n.updatedAt)]))
            .get();
    final rates = <String, int>{};
    for (final night in nights) {
      final base = _storedBaseRate(night);
      if (base > 0) {
        // الأحدث تحديثاً يفوز عند تكرار اليوم (ترتيب تصاعدي أعلاه).
        rates[night.hotelDayKey] = base;
      }
    }
    return rates;
  }

  /// آخر تغيير سعر غرفة مسجّل لم يسرِ بعد (تاريخ سريانه بعد الليلة
  /// الجارية) وما زال سعر الغرفة الحالي هو قيمته الجديدة — عندها
  /// الليالي قبل تاريخ السريان بالسعر السابق لا بالجديد.
  Future<({String effectiveHotelDay, int previousRate})?>
  _pendingRoomPriceChange(Room room, int currentRoomRate) async {
    final latest =
        await (db.select(db.priceAdjustments)
              ..where((p) => p.targetType.equals('room'))
              ..where((p) => p.targetUuid.equals(room.localUuid))
              ..where((p) => p.isReversed.equals(false))
              ..orderBy([(p) => d.OrderingTerm.desc(p.createdAt)])
              ..limit(1))
            .getSingleOrNull();
    if (latest == null) {
      return null;
    }
    final effectiveHotelDay = latest.hotelDayKey;
    if (effectiveHotelDay == null || effectiveHotelDay.isEmpty) {
      return null;
    }
    // إن تغيّر سعر الغرفة بعد هذا السجل بمسار آخر فالسجل لم يعد يصف
    // السعر الحالي — لا نطبّق سعره السابق على أي ليلة.
    if (latest.newValue.round() != currentRoomRate) {
      return null;
    }
    final previousRate = latest.previousValue.round();
    if (previousRate <= 0) {
      return null;
    }
    return (
      effectiveHotelDay: effectiveHotelDay,
      previousRate: previousRate,
    );
  }

  ({int total, List<AppliedAdjustment> applied}) _adjustmentsForNight({
    required DateTime nightDate,
    required List<_NightSegment> segments,
    required List<BookingPriceAdjustment> adjustments,
    required int legacyDiscount,
    required DateTime? legacyDiscountStart,
    DateTime? plannedCheckoutHotelDay,
  }) {
    final applied = <AppliedAdjustment>[];
    int adjustmentTotal = 0;

    for (final adj in adjustments) {
      final effectiveDate = DateTime.parse(adj.effectiveHotelDay);
      final endDate = adj.endHotelDay != null
          ? DateTime.parse(adj.endHotelDay!)
          : null;
      if (!_isWithinRange(nightDate, effectiveDate, endDate)) {
        continue;
      }
      final rawAmount = _asInt(adj.amount);
      final isDiscount = adj.adjustmentType == 0;

      int adjAmount = rawAmount;
      if (adj.adjustmentMode == 'total') {
        // ✅ التوزيع على النطاق المخطط لا على الليالي المنقضية فقط:
        // خصم كلي بنطاق مستقبلي (نهاية محددة، أو بداية مستقبلية حتى
        // المغادرة المخططة) يُقسّم على ليالي نطاقه كاملة منذ أول ليلة،
        // بدل تركيزه كاملاً على أول ليلة منقضية فيصفّرها. بلا نهاية
        // وبداية منقضية يبقى المقام ليالي الإقامة الفعلية في النطاق
        // (السلوك القائم للخصومات الكلية المفتوحة).
        final segmentNights = _countNightsInRange(
          segments,
          effectiveDate,
          endDate,
        );
        final lastSegmentDay = segments.isEmpty
            ? null
            : DateTime.parse(segments.last.hotelDayKey);
        final plannedEnd =
            endDate ??
            (plannedCheckoutHotelDay != null &&
                    lastSegmentDay != null &&
                    effectiveDate.isAfter(lastSegmentDay) &&
                    plannedCheckoutHotelDay.isAfter(effectiveDate)
                ? plannedCheckoutHotelDay
                : null);
        // النطاق المخطط متقاطعاً مع الإقامة: لا تُحسب أيام قبل الدخول.
        final firstSegmentDay = segments.isEmpty
            ? effectiveDate
            : DateTime.parse(segments.first.hotelDayKey);
        final plannedStart = effectiveDate.isAfter(firstSegmentDay)
            ? effectiveDate
            : firstSegmentDay;
        final plannedNights = plannedEnd == null
            ? 0
            : plannedEnd.difference(plannedStart).inDays + 1;
        final nightsInRange = plannedNights > segmentNights
            ? plannedNights
            : segmentNights;
        if (nightsInRange > 0) {
          // حساب المبلغ الموزع بدقة مع معالجة الباقي في آخر ليلة
          final int basePart = rawAmount ~/ nightsInRange;
          final int remainder = rawAmount % nightsInRange;

          // ترتيب الليلة الحالية ضمن النطاق — بالتقويم لا بعدّ الشرائح،
          // حتى يصحّ حين يمتد النطاق المخطط بعد آخر شريحة منقضية.
          final nightIndexInRange = nightDate
              .difference(plannedStart)
              .inDays;

          // إضافة 1 من الباقي لأول 'remainder' ليالي لضمان تطابق المجموع
          adjAmount = basePart + (nightIndexInRange < remainder ? 1 : 0);
        }
      }

      final signedAmount = isDiscount ? -adjAmount : adjAmount;
      adjustmentTotal += signedAmount;
      applied.add(
        AppliedAdjustment(
          uuid: adj.localUuid,
          type: isDiscount ? 'discount' : 'surcharge',
          amount: signedAmount,
          reason: adj.reason,
          appliedBy: adj.appliedBy,
        ),
      );
    }

    if (legacyDiscount > 0) {
      if (_isLegacyDiscountApplicable(nightDate, legacyDiscountStart)) {
        final signed = -legacyDiscount;
        adjustmentTotal += signed;
        applied.add(
          AppliedAdjustment(
            uuid: 'legacy_discount',
            type: 'legacy_discount',
            amount: signed,
          ),
        );
      }
    }

    return (total: adjustmentTotal, applied: applied);
  }

  Future<FinancialSummary> _buildFinancialSummary(
    Booking booking, {
    required List<NightlyBreakdown> breakdown,
    required int totalNights,
  }) async {
    final subtotal = breakdown.fold<int>(
      0,
      (sum, night) => sum + night.baseRate,
    );
    int totalAdjustments = breakdown.fold<int>(
      0,
      (sum, night) => sum + night.adjustmentAmount,
    );

    int totalDue = breakdown.fold<int>(
      0,
      (sum, night) => sum + night.finalRate,
    );

    final totalDiscount = booking.discountType == 'total'
        ? _asInt(booking.discount)
        : 0;
    if (totalDiscount > 0) {
      // ✅ لا ليالٍ مجانية: الخصم الإداري الكلي لا يصفّر المستحق —
      // يبقى ريال واحد على الأقل لكل ليلة (ولا يُرفع مستحق كان أصلاً
      // دون ذلك من بيانات قديمة).
      final floorDue = totalDue < totalNights ? totalDue : totalNights;
      totalDue = (totalDue - totalDiscount).clamp(floorDue, totalDue);
      totalAdjustments -= totalDiscount;
    }

    final totalPaid = await totalPaymentsForBooking(booking);
    // Keep negative balances: they represent money owed back to the guest / credit.
    // Clamping to zero silently discarded overpayments from reports and cached balances.
    final remaining = totalDue - totalPaid;

    return FinancialSummary(
      subtotal: subtotal,
      totalAdjustments: totalAdjustments,
      totalDue: totalDue,
      totalPaid: totalPaid,
      remainingBalance: remaining,
      totalNights: totalNights,
      isFullyPaid: remaining <= 0,
    );
  }

  /// إجمالي المدفوعات الفعلية للحجز (الرصيد الفعلي).
  ///
  /// القاعدة: كل مبلغ استُلم فعلاً لهذا الحجز (مرتبط بـ localId أو uuid)
  /// يُحتسب في الرصيد — بغض النظر عن تصنيف الإيراد (room/deposit/service/
  /// other) لأن تصنيف الإيراد لأغراض التقارير وليس شرط أهلية للرصيد.
  /// العرابون (deposit) ودفعة «رصيد تراكمي» ودفعة Gemini كلها أموال حقيقية.
  /// تُستثنى فقط: الملغاة (voided) والمعلّقة (isPendingBalance) والمحذوفة.
  /// Returns the real, non-voided and non-pending payments linked to a booking.
  /// Kept public so completed-booking refreshes can update balances without
  /// recalculating historical nightly rates.
  Future<int> totalPaymentsForBooking(Booking booking) async {
    // مطابقة UUID بصيغتيه: دفعة خُزّن bookingUuidCache مضغوطاً بلا
    // شرطات (مزامنة/جهاز آخر) هي نفس حجز الصيغة المشروطة.
    final payments =
        await (db.select(db.payments)
              ..where(
                (p) =>
                    (p.bookingLocalId.equals(booking.id) |
                    p.bookingUuidCache.isIn(
                      IdGen.uuidVariants(booking.localUuid),
                    )),
              )
              ..where((p) => p.deletedAt.isNull())
              ..where((p) => p.isVoided.equals(false))
              ..where((p) => p.isPendingBalance.equals(false)))
            .get();

    return payments.fold<int>(0, (sum, p) => sum + _asInt(p.amount));
  }

  Future<List<BookingPriceAdjustment>> _fetchActiveAdjustments(
    Booking booking,
  ) async {
    final raw =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) =>
                    (a.bookingLocalId.equals(booking.id) |
                    a.bookingLocalUuid.isIn(
                      IdGen.uuidVariants(booking.localUuid),
                    )),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();

    // ─── حماية متعددة الطبقات ضد التعديلات الوهمية ───

    final bookingDiscount = _asInt(booking.discount);

    return raw.where((adj) {
      // ① استبعاد سجلات legacy_discount دائماً
      //    يتم تطبيق التخفيض القديم عبر المسار المخصص في
      //    _buildNightlyBreakdown (سطور 218-232).
      //    تمرير هذه السجلات هنا يُسبب تخفيضاً مزدوجاً (BUG #2).
      if (adj.reason == 'legacy_discount') {
        return false;
      }

      // ② التحقق من roomNumber — تجنب تطبيق تخفيض من حجز آخر
      final adjRoom = adj.roomNumber?.trim();
      if (adjRoom == null || adjRoom.isEmpty) {
        return false;
      }
      final room = booking.roomNumber.trim();
      if (adjRoom != room) {
        return false;
      }

      // ③ حماية: إذا لم يكن هناك تخفيض على الحجز (discount = 0)
      //    فتجنب تطبيق أي تعديل بـ amount سلبي بدون سبب واضح
      if (bookingDiscount <= 0 &&
          adj.adjustmentType == 0 &&
          adj.reason == null) {
        // سجل تخفيض يدوي بدون سبب + لا يوجد تخفيض على الحجز
        // = سجل يتيم محتمل → تجاهله للحماية
        return false;
      }

      return true;
    }).toList();
  }

  Future<void> _replaceBookingNights({
    required Booking booking,
    required List<NightlyBreakdown> breakdown,
    required bool forceRebuild,
    bool inTransaction = false,
    bool enqueueOutbox = true,
  }) async {
    final nowUtc = DateTime.now().toUtc();
    final stamp = nowUtc.millisecondsSinceEpoch ~/ 1000;
    final stampIso = nowUtc.toIso8601String();

    var shouldRebuild = forceRebuild;
    if (!shouldRebuild) {
      final existing =
          await (db.select(db.bookingNights)
                ..where((n) => n.bookingLocalId.equals(booking.id))
                ..where((n) => n.deletedAt.isNull()))
              .get();
      if (existing.length != breakdown.length) {
        shouldRebuild = true;
      } else {
        final byDay = {for (final night in existing) night.hotelDayKey: night};
        for (final night in breakdown) {
          final current = byDay[night.hotelDayKey];
          if (current == null) {
            shouldRebuild = true;
            break;
          }
          final appliedJson = night.appliedAdjustments.isEmpty
              ? null
              : jsonEncode(
                  night.appliedAdjustments.map((a) => a.toJson()).toList(),
                );
          final appliedUuid = night.appliedAdjustments.length == 1
              ? night.appliedAdjustments.first.uuid
              : null;
          if (current.nightlyRate != night.finalRate.toDouble() ||
              current.baseRate != night.baseRate.toDouble() ||
              current.adjustment != night.adjustmentAmount.toDouble() ||
              current.finalRate != night.finalRate.toDouble() ||
              current.appliedAdjustmentUuid != appliedUuid ||
              current.appliedAdjustmentsJson != appliedJson ||
              !IdGen.sameUuid(current.bookingUuidCache, booking.localUuid)) {
            shouldRebuild = true;
            break;
          }
        }
      }
    }

    final deviceId = shouldRebuild && enqueueOutbox
        ? await AppwriteDeviceIdentity.resolve()
        : null;

    Future<void> doWrite() async {
      if (!shouldRebuild) {
        // ✅ لا فرق بين المخزون والناتج — لا كتابة إطلاقاً. (الكود القديم
        // كان يعيد الإدراج بمعرفات UUID جديدة حتى دون أي تغيير — ثقلُ
        // مزامنة واضطرابُ هوية بلا داعٍ.)
        return;
      }
      // ✅ استقرار هوية الليالي (بند 3.3 من التدقيق): لا حذف جذري وإعادة
      // إدراج بمعرفات UUID جديدة عند كل إعادة حساب. المنطق الجديد:
      //   ① ليلة موجودة بنفس اليوم الفندقي → تحديث في المكان محافظاً على
      //      localUuid/origin/createdAt (نفس نمط refreshCompletedStay)
      //   ② ليلة جديدة في الناتج → إدراج بمعرف جديد (origin: derived)
      //   ③ ليلة زائدة لم تعد في الناتج → حذف ناعم (deletedAt) + قبر
      //      مُزامَن عبر outbox (op=delete — آلية tombstone القائمة في
      //      _processBookingNightEntry) بدل الحذف الجذري الصامت الذي لا
      //      تعرف السحابة بحدوثه إطلاقاً.
      final allExisting = await (db.select(
        db.bookingNights,
      )..where((n) => n.bookingLocalId.equals(booking.id))).get();
      final existing = allExisting
          .where((n) => n.deletedAt == null)
          .toList(growable: false);
      final existingByDay = <String, BookingNight>{};
      for (final n in allExisting) {
        final prev = existingByDay[n.hotelDayKey];
        if (prev == null || (prev.deletedAt != null && n.deletedAt == null)) {
          existingByDay[n.hotelDayKey] = n;
        }
      }
      final breakdownDays = breakdown.map((n) => n.hotelDayKey).toSet();

      // ③ الليالي الزائدة → حذف ناعم + قبر مُزامَن
      for (final night in existing) {
        final chosenForDay = existingByDay[night.hotelDayKey];
        final isChosenForKeptDay = chosenForDay?.localUuid == night.localUuid;
        if (breakdownDays.contains(night.hotelDayKey) && isChosenForKeptDay) {
          continue;
        }
        await (db.update(
          db.bookingNights,
        )..where((n) => n.localUuid.equals(night.localUuid))).write(
          BookingNightsCompanion(
            deletedAt: d.Value(stamp),
            updatedAt: d.Value(stamp),
            deviceId: deviceId == null
                ? const d.Value.absent()
                : d.Value(deviceId),
            // lastModified يُحدَّث فقط عند التعديل المحلي (enqueueOutbox)
            lastModified: enqueueOutbox
                ? d.Value(stamp)
                : const d.Value.absent(),
            lastModifiedEpoch: enqueueOutbox
                ? d.Value(stamp)
                : const d.Value.absent(),
          ),
        );
        if (enqueueOutbox) {
          await _outboxDao.merge(
            entity: 'booking_nights',
            op: 'delete',
            localUuid: night.localUuid,
            serverId: night.serverId,
            payload: <String, dynamic>{
              ...night.toJson(),
              if (deviceId != null) 'deviceId': deviceId,
            },
            clientTs: stamp,
          );
        }
      }

      int sequence = 0;
      await db.batch((batch) async {
        for (final night in breakdown) {
          sequence += 1;
          final appliedJson = night.appliedAdjustments.isEmpty
              ? null
              : jsonEncode(
                  night.appliedAdjustments.map((a) => a.toJson()).toList(),
                );
          final appliedUuid = night.appliedAdjustments.length == 1
              ? night.appliedAdjustments.first.uuid
              : null;

          final current = existingByDay[night.hotelDayKey];
          if (current != null) {
            final unchanged =
                current.deletedAt == null &&
                current.nightlyRate == night.finalRate.toDouble() &&
                current.baseRate == night.baseRate.toDouble() &&
                current.adjustment == night.adjustmentAmount.toDouble() &&
                current.finalRate == night.finalRate.toDouble() &&
                current.appliedAdjustmentUuid == appliedUuid &&
                current.appliedAdjustmentsJson == appliedJson &&
                current.sequence == sequence &&
                IdGen.sameUuid(current.bookingUuidCache, booking.localUuid);
            if (unchanged) {
              continue;
            }
            // ① تحديث في المكان — نفس المعرف والهوية وتاريخ الإنشاء الأصلي (مع إحياء إن كان محذوفاً ناعماً).
            // (خارج batch: تحديث مع شرط where يحتاج المسماة في drift)
            await (db.update(
              db.bookingNights,
            )..where((n) => n.localUuid.equals(current.localUuid))).write(
              BookingNightsCompanion(
                deletedAt: const d.Value(null),
                deletedAtIso: const d.Value(null),
                updatedAt: d.Value(stamp),
                updatedAtIso: d.Value(stampIso),
                lastModified: enqueueOutbox
                    ? d.Value(stamp)
                    : const d.Value.absent(),
                lastModifiedEpoch: enqueueOutbox
                    ? d.Value(stamp)
                    : const d.Value.absent(),
                bookingUuidCache: d.Value(booking.localUuid),
                nightlyRate: d.Value(night.finalRate.toDouble()),
                baseRate: d.Value(night.baseRate.toDouble()),
                adjustment: d.Value(night.adjustmentAmount.toDouble()),
                finalRate: d.Value(night.finalRate.toDouble()),
                appliedAdjustmentUuid: d.Value(appliedUuid),
                appliedAdjustmentsJson: d.Value(appliedJson),
                sequence: d.Value(sequence),
              ),
            );
          } else {
            // ② ليلة جديدة — إدراج بمعرف UUID حتمي مشتق من (booking.localUuid, night.hotelDayKey)
            batch.insert(
              db.bookingNights,
              BookingNightsCompanion(
                localUuid: d.Value(
                  IdGen.bookingNightUuid(booking.localUuid, night.hotelDayKey),
                ),
                createdAt: d.Value(stamp),
                updatedAt: d.Value(stamp),
                lastModified: d.Value(enqueueOutbox ? stamp : 0),
                createdAtIso: d.Value(stampIso),
                updatedAtIso: d.Value(stampIso),
                createdAtEpoch: d.Value(stamp),
                lastModifiedEpoch: d.Value(enqueueOutbox ? stamp : 0),
                deviceId: deviceId == null
                    ? const d.Value.absent()
                    : d.Value(deviceId),
                origin: const d.Value('derived'),
                bookingLocalId: d.Value(booking.id),
                bookingUuidCache: d.Value(booking.localUuid),
                hotelDayKey: d.Value(night.hotelDayKey),
                nightStart: d.Value(night.nightStart.toIso8601String()),
                nightEnd: d.Value(night.nightEnd.toIso8601String()),
                nightlyRate: d.Value(night.finalRate.toDouble()),
                baseRate: d.Value(night.baseRate.toDouble()),
                adjustment: d.Value(night.adjustmentAmount.toDouble()),
                finalRate: d.Value(night.finalRate.toDouble()),
                appliedAdjustmentUuid: d.Value(appliedUuid),
                appliedAdjustmentsJson: d.Value(appliedJson),
                sequence: d.Value(sequence),
                isProcessedByAutoFix: const d.Value(false),
              ),
              mode: d.InsertMode.insertOrReplace,
            );
          }
        }
      });
    }

    Future<void> mergeBookingOutbox() async {
      if (!enqueueOutbox) {
        return;
      }
      final bookingsDao = BookingsDao(db, _outboxDao);
      final payload = await bookingsDao.payloadForLocalUuid(booking.localUuid);
      if (payload != null) {
        await _outboxDao.merge(
          entity: 'bookings',
          op: 'update',
          localUuid: booking.localUuid,
          payload: payload,
          clientTs: stamp,
        );
      }
    }

    if (inTransaction) {
      await doWrite();
      await mergeBookingOutbox();
    } else {
      await db.transaction(() async {
        await doWrite();
        await mergeBookingOutbox();
      });
    }
  }

  _BookingDateRange _resolveDateRange(Booking booking, DateTime moment) {
    final checkin = _parseDateTime(booking.checkinDate) ?? moment;
    final plannedCheckout = _parseDateTime(booking.checkoutDate);
    final actualCheckout = _parseDateTime(booking.actualCheckout);
    final bookingActive =
        actualCheckout == null && StatusUtils.isBookingActive(booking);

    // Resolve effective checkout:
    // 1. Actual checkout exists → use it (unless it's in the future, then use moment)
    // 2. Active booking (no actual checkout) → ALWAYS use moment to ensure dynamic calculation
    // 3. Otherwise (e.g. cancelled/provisional) → use planned checkout if in the past, else moment
    DateTime checkout;
    if (actualCheckout != null) {
      checkout = actualCheckout.isBefore(moment) ? actualCheckout : moment;
    } else if (bookingActive) {
      // For active guests, always calculate up to the current moment
      // This ensures that if they stay past 14:00, a new night is added automatically
      checkout = moment;
    } else if (plannedCheckout != null && plannedCheckout.isBefore(moment)) {
      checkout = plannedCheckout;
    } else {
      checkout = moment;
    }

    if (!checkout.isAfter(checkin)) {
      checkout = checkin.add(const Duration(minutes: 1));
    }

    return _BookingDateRange(
      checkin: checkin,
      checkout: checkout,
      bookingActive: bookingActive,
      moment: moment,
    );
  }

  bool _isLegacyDiscountApplicable(
    DateTime nightDate,
    DateTime? discountStartDate,
  ) {
    if (discountStartDate == null) {
      return true;
    }
    final nightDay = DateTime(nightDate.year, nightDate.month, nightDate.day);
    final discountDay = DateTime(
      discountStartDate.year,
      discountStartDate.month,
      discountStartDate.day,
    );
    return !nightDay.isBefore(discountDay);
  }

  bool _isWithinRange(
    DateTime nightDate,
    DateTime effectiveDate,
    DateTime? endDate,
  ) {
    if (nightDate.isBefore(effectiveDate)) {
      return false;
    }
    if (endDate != null && nightDate.isAfter(endDate)) {
      return false;
    }
    return true;
  }

  int _countNightsInRange(
    List<_NightSegment> segments,
    DateTime effectiveDate,
    DateTime? endDate,
  ) {
    int count = 0;
    for (final segment in segments) {
      final nightDate = DateTime.parse(segment.hotelDayKey);
      if (_isWithinRange(nightDate, effectiveDate, endDate)) {
        count++;
      }
    }
    return count;
  }

  int? _resolveLastNightEpoch(
    List<NightlyBreakdown> nights,
    DateTime fallback,
  ) {
    if (nights.isEmpty) {
      return fallback.millisecondsSinceEpoch ~/ 1000;
    }
    DateTime? latest;
    for (final night in nights) {
      if (latest == null || night.nightEnd.isAfter(latest)) {
        latest = night.nightEnd;
      }
    }
    final end = latest ?? fallback;
    return end.millisecondsSinceEpoch ~/ 1000;
  }

  DateTime? _parseDateTime(String? value) {
    if (value == null) {
      return null;
    }
    final v = value.trim();
    if (v.isEmpty) {
      return null;
    }
    final normalized = v.contains('T') ? v : v.replaceFirst(' ', 'T');
    final withSeconds = normalized.length == 16 ? '$normalized:00' : normalized;
    try {
      // Keep the business meaning (hotel wall-clock time) but do not leak
      // timezone.TZDateTime through the public calculation result.  A
      // TZDateTime is a DateTime subtype, yet Dart equality also considers
      // the runtime type; callers and tests reasonably expect a plain
      // DateTime contract here.
      final hotelTime = HotelTimezone.parseHotelDateTime(withSeconds);
      return DateTime(
        hotelTime.year,
        hotelTime.month,
        hotelTime.day,
        hotelTime.hour,
        hotelTime.minute,
        hotelTime.second,
        hotelTime.millisecond,
        hotelTime.microsecond,
      );
    } catch (_) {
      return null;
    }
  }

  int _asInt(dynamic value) {
    if (value == null) {
      return 0;
    }
    if (value is int) {
      return value;
    }
    if (value is num) {
      return value.round();
    }
    if (value is String) {
      return int.tryParse(value) ?? 0;
    }
    return 0;
  }

  List<_NightSegment> _buildNightSegments(
    DateTime checkin,
    DateTime checkout, {
    int cutoffHour = Time.hotelDayBoundaryHour,
    int cutoffMinute = Time.hotelDayBoundaryMinute,
  }) {
    final segments = <_NightSegment>[];
    final hotelCheckin = HotelTimezone.toHotelDateTime(checkin);
    final hotelCheckout = HotelTimezone.toHotelDateTime(checkout);

    // استخدام حد اليوم الفندقي الموحد 14:01.
    final int totalNights = Time.nightsWithCutoff(
      hotelCheckin,
      checkout: hotelCheckout,
      cutoffHour: cutoffHour,
      cutoffMinute: cutoffMinute,
    );

    // حساب بداية "يوم الفندق" لعملية تسجيل الدخول
    DateTime startOfCheckinHotelDay = HotelTimezone.atHotelTime(
      hotelCheckin.year,
      hotelCheckin.month,
      hotelCheckin.day,
      cutoffHour,
      cutoffMinute,
    );
    if (hotelCheckin.isBefore(startOfCheckinHotelDay)) {
      startOfCheckinHotelDay = startOfCheckinHotelDay.subtract(
        const Duration(days: 1),
      );
    }

    for (int i = 0; i < totalNights; i++) {
      final dayDate = startOfCheckinHotelDay.add(Duration(days: i));
      final dayKey = Time.dateToString(dayDate);

      // بداية الشريحة: وقت الوصول الفعلي لأول شريحة، أو بداية يوم الفندق للشرائح التالية
      final segStart = i == 0 ? hotelCheckin : dayDate;

      // نهاية الشريحة: وقت المغادرة الفعلي لآخر شريحة، أو بداية يوم الفندق التالي للشرائح البينية
      final nextHotelDay = dayDate.add(const Duration(days: 1));
      final segEnd = i == totalNights - 1
          ? (hotelCheckout.isAfter(segStart)
                ? hotelCheckout
                : segStart.add(const Duration(minutes: 1)))
          : nextHotelDay;

      segments.add(
        _NightSegment(hotelDayKey: dayKey, start: segStart, end: segEnd),
      );
    }

    return segments;
  }
}

class _BookingDateRange {
  const _BookingDateRange({
    required this.checkin,
    required this.checkout,
    required this.bookingActive,
    required this.moment,
  });

  final DateTime checkin;
  final DateTime checkout;
  final bool bookingActive;

  /// لحظة الحساب الموحدة — حدّ «المنقضية/الجارية» لتقسيم سعر الليالي.
  final DateTime moment;
}

class _NightSegment {
  const _NightSegment({
    required this.hotelDayKey,
    required this.start,
    required this.end,
  });

  final String hotelDayKey;
  final DateTime start;
  final DateTime end;
}
