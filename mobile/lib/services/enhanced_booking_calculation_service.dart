import 'dart:convert';

import 'package:drift/drift.dart' as d;

import '../models/financial_models.dart';
import '../utils/booking_payment_matcher.dart';
import '../utils/counted_payment.dart';
import '../utils/hotel_time_engine.dart';
import '../utils/hotel_timezone.dart';
import '../utils/id.dart';
import '../utils/status_utils.dart';
import '../utils/time.dart';
import 'daos/bookings_dao.dart';
import 'daos/outbox_dao.dart';
import 'guest_settlement_engine.dart';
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

/// مدخلات مجمعة مسبقاً لإعادة حساب تقارير/Telegram: خمسة
/// استعلامات إجمالية مفهرسة بالUUID بدل N+1 لكل حجز (غرفة،
/// ليالٍ مخزنة، تعديلات، مدفوعات، تغيير سعر مجدول)، ولحظة
/// حساب واحدة لكل الدفعة. النتائج مطابقة للمسار المفرد.
class SettlementBatchInputs {
  const SettlementBatchInputs({
    required this.roomsByNumber,
    required this.storedRatesByBooking,
    required this.adjustmentsByBooking,
    required this.paidByBooking,
    required this.pendingByRoomUuid,
  });

  final Map<String, Room> roomsByNumber;
  final Map<String, Map<String, int>> storedRatesByBooking;
  final Map<String, List<BookingPriceAdjustment>> adjustmentsByBooking;
  final Map<String, int> paidByBooking;
  final Map<String, ({String effectiveHotelDay, int previousRate})?>
  pendingByRoomUuid;
}

class EnhancedBookingCalculationService {
  EnhancedBookingCalculationService(this.db, [OutboxDao? outboxDao])
    : _outboxDao = outboxDao ?? OutboxDao(db);

  final AppDatabase db;
  final OutboxDao _outboxDao;

  Future<BookingCalculationResult> calculateForBooking(
    Booking booking, {
    DateTime? now,
    SettlementBatchInputs? batch,
  }) async {
    // لحظة الحساب الموحدة بتوقيت الفندق (Asia/Aden) — أو اللحظة الممررة
    // من دورة مزامنة/مقارنة واحدة بدل لحظات متفرقة (عقد فرع refactor).
    final moment = now ?? HotelTimeEngine.calculationMoment();
    final context = _resolveDateRange(booking, moment);
    final breakdown = await _buildNightlyBreakdown(
      booking,
      context: context,
      batch: batch,
    );

    final summary = await _buildFinancialSummary(
      booking,
      breakdown: breakdown,
      totalNights: breakdown.length,
      batch: batch,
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
      // hotel_day_checkout دلالته يوم المغادرة المخططة فقط (نظير
      // Worker/Kotlin): اشتقاقه من context.checkout كان يكتب يوم
      // اللحظة للحجز النشط فيختفي المتأخر من overdue ويظهر في
      // مغادرات اليوم. بلا مخطط يبقى المخزّن، وإلا يوم الدخول.
      hotelDayCheckout:
          HotelTimeEngine.resolveHotelDayKey(
            storedHotelDayKey: null,
            date: booking.checkoutDate ?? '',
          ) ??
          (booking.hotelDayCheckout?.trim().isNotEmpty == true
              ? booking.hotelDayCheckout!.trim()
              : HotelTimeEngine.getHotelDayKey(
                  dateTime: context.checkin,
                )),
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

  /// تفكيك ليلي كنّوني مكشوف لخدمة التسوية — نفس `_buildNightlyBreakdown`
  /// الذي تستخدمه الشاشات، بلا حساب موازٍ.
  Future<List<NightlyBreakdown>> buildNightlyBreakdown(
    Booking booking, {
    DateTime? now,
  }) => calculateNightlyBreakdown(booking, now: now);

  /// مدخلات تسوية موحدة لأي شاشة: ليالي مخزنة + تعديلات نشطة
  /// باتحاد روابط الحجز (نظير Kotlin `settlementInputs`).
  Future<
    ({List<BookingNight> nights, List<BookingPriceAdjustment> adjustments})
  >
  settlementInputs(Booking booking) async {
    final nights =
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
    final adjustments = await _fetchActiveAdjustments(booking);
    return (nights: nights, adjustments: adjustments);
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

  /// نسخ حجوزات بأرصدة معاد حسابها من المحرك الموحد على أفق
  /// الليالي المنقضية نفسه في الدفع/المغادرة/التسوية، للتقارير
  /// وPDF وTelegram بدل كاش قد يتقادم. قراءة فقط: لا كتابة ولا
  /// outbox لمجرد بناء تقرير. فشل حجز واحد يبقي كاشه ولا يسقط
  /// التقرير كله.
  Future<List<Booking>> withRecomputedBalances(
    List<Booking> bookings, {
    DateTime? now,
  }) async {
    if (bookings.isEmpty) return const [];
    // لحظة حساب واحدة وتجميع مسبق مفهرس بالUUID: لا N+1 ولا
    // إعادة حساب مكررة بين حجوزات التقرير/Telegram الواحد.
    final moment = now ?? HotelTimeEngine.calculationMoment();
    final batch = await _prefetchBatch(bookings);
    final result = <Booking>[];
    for (final booking in bookings) {
      try {
        final summary = (await calculateForBooking(
          booking,
          now: moment,
          batch: batch,
        )).financialSummary;
        result.add(
          booking.copyWith(
            totalDueCached: summary.totalDue.toDouble(),
            totalPaidCached: summary.totalPaid.toDouble(),
            remainingBalanceCached: summary.remainingBalance.toDouble(),
            totalNightsCached: summary.totalNights,
            calculatedNights: summary.totalNights,
          ),
        );
      } catch (_) {
        result.add(booking);
      }
    }
    return result;
  }

  Future<SettlementBatchInputs> _prefetchBatch(List<Booking> bookings) async {
    final bookingIds = [for (final b in bookings) b.id];
    final candidateToBooking = <String, Booking>{};
    for (final booking in bookings) {
      for (final candidate in BookingPaymentMatcher.uuidCandidates(
        booking.localUuid,
      )) {
        candidateToBooking[candidate] = booking;
      }
    }
    final candidates = candidateToBooking.keys.toList(growable: false);
    Booking? ownerOf(int? localId, Iterable<String?> uuids) {
      for (final uuid in uuids) {
        final owner = uuid == null ? null : candidateToBooking[uuid];
        if (owner != null) return owner;
      }
      for (final booking in bookings) {
        if (booking.id == localId) return booking;
      }
      return null;
    }

    final roomNumbers = {for (final b in bookings) b.roomNumber}.toList();
    final rooms =
        await (db.select(db.rooms)
              ..where((r) => r.roomNumber.isIn(roomNumbers))
              ..where((r) => r.deletedAt.isNull()))
            .get();
    final roomsByNumber = {for (final room in rooms) room.roomNumber: room};

    final nights =
        await (db.select(db.bookingNights)
              ..where(
                (n) =>
                    n.bookingLocalId.isIn(bookingIds) |
                    n.bookingUuidCache.isIn(candidates),
              )
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => d.OrderingTerm.asc(n.updatedAt)]))
            .get();
    final storedRates = <String, Map<String, int>>{};
    for (final night in nights) {
      final owner = ownerOf(night.bookingLocalId, [night.bookingUuidCache]);
      if (owner == null) continue;
      final base = _storedBaseRate(night);
      if (base > 0) {
        (storedRates[owner.localUuid] ??= {})[night.hotelDayKey] = base;
      }
    }

    final adjustmentRows =
        await (db.select(db.bookingPriceAdjustments)
              ..where(
                (a) =>
                    a.bookingLocalId.isIn(bookingIds) |
                    a.bookingLocalUuid.isIn(candidates) |
                    a.bookingUuid.isIn(candidates),
              )
              ..where((a) => a.isActive.equals(true))
              ..where((a) => a.deletedAt.isNull()))
            .get();
    final adjustmentsByBooking = <String, List<BookingPriceAdjustment>>{};
    final seenAdjustment = <String>{};
    for (final adj in adjustmentRows) {
      if (adj.reason == 'legacy_discount') continue;
      final owner = ownerOf(adj.bookingLocalId, [
        adj.bookingLocalUuid,
        adj.bookingUuid,
      ]);
      if (owner == null) continue;
      if (!seenAdjustment.add('${owner.localUuid}|${adj.localUuid}')) {
        continue;
      }
      (adjustmentsByBooking[owner.localUuid] ??= []).add(adj);
    }

    final paymentRows =
        await (db.select(db.payments)
              ..where(
                (payment) =>
                    payment.bookingLocalId.isIn(bookingIds) |
                    payment.bookingUuidCache.isIn(candidates),
              )
              ..where((payment) => payment.deletedAt.isNull())
              ..where((payment) => payment.isVoided.equals(false))
              ..where((payment) => payment.isPendingBalance.equals(false)))
            .get();
    final paidByBooking = <String, int>{};
    for (final payment in paymentRows) {
      final owner = ownerOf(payment.bookingLocalId, [
        payment.bookingUuidCache,
      ]);
      if (owner == null) continue;
      if (!BookingPaymentMatcher.matches(payment, owner)) continue;
      if (!CountedPaymentPredicate([owner])(payment)) continue;
      paidByBooking[owner.localUuid] =
          (paidByBooking[owner.localUuid] ?? 0) + _asInt(payment.amount);
    }

    final roomUuids = [for (final room in rooms) room.localUuid];
    final priceRows = roomUuids.isEmpty
        ? const <PriceAdjustment>[]
        : await (db.select(db.priceAdjustments)
                ..where((price) => price.targetType.equals('room'))
                ..where((price) => price.targetUuid.isIn(roomUuids))
                ..where((price) => price.isReversed.equals(false))
                ..orderBy([(price) => d.OrderingTerm.desc(price.createdAt)]))
              .get();
    final pendingByRoomUuid =
        <String, ({String effectiveHotelDay, int previousRate})?>{};
    for (final room in rooms) {
      final currentRate = _asInt(room.price);
      PriceAdjustment? latest;
      for (final row in priceRows) {
        if (row.targetUuid == room.localUuid) {
          latest = row;
          break;
        }
      }
      final effectiveDay = latest?.hotelDayKey;
      pendingByRoomUuid[room.localUuid] =
          latest == null ||
              effectiveDay == null ||
              effectiveDay.isEmpty ||
              latest.newValue.truncate() != currentRate ||
              latest.previousValue.truncate() <= 0
          ? null
          : (
              effectiveHotelDay: effectiveDay,
              previousRate: latest.previousValue.truncate(),
            );
    }

    return SettlementBatchInputs(
      roomsByNumber: roomsByNumber,
      storedRatesByBooking: storedRates,
      adjustmentsByBooking: adjustmentsByBooking,
      paidByBooking: paidByBooking,
      pendingByRoomUuid: pendingByRoomUuid,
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
    SettlementBatchInputs? batch,
  }) async {
    final room = batch != null
        ? batch.roomsByNumber[booking.roomNumber]
        : await (db.select(db.rooms)
                ..where((r) => r.roomNumber.equals(booking.roomNumber))
                ..where((r) => r.deletedAt.isNull()))
              .getSingleOrNull();
    final int currentRoomRate = _asInt(room?.price ?? 0);

    // ✅ تقسيم الإقامة عند النقل/تغيير السعر (قرار المالك): الليالي
    // المنقضية (قبل اليوم الفندقي الجاري) تحتفظ بـ baseRate المخزّن في
    // دفتر الليالي — سعر الغرفة التي قضاها فيها فعلاً — ولا تُعاد
    // تسعيرها بسعر الغرفة الجديدة. ليلة اليوم الجاري والقادمة بسعر
    // الغرفة الحالية، فيسري النقل/تغيير السعر من ليلة يومه فقط.
    // ليلة منقضية بلا سجل مخزّن تسقط احتياطياً إلى سعر الغرفة الحالية.
    final currentHotelDayKey = HotelTimeEngine.getHotelDayKey(
      dateTime: context.moment,
    );
    final storedBaseRates = batch != null
        ? (batch.storedRatesByBooking[booking.localUuid] ?? const {})
        : await _storedNightBaseRates(booking);
    final pendingPriceChange = room == null
        ? null
        : batch != null
        ? batch.pendingByRoomUuid[room.localUuid]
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

    final adjustments = batch != null
        ? (batch.adjustmentsByBooking[booking.localUuid] ?? const [])
        : await _fetchActiveAdjustments(booking);
    final legacyDiscount = booking.discountType == 'total'
        ? 0
        : _asInt(booking.discount);
    final legacyDiscountStart = _parseDateTime(booking.discountStartDate);

    var segments = _buildNightSegments(context.checkin, context.checkout);
    // مكتمل بالحالة ولو بلا actualCheckout: أفق دفتره المخزن
    // مجمّد، لا يمتد للحظة ولا يُعاد تسعيره بسعر الغرفة الحالي
    // (الأساس المخزن + التعديلات السارية، فيصل تصحيح مدير رجعي).
    if (StatusUtils.isBookingCompleted(booking.status) &&
        storedBaseRates.isNotEmpty) {
      // الدفتر مجمّد داخل نطاق الإقامة فقط: ليالٍ مولّدة بعد
      // المغادرة (أفق توليد تجاوزها) لا تمدّ الإقامة ولا مستحقها.
      final rangeKeys = segments.map((s) => s.hotelDayKey).toSet();
      final storedDays = storedBaseRates.keys.where(rangeKeys.contains).toList()
        ..sort();
      // دفتر ناقص عن نطاق الإقامة (ليلة جارية لم تُولّد بعد)
      // لا يختصر الإقامة: النطاق يحكم والأساس المخزن يطبق
      // على لياليه داخل التفصيل كالمعتاد.
      if (storedDays.length == segments.length) {
        segments = [
          for (final key in storedDays)
            _NightSegment(
              hotelDayKey: key,
              start: DateTime.parse(key),
              end: DateTime.parse(key).add(const Duration(days: 1)),
            ),
        ];
      }
    }
    final breakdown = <NightlyBreakdown>[];
    final adjustmentIndex = SettlementAdjustmentIndex(adjustments);

    for (final segment in segments) {
      final nightKey = segment.hotelDayKey;
      final baseRate = baseRateForNight(nightKey);

      // بلا تعديلات ولا خصم قديم: لا تحليل تاريخ لكل ليلة (إقامة
      // طويلة = آلاف الليالي في إعادة بناء الاستعادة).
      final nightAdjustments = adjustments.isEmpty && legacyDiscount <= 0
          ? (total: 0, applied: const <AppliedAdjustment>[])
          : _adjustmentsForNight(
              nightDate: DateTime.parse(nightKey),
              segments: segments,
              adjustments: adjustments,
              adjustmentIndex: adjustmentIndex,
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
          // ليلة ماضية بلا أساس مخزن لا تُقدَّم بسعر الغرفة
          // الحالية كحقيقة: baseKnown=false حتى ترفض التسوية
          // إعادة تسعيرها أو تعلّمها في المعاينة.
          baseKnown:
              nightKey.compareTo(currentHotelDayKey) >= 0 ||
              (storedBaseRates[nightKey] ?? 0) > 0,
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

  Future<FinancialSummary> _buildFinancialSummary(
    Booking booking, {
    required List<NightlyBreakdown> breakdown,
    required int totalNights,
    SettlementBatchInputs? batch,
  }) async {
    final subtotal = breakdown.fold<int>(
      0,
      (sum, night) => sum + night.baseRate,
    );
    int totalAdjustments = breakdown.fold<int>(
      0,
      (sum, night) => sum + night.adjustmentAmount,
    );

    // صافي موقّع: فائض خصم ليلة يقاصّ ليالٍ أخرى ولا يُقصّ
    // بجمع النهائيات المقصوصة عند صفر وحدها.
    final signedDue = subtotal + totalAdjustments;
    int totalDue = signedDue < 0 ? 0 : signedDue;

    final totalDiscount = booking.discountType == 'total'
        ? _asInt(booking.discount)
        : 0;
    if (totalDiscount > 0) {
      // لا ليالٍ مجانية من خصم كلي مخزّن: حدّ ريال لكل ليلة
      // موجبة عند التوزيع التناسبي — نفس أرضية محرك التسوية
      // (minNetTotal) فلا تختلف البطاقة عن المستحق.
      final floor = GuestSettlementEngine.minNetTotal(
        breakdown.map((n) => n.baseRate + n.adjustmentAmount),
      );
      final floorDue = floor < totalDue ? floor : totalDue;
      final discountedDue = (signedDue - totalDiscount).clamp(
        floorDue,
        totalDue,
      );
      totalAdjustments -= totalDue - discountedDue;
      totalDue = discountedDue;
    }
    // فائض لا يقاصّ مستحقاً قائماً: مرئي محفوظ لا نقدي بلا مدفوع.
    final excessDiscount = totalDue - (signedDue - totalDiscount) > 0
        ? totalDue - (signedDue - totalDiscount)
        : 0;

    final totalPaid = batch != null
        ? (batch.paidByBooking[booking.localUuid] ?? 0)
        : await _getTotalPayments(booking);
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
      excessDiscount: excessDiscount,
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
          // الكيان المحفوظ كاملاً + لقطة ما قبل الإخفاء (نظير
          // Kotlin enqueueObject(deleted, baseObject = current)).
          final savedRows =
              await (db.select(db.bookingNights)..where(
                    (n) => n.localUuid.isIn(
                      beyond.map((night) => night.localUuid).toList(),
                    ),
                  ))
                  .get();
          final savedByUuid = {
            for (final row in savedRows) row.localUuid: row,
          };
          await _outboxDao.mergeBatch([
            for (final night in beyond)
              if (savedByUuid[night.localUuid] != null)
                <String, dynamic>{
                  'entity': 'booking_nights',
                  'op': 'update',
                  'localUuid': night.localUuid,
                  'payload': savedByUuid[night.localUuid]!.toJson(),
                  'basePayload': night.toJson(),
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
    final adjustmentIndex = SettlementAdjustmentIndex(adjustments);

    for (var i = 0; i < nights.length; i++) {
      final night = nights[i];
      final segment = segments[i];
      final baseRate = _storedBaseRate(night);
      final nightDate = DateTime.tryParse(night.hotelDayKey);
      final nightAdjustments = nightDate == null
          ? (total: night.adjustment.truncate(), applied: <AppliedAdjustment>[])
          : _adjustmentsForNight(
              nightDate: nightDate,
              segments: segments,
              adjustments: adjustments,
              adjustmentIndex: adjustmentIndex,
              legacyDiscount: legacyDiscount,
              legacyDiscountStart: legacyDiscountStart,
            );
      final applied = hasCurrentAdjustmentSource
          ? nightAdjustments.applied
          : <AppliedAdjustment>[];
      final adjustmentTotal = hasCurrentAdjustmentSource
          ? nightAdjustments.total
          : night.adjustment.truncate();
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
          night.finalRate.truncate() == finalRate &&
          night.nightlyRate.truncate() == finalRate &&
          night.adjustment.truncate() == adjustmentTotal &&
          night.baseRate.truncate() == baseRate;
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
      // الكيان المحفوظ كاملاً لا {localUuid} وحده — حمولة رقيقة
      // فوق create معلّق كانت تمسح الأسعار؛ والأساس صف ما قبل
      // إعادة التسعير (نظير Kotlin baseObject = entity).
      final savedRows =
          await (db.select(db.bookingNights)..where(
                (n) => n.id.isIn(changed.map((night) => night.id).toList()),
              ))
              .get();
      final savedById = {for (final row in savedRows) row.id: row};
      await _outboxDao.mergeBatch([
        for (final night in changed)
          if (savedById[night.id] != null)
            <String, dynamic>{
              'entity': 'booking_nights',
              'op': 'update',
              'localUuid': night.localUuid,
              'payload': savedById[night.id]!.toJson(),
              'basePayload': night.toJson(),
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
    // مبالغ صحيحة بلا كسور: القطع نحو الصفر (100.5 ← 100) لا التقريب.
    final base = night.baseRate.truncate();
    if (base > 0) {
      return base;
    }
    final recordedFinal = night.finalRate > 0
        ? night.finalRate.truncate()
        : night.nightlyRate.truncate();
    final derived = recordedFinal - night.adjustment.truncate();
    return derived < 0 ? 0 : derived;
  }

  /// baseRate المخزّن لكل ليلة في دفتر الليالي (مفتاح اليوم الفندقي).
  Future<Map<String, int>> _storedNightBaseRates(Booking booking) async {
    final nights =
        await (db.select(db.bookingNights)
              ..where(
                (n) =>
                    n.bookingLocalId.equals(booking.id) |
                    n.bookingUuidCache.isIn(
                      BookingPaymentMatcher.uuidCandidates(booking.localUuid),
                    ),
              )
              ..where((n) => n.deletedAt.isNull())
              ..orderBy([(n) => d.OrderingTerm.asc(n.updatedAt)]))
            .get();
    final rates = <String, int>{};
    for (final night in nights) {
      final base = _storedBaseRate(night);
      if (base > 0) {
        rates[night.hotelDayKey] = base;
      }
    }
    return rates;
  }

  /// آخر تغيير سعر غرفة مسجّل لم يسرِ بعد وما زال سعر الغرفة الحالي
  /// هو قيمته الجديدة — قبل تاريخ سريانه يبقى السعر السابق.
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
    if (latest.newValue.truncate() != currentRoomRate) {
      return null;
    }
    final previousRate = latest.previousValue.truncate();
    if (previousRate <= 0) {
      return null;
    }
    return (effectiveHotelDay: effectiveHotelDay, previousRate: previousRate);
  }

  /// تعديلات ليلة واحدة (سعر إضافي/خصم) ضمن نطاق شرائح الإقامة المعطى.
  ({int total, List<AppliedAdjustment> applied}) _adjustmentsForNight({
    required DateTime nightDate,
    required List<_NightSegment> segments,
    required List<BookingPriceAdjustment> adjustments,
    SettlementAdjustmentIndex? adjustmentIndex,
    required int legacyDiscount,
    required DateTime? legacyDiscountStart,
  }) {
    final applied = <AppliedAdjustment>[];
    int adjustmentTotal = 0;
    // حصص اليوم من فهرس مُحلَّل مرة واحدة: total يوزع على كامل
    // مدة فترته المعلنة بحصص صحيحة مجموعها المبلغ تماماً، وبلا
    // نهاية مرة واحدة في يوم السريان — لا يُحمّل كله على ليلة
    // ثم يُقصّ ويضيع باقيه، ولا يمتد زوراً خارج فترته.
    final shares = (adjustmentIndex ?? SettlementAdjustmentIndex(adjustments))
        .sharesForDay(
          DateTime.utc(nightDate.year, nightDate.month, nightDate.day),
        );

    for (final adj in adjustments) {
      final isDiscount = adj.adjustmentType == 0;
      final signedShare = shares[adj.localUuid] ?? 0;
      if (signedShare == 0) {
        continue;
      }
      final adjAmount = signedShare.abs();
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

    // مسند محسوب موحّد بسياق هذا الحجز: ملغاة بعلامة
    // voided_at/void_reason ورد CHECKOUT_REFUND ما دام الحجز بلا
    // مغادرة فعلية خارج المدفوع (SQL أعلاه يستبعد العلم فقط).
    final countedPredicate = CountedPaymentPredicate([booking]);
    final payments = rawPayments.where(
      (payment) =>
          BookingPaymentMatcher.matches(payment, booking) &&
          countedPredicate(payment),
    );
    return payments.fold<int>(0, (sum, p) => sum + _asInt(p.amount));
  }

  /// جلب التعديلات النشطة باتحاد روابط الحجز (UUID/رقمي) — نفس
  /// الجلب في إدارة الضيوف والدفع والمغادرة. لا فلتر `room_number`:
  /// الغرفة تتغير بالنقل وفترة الغرفة القديمة تاريخ يجب أن يبقى
  /// محسوباً بمقطعه (خطة التسوية مرحلة 1/3)، والربط الصحيح
  /// بالحجز والفترة. ولا إسقاط صامت لتخفيض بلا سبب. الاستثناء
  /// الوحيد سجلات `legacy_discount` (مسارها خصم الحجز نفسه،
  /// تمريرها هنا تخفيض مزدوج).
  Future<List<BookingPriceAdjustment>> _fetchActiveAdjustments(
    Booking booking,
  ) async {
    final uuidCandidates = BookingPaymentMatcher.uuidCandidates(
      booking.localUuid,
    );
    final raw =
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
    // اتحاد الروابط قد يكرر الصف نفسه عبر أكثر من رابط — الهوية UUID.
    final byUuid = <String, BookingPriceAdjustment>{};
    for (final adj in raw) {
      if (adj.reason == 'legacy_discount') continue;
      byUuid[adj.localUuid] = adj;
    }
    return byUuid.values.toList(growable: false);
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
      final tombstoneBases = <BookingNight>[];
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
          tombstoneBases.add(night);
        }
      }
      if (tombstoneBases.isNotEmpty) {
        final savedRows =
            await (db.select(db.bookingNights)..where(
                  (n) => n.localUuid.isIn(
                    tombstoneBases.map((night) => night.localUuid).toList(),
                  ),
                ))
                .get();
        final savedByUuid = {for (final row in savedRows) row.localUuid: row};
        await _outboxDao.mergeBatch([
          for (final night in tombstoneBases)
            if (savedByUuid[night.localUuid] != null)
              <String, dynamic>{
                'entity': 'booking_nights',
                'op': 'update',
                'localUuid': night.localUuid,
                'payload': savedByUuid[night.localUuid]!.toJson(),
                'basePayload': night.toJson(),
                'clientTs': stamp,
              },
        ]);
      }

      int sequence = 0;
      // ليالٍ مكتوبة فعلاً لرفعها بكيانها المحفوظ كاملاً بعد
      // الكتابة (نظير Kotlin enqueueObject insert/update +
      // baseObject للصف القائم) — بلا تغيير أي طابع/هوية.
      final writtenNights =
          <({String localUuid, String op, BookingNight? base})>[];
      // نظير Kotlin d679e9dac7: خريطة الليالي الحية تُحدَّث فور
      // إحياء ليلة أو إدراجها، فلا يتعامل باقي الحلقة مع خريطة
      // قديمة فيولّد ليلة مكررة لنفس اليوم الفندقي.
      final handledDays = <String>{};
      await db.batch((batch) async {
        for (final night in breakdown) {
          if (!handledDays.add(night.hotelDayKey)) {
            continue;
          }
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
            if (enqueueOutbox) {
              writtenNights.add((
                localUuid: current.localUuid,
                op: 'update',
                base: current,
              ));
            }
          } else {
            // ② ليلة جديدة — UUID حتمي من (booking.localUuid, hotelDayKey)
            // ON CONFLICT(local_uuid) DO UPDATE لا insertOrReplace:
            // صف قائم بنفس الـ UUID الحتمي لكن بروابط قديمة
            // (bookingLocalId/bookingUuidCache لا يطابقان هذا الحجز فلم
            // يظهر في existingByDay) يُحدَّث في مكانه محافظاً على id
            // المحلي بدل حذفه وإعادة إدراجه، وتعارض
            // unique(booking_local_id, hotel_day_key) مع ليلة أخرى
            // يرمي خطأً صريحاً بدل حذفها صمتاً. deletedAt يُصفَّر
            // صراحةً ليبقى إحياء الصف المحذوف ناعماً كما كان.
            final newNight = BookingNightsCompanion(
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
              deletedAt: const d.Value(null),
              deletedAtIso: const d.Value(null),
            );
            batch.insert(
              db.bookingNights,
              newNight,
              onConflict: d.DoUpdate(
                (_) => newNight,
                target: [db.bookingNights.localUuid],
              ),
            );
            if (enqueueOutbox) {
              writtenNights.add((
                localUuid: localUuidForNight(night),
                op: 'create',
                base: null,
              ));
            }
          }
        }
      });
      if (writtenNights.isNotEmpty) {
        final savedRows =
            await (db.select(db.bookingNights)..where(
                  (n) => n.localUuid.isIn(
                    writtenNights.map((w) => w.localUuid).toList(),
                  ),
                ))
                .get();
        final savedByUuid = {for (final row in savedRows) row.localUuid: row};
        await _outboxDao.mergeBatch([
          for (final written in writtenNights)
            if (savedByUuid[written.localUuid] != null)
              <String, dynamic>{
                'entity': 'booking_nights',
                'op': written.op,
                'localUuid': written.localUuid,
                'payload': savedByUuid[written.localUuid]!.toJson(),
                if (written.base != null) 'basePayload': written.base!.toJson(),
                'clientTs': stamp,
              },
        ]);
      }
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
    // تاريخ بلا وقت يوم فندقي بذاته يبدأ 14:01 — منتصف الليل
    // كان يرجعه لليوم السابق فيضيف ليلة قبل الدخول.
    DateTime? hotelDayMoment(String? raw) {
      final parsed = _parseDateTime(raw);
      if (parsed == null) return null;
      if ((raw?.trim().length ?? 0) == 10) {
        return DateTime(
          parsed.year,
          parsed.month,
          parsed.day,
          HotelTimeEngine.boundaryHour,
          HotelTimeEngine.boundaryMinute,
        );
      }
      return parsed;
    }

    final checkin = hotelDayMoment(booking.checkinDate) ?? moment;
    final plannedCheckout = hotelDayMoment(booking.checkoutDate);
    final actualCheckout = hotelDayMoment(booking.actualCheckout);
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
      // بلا كسور عشرية: القطع نحو الصفر (لصق 100.5 يعطي 100).
      // غير المنتهي صفر لا انهيار truncate.
      return value.isFinite ? value.truncate() : 0;
    }
    if (value is String) {
      final parsed = double.tryParse(value);
      return int.tryParse(value) ??
          (parsed != null && parsed.isFinite ? parsed.truncate() : 0);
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

  /// عدد ليالي التمديد التي يغطيها فائض دفعة، بسعر الليالي المستقبلية
  /// الحدي (فرق المستحق قبل/بعد كل ليلة مضافة — الخصم الكلي مجمّد
  /// فلا يخفّض سعر التمديد، ولا متوسط الماضي). يُمدَّد حتى يغطي
  /// المستحقُّ الإضافي الفائضَ كاملاً.
  Future<int> calculateSurplusExtensionNights(
    Booking booking, {
    required DateTime currentCheckout,
    required int surplus,
  }) async {
    if (surplus <= 0) {
      throw ArgumentError.value(surplus, 'surplus');
    }
    for (var nights = 1; nights <= 365; nights++) {
      final charge = await calculateManualExtensionCharge(
        booking,
        currentCheckout: currentCheckout,
        newCheckout: currentCheckout.add(Duration(days: nights)),
        additionalNights: nights,
      );
      if (charge >= surplus) {
        return nights;
      }
    }
    throw StateError('Unable to price surplus extension within a year');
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
