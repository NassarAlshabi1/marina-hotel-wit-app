import 'dart:convert';

import 'package:drift/drift.dart' as d;

import '../models/financial_models.dart';
import '../utils/booking_payment_matcher.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/hotel_timezone.dart';
import '../utils/id.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import 'daos/bookings_dao.dart';
import 'daos/outbox_dao.dart';
import 'local_db.dart';
import 'stay_balance_calculator.dart';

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
    // لحظة الحساب الموحدة بتوقيت الفندق (Asia/Aden) — أو اللحظة الممررة
    // من دورة مزامنة/مقارنة واحدة بدل لحظات متفرقة (عقد فرع refactor).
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

  /// إعادة حساب تابعة لسحب مزامنة — قراءة محلية صِرفة بلا أي كتابة
  /// outbox: الليالي عبر enqueueOutbox:false، وحقول bookings المشتقة
  /// بلا رفع lastModified. أي دفع هنا يعيد البيانات المسحوبة صدىً
  /// إلى الأجهزة. (مواءمة مع تحصين c1dd9003 في فرع refactor.)
  Future<void> recalculateAfterSync(int bookingId, {DateTime? now}) async {
    final booking = await (db.select(
      db.bookings,
    )..where((b) => b.id.equals(bookingId))).getSingleOrNull();
    if (booking == null) {
      return;
    }

    final calculation = await calculateForBooking(booking, now: now);
    // لا نعيد دفع الليالي إلى outbox — هذا التحويل نتيجة سحب، والدفع
    // يعيد البيانات المسحوبة صدىً عبر الأجهزة (مواءمة مع c1dd9003).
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

  Future<List<NightlyBreakdown>> _buildNightlyBreakdown(
    Booking booking, {
    required _BookingDateRange context,
  }) async {
    final room =
        await (db.select(db.rooms)
              ..where((r) => r.roomNumber.equals(booking.roomNumber))
              ..where((r) => r.deletedAt.isNull()))
            .getSingleOrNull();
    final int baseRate = _asInt(room?.price ?? 0);

    // ✅ (محاذاة فرع الأداء 2026-12) قاعدة «الحساب المحلي عند غياب حساب
    // الليالي من booking_nights»: عندما يكون سعر الغرفة غائباً (صف الغرفة
    // مفقود أو سعره صفر) فلا مصدر تسعير من جدول الغرف — يُشتق سعر الليلة
    // محلياً من العقد المخبأ في جدول bookings
    // (StayBalanceCalculator.deriveNightlyRateFromBooking:
    // totalDueCached/calculatedNights). الأيام تُحسب من تواريخ الحجز
    // (شرائح الإقامة أدناه)، والمدفوع من جدول payments
    // (_getTotalPayments)، والمتبقي = الإجمالي − المدفوع في
    // _buildFinancialSummary. القيمة المشتقة تشمل أثر التعديلات
    // والخصومات أصلاً — لا يُطبَّق أي تعديل فوقها (منع الاشتقاق المزدوج).
    final bool noRoomRate = baseRate <= 0;
    final int derivedContractRate = noRoomRate
        ? (StayBalanceCalculator.deriveNightlyRateFromBooking(
                booking,
              )?.round() ??
              0)
        : 0;
    final bool priceFromContract = noRoomRate && derivedContractRate > 0;

    // بلا سعر غرفة لا تعديلات تُطبَّق: إما تسعير من العقد المشتق (تشمل
    // التعديلات أصلاً) أو ليالٍ صفريّة أصلاً — الاستعلام يُتلف عندما يوجد سعر.
    final adjustments = noRoomRate
        ? const <BookingPriceAdjustment>[]
        : await _fetchActiveAdjustments(booking);
    final legacyDiscount = priceFromContract
        ? 0
        : (booking.discountType == 'total' ? 0 : _asInt(booking.discount));
    final legacyDiscountStart = _parseDateTime(booking.discountStartDate);

    final segments = _buildNightSegments(context.checkin, context.checkout);
    final breakdown = <NightlyBreakdown>[];

    if (priceFromContract) {
      // ✅ الحساب المحلي من جدول bookings: كل ليلة في الإقامة
      // (من التواريخ) بسعر العقد المشتق، بلا تعديلات إضافية.
      for (final segment in segments) {
        breakdown.add(
          NightlyBreakdown(
            hotelDayKey: segment.hotelDayKey,
            nightStart: segment.start,
            nightEnd: segment.end,
            baseRate: derivedContractRate,
            adjustmentAmount: 0,
            finalRate: derivedContractRate,
            appliedAdjustments: const [],
            derivedFromContract: true,
          ),
        );
      }
    } else {
      for (final segment in segments) {
        final nightKey = segment.hotelDayKey;
        final nightDate = DateTime.parse(nightKey);

        final nightAdjustments = _adjustmentsForNight(
          nightDate: nightDate,
          segments: segments,
          adjustments: adjustments,
          legacyDiscount: legacyDiscount,
          legacyDiscountStart: legacyDiscountStart,
        );

        final int finalRate = (baseRate + nightAdjustments.total).clamp(
          0,
          baseRate * 100,
        );

        breakdown.add(
          NightlyBreakdown(
            hotelDayKey: nightKey,
            nightStart: segment.start,
            nightEnd: segment.end,
            baseRate: baseRate,
            adjustmentAmount: nightAdjustments.total,
            finalRate: finalRate,
            appliedAdjustments: nightAdjustments.applied,
          ),
        );
      }
    }

    if (breakdown.isEmpty) {
      breakdown.add(
        NightlyBreakdown(
          hotelDayKey: Time.dateToString(
            DateTime(
              context.checkin.year,
              context.checkin.month,
              context.checkin.day,
            ),
          ),
          nightStart: context.checkin,
          nightEnd: context.checkout,
          baseRate: priceFromContract ? derivedContractRate : baseRate,
          adjustmentAmount: 0,
          finalRate: priceFromContract ? derivedContractRate : baseRate,
          appliedAdjustments: const [],
          derivedFromContract: priceFromContract,
        ),
      );
    }

    return breakdown;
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

    // ✅ (محاذاة فرع الأداء) منع الاشتقاق المزدوج: ليالٍ سُعّرت من العقد
    // المخبأ في bookings (derivedFromContract) تشمل الخصم الإجمالي
    // والتعديلات أصلاً — لا يُطرح الخصم فوقها ثانية.
    final pricedFromContract = breakdown.any(
      (night) => night.derivedFromContract,
    );
    final totalDiscount = pricedFromContract
        ? 0
        : (booking.discountType == 'total' ? _asInt(booking.discount) : 0);
    if (totalDiscount > 0) {
      totalDue = (totalDue - totalDiscount).clamp(0, totalDue);
      totalAdjustments -= totalDiscount;
    }

    final totalPaid = await _getTotalPayments(booking);
    // ✅ (5bb19ec1 من فرع guest) بلا قيد عند الصفر: فائض الدفع بعد
    // المغادرة المبكرة يبقى رصيداً دائناً سالباً للنزيل (24f6356c) —
    // تقييده عند الصفر كان يُخفي الفائض فلا يظهر في شاشات الدفع ولا
    // يُعالَج بمسار الاسترداد.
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

  /// المدفوعات الفعلية للحجز — مكشوفة لمسار تحديث الحجوزات المنتهية الذي
  /// لا يعيد بناء الليالي التاريخية.
  Future<int> totalPaymentsForBooking(Booking booking) =>
      _getTotalPayments(booking);

  /// إعادة حساب حجز منتهي من لياليه المخزنة — لا بسعر الغرفة الحالي —
  /// حتى لا تُعاد تسعير الإقامة التاريخية عند السحب أو الاستعادة.
  /// يعيد null إن لم تكن للحجز ليالٍ مخزنة على هذا الجهاز.
  Future<FinancialSummary?> refreshCompletedStay(
    Booking booking, {
    bool enqueueOutbox = true,
  }) async {
    var nights =
        await (db.select(db.bookingNights)
              ..where(
                (n) =>
                    n.bookingLocalId.equals(booking.id) |
                    n.bookingUuidCache.isIn(
                      BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                    ),
              )
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => d.OrderingTerm.asc(n.hotelDayKey)]))
            .get();
    if (nights.isEmpty) {
      return null;
    }

    // ✅ (قاعدة 2026-11-01) اقتطاع ليالٍ ما بعد المغادرة الفعلية —
    // المغادرة المبكرة تُسوّى بالليالي المستخدمة فقط (الليالي المستخدمة
    // × السعر المعتمد لليلة). ليالٍ سبق توليدها مادياً لتخطيط أطول ثم
    // تجاوزتها المغادرة الفعلية تُخفّى بـ deletedAt (حذف ناعم) مع دفع
    // تحديثها عبر outbox كي تختفي أيضاً من الأجهزة الأخرى ولا تعود
    // بالسحب. الليلة التي تبدأ قبل المغادرة تُحتسب مستخدمة ولو انتهت
    // بعدها — مثل نزيل غادر صباحاً داخل مقطع ليلته الثانية (ليلتان).
    final checkoutMoment = _parseDateTime(booking.actualCheckout);
    if (checkoutMoment != null) {
      final beyond = nights.where((n) {
        final start = _parseDateTime(n.nightStart);
        return start != null && !start.isBefore(checkoutMoment);
      }).toList();
      if (beyond.isNotEmpty) {
        final cutUtc = DateTime.now().toUtc();
        final cutStamp = cutUtc.millisecondsSinceEpoch ~/ 1000;
        final cutStampIso = cutUtc.toIso8601String();
        for (final night in beyond) {
          await (db.update(
            db.bookingNights,
          )..where((n) => n.id.equals(night.id))).write(
            BookingNightsCompanion(
              deletedAt: d.Value(cutStamp),
              deletedAtIso: d.Value(cutStampIso),
              // lastModified يُرفع كي يفوز الإخفاء على أي نسخة أقدم عن بعد.
              lastModified: enqueueOutbox
                  ? d.Value(cutStamp)
                  : const d.Value.absent(),
              lastModifiedEpoch: enqueueOutbox
                  ? d.Value(cutStamp)
                  : const d.Value.absent(),
            ),
          );
        }
        if (enqueueOutbox) {
          await _outboxDao.mergeBatch([
            for (final night in beyond)
              <String, dynamic>{
                'entity': 'booking_nights',
                'op': 'update',
                'localUuid': night.localUuid,
                'payload': <String, dynamic>{
                  'localUuid': night.localUuid,
                  'deletedAt': cutStamp,
                  'deletedAtIso': cutStampIso,
                  'lastModified': cutStamp,
                  'lastModifiedEpoch': cutStamp,
                },
                'clientTs': cutStamp,
              },
          ]);
        }
        nights = nights.where((n) => !beyond.contains(n)).toList();
        if (nights.isEmpty) {
          return null;
        }
      }
    }

    final adjustments = await _fetchActiveAdjustments(booking);
    final legacyDiscount = booking.discountType == 'total'
        ? 0
        : _asInt(booking.discount);
    // ✅ (محاذاة refactor) عندما لا يوجد مصدر تعديل نشط، التعديل المخزن على
    // الليلة بيانات تاريخية جاءت مع الليلة المسحوبة نفسها — لا يجوز محوه
    // أثناء تحديث ناتج عن سحب لمجرد أن سجل المصدر لم يصل (أو غير مُنمذج)
    // على هذا الجهاز.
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
      final applied = hasCurrentAdjustmentSource
          ? nightAdjustments.applied
          : <AppliedAdjustment>[];
      final adjustmentTotal = hasCurrentAdjustmentSource
          ? nightAdjustments.total
          : night.adjustment.round();
      final finalRate = (baseRate + adjustmentTotal).clamp(
        0,
        baseRate * 100,
      );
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
          // إعادة الحساب بعد السحب لا يجوز أن تجعل الصف المشتق يبدو
          // تعديلاً محلياً أحدث؛ التحديثات المدفوعة من المستخدم فقط تُرفع.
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

  /// سعر الليلة كما سُجّل وقت الإقامة. الصفوف القديمة قد تحمل السعر
  /// النهائي فقط، فيُستخرج الأساسي بطرح التعديل المخزن منه.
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

  /// تعديلات ليلة واحدة (سعر إضافي/خصم) ضمن نطاق شرائح الإقامة المعطى.
  ({int total, List<AppliedAdjustment> applied}) _adjustmentsForNight({
    required DateTime nightDate,
    required List<_NightSegment> segments,
    required List<BookingPriceAdjustment> adjustments,
    required int legacyDiscount,
    required DateTime? legacyDiscountStart,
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
        final nightsInRange = _countNightsInRange(
          segments,
          effectiveDate,
          endDate,
        );
        if (nightsInRange > 0) {
          // حساب المبلغ الموزع بدقة مع معالجة الباقي في آخر ليلة
          final int basePart = rawAmount ~/ nightsInRange;
          final int remainder = rawAmount % nightsInRange;

          // تحديد ترتيب الليلة الحالية ضمن النطاق المتأثر
          int nightIndexInRange = 0;
          for (final s in segments) {
            final d = DateTime.parse(s.hotelDayKey);
            if (!_isWithinRange(d, effectiveDate, endDate)) {
              continue;
            }
            if (d.isBefore(nightDate)) {
              nightIndexInRange++;
            } else {
              break;
            }
          }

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

  Future<int> _getTotalPayments(Booking booking) async {
    final rawPayments =
        await (db.select(db.payments)
              ..where(
                (p) =>
                    (p.bookingLocalId.equals(booking.id) |
                    p.bookingUuidCache.isIn(
                      BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                    )),
              )
              ..where((p) => p.deletedAt.isNull())
              ..where((p) => p.isVoided.equals(false))
              ..where((p) => p.isPendingBalance.equals(false))
            // ✅ (فرع الأداء B1+B2+B3) الرصيد الفعلي يضم كل أنواع
            // الإيراد — العرابون (deposit) والخدمة (service) والرصيد
            // التراكمي (room) كلها تُخصم من المتبقي.
            )
            .get();

    final payments = rawPayments.where(
      (payment) => BookingPaymentMatcher.matches(payment, booking),
    );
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
                    a.bookingLocalUuid.equals(booking.localUuid)),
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
    String localUuidForNight(NightlyBreakdown night) => IdGen.bookingNightUuid(
      bookingUuid: booking.localUuid,
      hotelDayKey: night.hotelDayKey,
    );

    var shouldRebuild = forceRebuild;
    if (!shouldRebuild) {
      final existing =
          await (db.select(db.bookingNights)
                ..where(
                  (n) =>
                      n.bookingLocalId.equals(booking.id) |
                      n.bookingUuidCache.isIn(
                        BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                      ),
                )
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
          if (current.localUuid != localUuidForNight(night) ||
              current.bookingUuidCache != booking.localUuid) {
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
              current.appliedAdjustmentsJson != appliedJson) {
            shouldRebuild = true;
            break;
          }
        }
      }
    }

    Future<void> doWrite() async {
      if (!shouldRebuild) return;

      // ✅ (محاذاة refactor — بند 3.3 من التدقيق) استقرار هوية الليالي:
      // لا حذف جذري صامت وإعادة إدراج. الحذف الجذري لا يبلغ السحابة
      // إطلاقاً فتبقى الليالي المحذوفة عندها وتعود بالسحب. المنطق:
      //   ① ليلة موجودة بنفس اليوم الفندقي → تحديث في المكان محافظاً على
      //      localUuid/origin/createdAt (المعرف الحتمي يثبّت الهوية).
      //   ② ليلة جديدة في الناتج → إدراج بمعرف حتمي (origin: derived).
      //   ③ ليلة زائدة لم تعد في الناتج → حذف ناعم (deletedAt) + قبر
      //      مُزامَن عبر outbox بنفس نمط اقتطاع المغادرة المبكرة أعلاه.
      final allExisting =
          await (db.select(db.bookingNights)..where(
                (n) =>
                    n.bookingLocalId.equals(booking.id) |
                    n.bookingUuidCache.isIn(
                      BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                    ),
              ))
              .get();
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
            deletedAtIso: d.Value(stampIso),
            updatedAt: d.Value(stamp),
            updatedAtIso: d.Value(stampIso),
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
          // ✅ قبر مُزامَن (op=delete — عقد فرع الأداء، آلية tombstone
          // القائمة): الـ Worker يطبّق delete كتابةً ناعمة لـ deleted_at
          // (لا حذف جذري في السحابة). الحمولة صف الليلة كما هو — لا نضع
          // deletedAt يدوياً؛ الختم من الخادم (نفس عقد updated_at).
          await _outboxDao.merge(
            entity: 'booking_nights',
            op: 'delete',
            localUuid: night.localUuid,
            serverId: night.serverId,
            payload: <String, dynamic>{...night.toJson()},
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
                current.bookingUuidCache == booking.localUuid;
            if (unchanged) {
              continue;
            }
            // ① تحديث في المكان — نفس المعرف والهوية وتاريخ الإنشاء الأصلي
            // (مع إحياء إن كانت محذوفة ناعماً). خارج batch: تحديث بشرط
            // where يحتاج الاستعلام المسماة في drift.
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
            // ② ليلة جديدة — UUID حتمي من (booking.localUuid, hotelDayKey)
            batch.insert(
              db.bookingNights,
              BookingNightsCompanion(
                localUuid: d.Value(localUuidForNight(night)),
                createdAt: d.Value(stamp),
                updatedAt: d.Value(stamp),
                lastModified: d.Value(enqueueOutbox ? stamp : 0),
                createdAtIso: d.Value(stampIso),
                updatedAtIso: d.Value(stampIso),
                createdAtEpoch: d.Value(stamp),
                lastModifiedEpoch: d.Value(enqueueOutbox ? stamp : 0),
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

    // ✅ (مطابقة بيانات المزامنة 2026-11-29 — منطق فرع الأداء الكامل):
    // 1. مغادرة فعلية مسجّلة → تُستخدم (إن كانت في الماضي، وإلا اللحظة)
    // 2. حجز نشط (بلا مغادرة فعلية) → اللحظة دائماً
    //    (يضيف ليلة تلقائياً إن بقي بعد 14:01)
    // 3. غير نشط (مكتمل/ملغى/احتياطي) → المغادرة
    //    المخططة إن كانت في الماضي، وإلا اللحظة.
    //    كانت Time.effectiveStayEnd تتجاهل المخططة للحجوز المكتمل
    //    فيحسب الأساس بليالي التمديد (انتكاس فرق 0).
    DateTime checkout;
    if (actualCheckout != null) {
      checkout = actualCheckout.isBefore(moment) ? actualCheckout : moment;
    } else if (bookingActive) {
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
      // ✅ (محاذاة refactor) القيم بلا منطقة زمنية تُفسَّر كتوقيت جدار
      // الفندق (Asia/Aden) لا توقيت الجهاز، مع إعادة DateTime عادية
      // (لا TZDateTime) حفاظاً على عقد النوع في النتائج العامة.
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
    // ✅ (مطابقة بيانات المزامنة 2026-11-29 — فرع الأداء)
    // تطبيع الطواقم: 12:00Z تساوي 15:00 عدن — مباشرة UTC
    // بلا تحويل تعامل 12:00 على أنها قبل الحد 14:01 فتفوت
    // يوم كامل (انحراف بين SQL والمحرك على أجهزة UTC).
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
}

class _BookingDateRange {
  const _BookingDateRange({
    required this.checkin,
    required this.checkout,
    required this.bookingActive,
  });

  final DateTime checkin;
  final DateTime checkout;
  final bool bookingActive;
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
