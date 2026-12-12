package com.marina.marina.data.repository

import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingPriceAdjustmentsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.domain.model.AppliedAdjustment
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingCalculationResult
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.FinancialSummary
import com.marina.marina.domain.model.NightlyBreakdown
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton

/**
 * محرك الحساب التفصيلي للحجز — P0-2 من `PLAN_SYNC_FIELDS_CALCULATIONS.md`
 * §2.2، نظير `enhanced_booking_calculation_service.dart` في الفرع المرجعي
 * (مسار التنفيذ في data/repository لا domain/util لأنه يحقن DAOs — نفس
 * قاعدة الطبقات §1: التنفيذات تعيش في data وتُغلف عبر domain).
 *
 * ما يضيفه فوق [BookingFinancials.calculate]:
 *  • تفكيك ليلي [NightlyBreakdown] — لكل ليلة مفتاح يومها الفندقي وسعرها
 *    الأساسي وتعديلاتها وسعرها النهائي، من دفتر الليالي المخزن أو بإعادة
 *    البناء لصف بلا ليالٍ (سحبٌ أب متأخر).
 *  • [FinancialSummary] القابلة للقراءة المباشرة في الشاشات والتقارير.
 *  • [recalculateAfterSync] — إعادة بناء الحقول المخزنة بعد كل سحب مؤثر
 *    (الشبكة نفسها في BookingDerivedRefreshService.DERIVED_REFRESH_ENTITIES).
 *  • [refreshCompletedStay] — الإجمالي من الليالي المخزنة فقط لحجز مكتمل:
 *    لياليه مجمدة ولا تُعاد تسعيرها بسعر الغرفة الحالي (نظير
 *    `isFrozenCompletedStay` + `_refreshCompletedStay` في Dart).
 *
 * قرار LWW لا يتأثر: التحديث عبر [BookingsDao.updateFinancialCache] الذي
 * لا يمس طوابع المزامنة ولا يدرج في الـoutbox — نفس عقد DerivedRefresh.
 */
@Singleton
class EnhancedBookingCalculationService @Inject constructor(
    private val bookingsDao: BookingsDao,
    private val nightsDao: BookingNightsDao,
    private val roomsDao: RoomsDao,
    private val paymentsDao: PaymentsDao,
    private val bookingPriceAdjustmentsDao: BookingPriceAdjustmentsDao
) {

    private val gson = Gson()
    private val adjustmentsTokenType = object : TypeToken<List<AppliedAdjustment>>() {}.type

    // ─── الحساب الموحّد ──────────────────────────────────────────

    /**
     * الحساب الكامل لحجز واحد: تفكيك ليلي + ملخص مالي + حقول الاشتقاق.
     * لحظة الحساب موحدة عبر [nowMillis] (توقيت آسيا/أدن داخلياً عبر
     * [HotelTimeEngine]) لتطابق Dart `EnhancedBookingCalculationService(now)`.
     */
    suspend fun calculateForBooking(
        booking: Booking,
        nowMillis: Long = System.currentTimeMillis()
    ): BookingCalculationResult {
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate) ?: nowMillis
        val checkoutMillis = HotelTimeEngine.parseDate(booking.actualCheckout)
        val effectiveCheckout = checkoutMillis ?: nowMillis
        val breakdown = buildNightlyBreakdown(booking, nowMillis)
        val summary = buildFinancialSummary(booking, breakdown, loadPayments(booking.id))
        return BookingCalculationResult(
            breakdown = breakdown,
            financialSummary = summary,
            checkin = checkinMillis,
            checkout = checkoutMillis,
            bookingActive = StatusUtils.isBookingActive(booking.status),
            stayDurationIso =
                "${HotelTimeEngine.formatIso(checkinMillis)}/${HotelTimeEngine.formatIso(effectiveCheckout)}",
            lastNightEpoch = resolveLastNightEpoch(breakdown, effectiveCheckout),
            hotelDayCheckin = HotelTimeEngine.hotelDayKey(checkinMillis),
            hotelDayCheckout = HotelTimeEngine.hotelDayKey(effectiveCheckout)
        )
    }

    // ─── التفكيك الليلي ──────────────────────────────────────────

    /**
     * تفكيك كل ليلة: دفتر الليالي المخزن هو المصدر (أسعار مجمدة فعلها)،
     * وصف بلا دفتر يُعاد بناؤه من سعر الغرفة الحالي وخصم الحجز وتعديلات
     * booking_price_adjustments النشطة (نظير `_buildNightlyBreakdown` l.399).
     */
    suspend fun buildNightlyBreakdown(
        booking: Booking,
        nowMillis: Long = System.currentTimeMillis()
    ): List<NightlyBreakdown> {
        val stored = nightsDao.getByBooking(booking.id)
            .map { it.toDomain() }
            .sortedBy { it.sequence }
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate) ?: return emptyList()
        val actualCheckout = HotelTimeEngine.parseDate(booking.actualCheckout)
        // Completed stays are historical ledgers: never re-price them from the
        // current room rate. Active stays must be rebuilt from the current
        // moment so crossing 14:01 can add a night.
        if (actualCheckout != null && actualCheckout <= nowMillis && stored.isNotEmpty()) {
            return stored.map { it.toBreakdown() }
        }
        val checkoutMillis = actualCheckout ?: nowMillis
        val effectiveCheckout = if (checkoutMillis > checkinMillis) checkoutMillis
        else checkinMillis + 60_000L
        val nightsCount = HotelTimeEngine.nightsWithCutoff(checkinMillis, effectiveCheckout)
        if (nightsCount <= 0) return emptyList()

        val roomRate = roomsDao.getByNumber(booking.roomNumber)?.price ?: 0.0
        val firstDayStart = HotelTimeEngine.hotelDayStart(checkinMillis)
        val segments = (0 until nightsCount).map { index ->
            val start = if (index == 0) checkinMillis else firstDayStart + index * DAY_MILLIS
            val end = if (index == nightsCount - 1) effectiveCheckout
            else firstDayStart + (index + 1) * DAY_MILLIS
            NightSegment(
                key = HotelTimeEngine.hotelDayKey(firstDayStart + index * DAY_MILLIS),
                start = start,
                end = maxOf(end, start + 60_000L)
            )
        }
        val nightKeys = segments.map { it.key }
        val adjustments = activeAdjustments(booking)

        // الخصم الليلي القديم: أول ليالٍ `discountedNights` تحمل خصم الحجز
        // (نفس تقسيم BookingFinancials للخطة الاحتياطية).
        val discountedNights = if (booking.discount > 0 && booking.discountType == "per_night") {
            HotelTimeEngine.countNightsWithDiscount(checkinMillis, checkoutMillis, booking.discountStartDate)
        } else {
            0
        }
        val discountedRate = (roomRate - booking.discount).coerceIn(0.0, roomRate)

        return segments.mapIndexed { index, segment ->
            val key = segment.key
            var baseRate = roomRate
            var adjustmentAmount = 0.0
            val applied = mutableListOf<AppliedAdjustment>()

            if (booking.discount > 0 && booking.discountType == "per_night" && index < discountedNights) {
                val perNight = -(roomRate - discountedRate)
                adjustmentAmount += perNight
                applied.add(
                    AppliedAdjustment(
                        uuid = "legacy-discount",
                        type = "per_night",
                        amount = perNight,
                        reason = "discountStartDate: ${booking.discountStartDate.orEmpty()}".trim()
                    )
                )
            }

            // تعديلات booking_price_adjustments النشطة على هذا اليوم الفندقي.
            adjustments.filter { key.coversHotelDayKey(it) }.forEach { adjustment ->
                val amount = adjustment.nightAmount(key, nightKeys)
                if (amount != 0.0) {
                    adjustmentAmount += amount
                    applied.add(
                        AppliedAdjustment(
                            uuid = adjustment.localUuid.ifBlank { adjustment.effectiveHotelDay },
                            type = adjustment.adjustmentMode?.ifBlank { "per_night" } ?: "per_night",
                            amount = amount,
                            reason = adjustment.reason,
                            appliedBy = adjustment.appliedBy
                        )
                    )
                }
            }

            // الخصم الكلي (total) يُوزَّع نصياً على الليالي — نفس توزيع Dart
            // (l.504-508) مع حصّة الكسر على الليلة الأخيرة، ثم يُقيَّد كل
            // سعر نهائي عند الصفر.
            if (booking.discount > 0 && booking.discountType == "total") {
                val share = booking.discount / nightsCount
                val appliedShare = if (index == 0) {
                    booking.discount - share * (nightsCount - 1)
                } else {
                    share
                }
                adjustmentAmount -= appliedShare
                applied.add(
                    AppliedAdjustment(
                        uuid = "total-discount",
                        type = "total",
                        amount = -appliedShare,
                        reason = "booking total discount"
                    )
                )
            }

            NightlyBreakdown(
                hotelDayKey = key,
                nightStart = HotelTimeEngine.formatIso(segment.start),
                nightEnd = HotelTimeEngine.formatIso(segment.end),
                baseRate = baseRate,
                adjustmentAmount = adjustmentAmount,
                // Keep every nightly price within the documented safety band:
                // [0, 100 * base rate]. This also protects against malformed or
                // duplicated remote adjustments without hiding the raw ledger.
                finalRate = (baseRate + adjustmentAmount).coerceIn(0.0, baseRate * 100.0),
                appliedAdjustments = applied
            )
        }
    }

    // ─── الملخص المالي ───────────────────────────────────────────

    /**
     * الملخص من التفكيك: المستحق = Σ السعر النهائي (الخصم الكلي مثبت داخل
     * الليالي)، والمدفوع يستثني الملغاة والأرصدة المعلقة — نفس فلتر
     * BookingFinancials (Dart l.402-433)، والمتبقي يُحفظ سالباً (رصيد دائن).
     */
    // booking محفوظ توافقيّاً في توقيع الـAPI (المستدعون يمرّره موضعياً) —
    // الملخص يُشتق حصراً من الليالي المفكّكة والدفعات.
    @Suppress("UNUSED_PARAMETER")
    fun buildFinancialSummary(
        booking: Booking,
        breakdown: List<NightlyBreakdown>,
        payments: List<Payment>
    ): FinancialSummary {
        val subtotal = breakdown.sumOf { it.baseRate }
        val totalAdjustments = breakdown.sumOf { it.adjustmentAmount }
        val totalDue = breakdown.sumOf { it.finalRate }
        val totalPaid = validPayments(payments).sumOf { it.amount }
        val remaining = totalDue - totalPaid
        return FinancialSummary(
            subtotal = subtotal,
            totalAdjustments = totalAdjustments,
            totalDue = totalDue,
            totalPaid = totalPaid,
            remainingBalance = remaining,
            totalNights = breakdown.size,
            isFullyPaid = remaining <= 0
        )
    }

    // ─── إعادة الحساب بعد السحب ──────────────────────────────────

    /**
     * إعادة بناء الإجماليات المخزنة لحجز واحد بعد دورة سحب مؤثرة — يُستدعى
     * لكل كيان في BookingDerivedRefreshService.DERIVED_REFRESH_ENTITIES
     * (bookings/booking_nights/payments/price_adjustments/
     * booking_price_adjustments/payment_voids) عبر بوابة affectsDerived.
     *
     * @return true إذا أُعيد البناء فعلاً.
     */
    suspend fun recalculateAfterSync(
        bookingId: Long,
        nowMillis: Long = System.currentTimeMillis()
    ): Boolean {
        val booking = bookingsDao.getById(bookingId)?.toDomain() ?: return false
        val result = calculateForBooking(booking, nowMillis)
        bookingsDao.updateFinancialCache(
            id = bookingId,
            nights = result.financialSummary.totalNights,
            due = result.financialSummary.totalDue,
            paid = result.financialSummary.totalPaid,
            remaining = result.financialSummary.remainingBalance,
            fullyPaid = result.financialSummary.isFullyPaid,
            stayDurationIso = result.stayDurationIso,
            lastNightEpoch = result.lastNightEpoch,
            hotelDayCheckin = result.hotelDayCheckin,
            hotelDayCheckout = result.hotelDayCheckout
        )
        return true
    }

    /** Materialize an active calculation without replacing rows blindly. */
    suspend fun rebuildActiveNights(
        booking: Booking,
        breakdown: List<NightlyBreakdown>,
        enqueueOutbox: Boolean
    ) {
        val now = System.currentTimeMillis() / 1000L
        val desired = breakdown.map { it.hotelDayKey }.toSet()
        nightsDao.getByBooking(booking.id).forEach { current ->
            if (current.hotelDayKey !in desired) {
                nightsDao.update(current.copy(
                    deletedAt = now,
                    updatedAt = now,
                    lastModified = if (enqueueOutbox) now else current.lastModified,
                    version = current.version + 1
                ))
            }
        }
        breakdown.forEachIndexed { index, night ->
            val current = nightsDao.getByNaturalKey(booking.id, night.hotelDayKey)
            val appliedJson = night.appliedAdjustments.takeIf { it.isNotEmpty() }
                ?.let { gson.toJson(it) }
            val appliedUuid = night.appliedAdjustments.singleOrNull()?.uuid
            val stableUuid = current?.localUuid?.takeIf { it.isNotBlank() }
                ?: UUID.nameUUIDFromBytes(
                    "${booking.localUuid}|${night.hotelDayKey}".toByteArray(Charsets.UTF_8)
                ).toString()
            val base = current ?: com.marina.marina.data.local.entity.BookingNightEntity(
                bookingLocalId = booking.id,
                hotelDayKey = night.hotelDayKey,
                nightStart = night.nightStart,
                nightEnd = night.nightEnd,
                localUuid = stableUuid,
                createdAt = now,
                origin = "derived",
                bookingUuidCache = booking.localUuid
            )
            nightsDao.insert(base.copy(
                id = base.id,
                bookingLocalId = booking.id,
                bookingUuidCache = booking.localUuid,
                hotelDayKey = night.hotelDayKey,
                nightStart = night.nightStart,
                nightEnd = night.nightEnd,
                nightlyRate = night.finalRate,
                baseRate = night.baseRate,
                adjustment = night.adjustmentAmount,
                finalRate = night.finalRate,
                appliedAdjustmentUuid = appliedUuid,
                appliedAdjustmentsJson = appliedJson,
                sequence = index,
                deletedAt = null,
                updatedAt = now,
                lastModified = if (enqueueOutbox) now else base.lastModified,
                version = if (current == null) 1 else current.version + 1,
                localUuid = stableUuid,
                origin = if (current == null) "derived" else base.origin
            ))
        }
    }

    // ─── الإقامة المكتملة (مجمّدة) ───────────────────────────────

    /**
     * حجز مكتمل بليالٍ مخزنة: الإجمالي من الليالي المخزنة فقط — لا يُعاد
     * تسعيرها بسعر الغرفة الحالي (نظير `_refreshCompletedStay` في Dart).
     * عدد الليالي يبقى [Booking.calculatedNights] المخزن ولا ينمو مع الزمن.
     * صف مكتمل بلا ليالٍ يتولاه مسار التقدير في BookingDerivedRefreshService.
     *
     * @return true إذا أُعيد البناء من ليالٍ مخزنة فعلاً.
     */
    suspend fun refreshCompletedStay(
        booking: Booking
    ): Boolean {
        val stored = nightsDao.getByBooking(booking.id)
        if (stored.isEmpty()) return false
        val ordered = stored.sortedBy { it.sequence }
        val nightKeys = ordered.map { it.hotelDayKey }
        val adjustments = activeAdjustments(booking)
        val hasCurrentSource = adjustments.isNotEmpty() ||
            (booking.discount > 0 && booking.discountType != "total")
        val discountedNights = if (booking.discount > 0 && booking.discountType == "per_night") {
            val checkin = HotelTimeEngine.parseDate(booking.checkinDate)
            val checkout = HotelTimeEngine.parseDate(booking.actualCheckout)
            if (checkin != null) HotelTimeEngine.countNightsWithDiscount(
                checkin, checkout, booking.discountStartDate
            ) else 0
        } else 0
        val now = System.currentTimeMillis() / 1000L
        val breakdown = ordered.mapIndexed { index, entity ->
            val historicalBase = if (entity.baseRate > 0) entity.baseRate
            else (entity.finalRate.takeIf { it > 0 } ?: entity.nightlyRate) - entity.adjustment
            val adjustment = if (!hasCurrentSource) entity.adjustment else {
                var value = 0.0
                if (index < discountedNights) value -= kotlin.math.abs(booking.discount)
                adjustments.filter { entity.hotelDayKey.coversHotelDayKey(it) }
                    .forEach { value += it.nightAmount(entity.hotelDayKey, nightKeys) }
                value
            }
            val final = (historicalBase + adjustment).coerceIn(0.0, historicalBase * 100.0)
            val json = if (hasCurrentSource) {
                val applied = adjustments.filter { entity.hotelDayKey.coversHotelDayKey(it) }
                    .map { AppliedAdjustment(it.localUuid, it.adjustmentMode ?: "per_night", it.amount, it.reason, it.appliedBy) }
                applied.takeIf { it.isNotEmpty() }?.let { gson.toJson(it) }
            } else entity.appliedAdjustmentsJson
            if (entity.baseRate != historicalBase || entity.adjustment != adjustment ||
                entity.finalRate != final || entity.nightlyRate != final) {
                nightsDao.update(entity.copy(
                    baseRate = historicalBase,
                    adjustment = adjustment,
                    finalRate = final,
                    nightlyRate = final,
                    appliedAdjustmentsJson = json,
                    appliedAdjustmentUuid = null,
                    updatedAt = now,
                    lastModified = entity.lastModified
                ))
            }
            NightlyBreakdown(
                hotelDayKey = entity.hotelDayKey,
                nightStart = entity.nightStart,
                nightEnd = entity.nightEnd,
                baseRate = historicalBase,
                adjustmentAmount = adjustment,
                finalRate = final,
                appliedAdjustments = parseAppliedAdjustments(json)
            )
        }
        val summary = buildFinancialSummary(booking, breakdown, loadPayments(booking.id))
        bookingsDao.updateFinancialCache(
            id = booking.id,
            nights = ordered.size,
            due = summary.totalDue,
            paid = summary.totalPaid,
            remaining = summary.remainingBalance,
            fullyPaid = summary.isFullyPaid
        )
        return true
    }

    // ─── مساعدات ─────────────────────────────────────────────────

    private suspend fun loadPayments(bookingId: Long): List<Payment> =
        paymentsDao.getByBookingOnce(bookingId).map { it.toDomain() }

    private fun validPayments(payments: List<Payment>): List<Payment> =
        payments.filter { !it.isVoided && !it.isPendingBalance }

    private fun BookingNight.toBreakdown(): NightlyBreakdown {
        val base = if (baseRate > 0) baseRate else nightlyRate
        val final = if (finalRate > 0) finalRate else nightlyRate
        return NightlyBreakdown(
            hotelDayKey = hotelDayKey,
            nightStart = nightStart,
            nightEnd = nightEnd,
            baseRate = base,
            adjustmentAmount = adjustment,
            // Remote/legacy rows are subject to the same safety band as
            // synthesized nights before they contribute to a total.
            finalRate = final.coerceIn(0.0, base * 100.0),
            appliedAdjustments = parseAppliedAdjustments(appliedAdjustmentsJson)
        )
    }

    private fun parseAppliedAdjustments(json: String?): List<AppliedAdjustment> {
        if (json.isNullOrBlank()) return emptyList()
        return try {
            gson.fromJson(json, adjustmentsTokenType) ?: emptyList()
        } catch (_: Exception) {
            emptyList()
        }
    }

    private suspend fun activeAdjustments(booking: Booking): List<BookingPriceAdjustmentEntity> =
        booking.localUuid.takeIf { it.isNotBlank() }
            ?.let { bookingPriceAdjustmentsDao.getActiveByBooking(it) }
            .orEmpty()

    /**
     * مفاتيح الأيام الفندقية للليالي: ليلة الدخول يوم فندق الدخول نفسه
     * (قبل 14:01 يعيده المحرك لليوم السابق — متسق مع nightsWithCutoff)،
     * وكل ليلة تالية + يوم فندقي. التثبيت عند 14:01 (بداية اليوم الفندقي)
     * لا منتصف الليل — وإلا انتمى المرساة لليوم السابق وزاحفت المفاتيح.
     */
    private fun buildNightKeys(checkinMillis: Long, nightsCount: Int): List<String> {
        val firstKey = HotelTimeEngine.hotelDayKey(checkinMillis)
        val dayStart = HotelTimeEngine.parseDate("$firstKey 14:01:00") ?: checkinMillis
        return (0 until nightsCount).map { offset ->
            HotelTimeEngine.hotelDayKey(dayStart + offset * 86_400_000L)
        }
    }

    private fun nextNightKey(key: String, nightKeys: List<String>): String =
        nightKeys.getOrNull(nightKeys.indexOf(key) + 1) ?: key

    /** هل هذا اليوم الفندقي داخل نطاق التعديل؟ [effectiveHotelDay .. endHotelDay] شامل. */
    private fun String.coversHotelDayKey(adjustment: BookingPriceAdjustmentEntity): Boolean =
        when {
            this < adjustment.effectiveHotelDay -> false
            adjustment.endHotelDay.isNullOrBlank() -> this == adjustment.effectiveHotelDay
            else -> this <= adjustment.endHotelDay
        }

    /**
     * نصيب ليلة من التعديل: `per_night` المبلغ كاملاً لكل ليلة في النطاق،
     * و`total` يُوزَّع بالحصة الصحيحة مع حصّة الكسر كاملة على الليلة الأولى
     * المتأثرة (عقد الاختبار totalAdjustmentRemainderIsPlacedOnFirstAffectedNight
     * ونظير توزيع Dart) — المجموع يبقى مثبتاً بلا كسور فلسية، والإشارة
     * تُطبَّق بعد التوزيع من adjustmentType (سالب = خصم).
     */
    private fun BookingPriceAdjustmentEntity.nightAmount(
        key: String,
        nightKeys: List<String>
    ): Double {
        val inRange = nightKeys.filter { it.coversHotelDayKey(this) }
        if (inRange.isEmpty() || amount == 0.0) return 0.0
        val mode = adjustmentMode?.ifBlank { "per_night" } ?: "per_night"
        val raw = if (mode == "total" && inRange.size > 1) {
            // الحصة لكل ليلة مقرّبة لأسفل (floor على القيمة المطلقة) والكسر
            // المتبقي كله على الليلة الأولى — تقسيم 10 على 3 ليالٍ = 4/3/3
            // لا 3.33/3.33/3.33. التوزيع على القيمة المطلقة يمنع انحراف
            // floor للسالب، والإشارة النهائية من adjustmentType أدناه.
            val total = kotlin.math.abs(amount)
            val share = kotlin.math.floor(total / inRange.size)
            if (key == inRange.first()) total - share * (inRange.size - 1) else share
        } else {
            amount
        }
        // The reference stores adjustment amounts as positive values and uses
        // adjustmentType=0 for discounts, 1 for surcharges.
        return if (adjustmentType == 0) -kotlin.math.abs(raw) else kotlin.math.abs(raw)
    }

    private data class NightSegment(val key: String, val start: Long, val end: Long)

    private companion object {
        const val DAY_MILLIS = 86_400_000L
    }

    /** نهاية الليلة الأخيرة كـ epoch — من حقل نهايتها أو لحظة الخروج. */
    private fun resolveLastNightEpoch(breakdown: List<NightlyBreakdown>, checkoutMillis: Long): Long? {
        val last = breakdown.lastOrNull() ?: return null
        return last.nightEnd.takeIf { it.isNotBlank() }?.let { HotelTimeEngine.parseDate(it) }
            ?: checkoutMillis
    }
}
