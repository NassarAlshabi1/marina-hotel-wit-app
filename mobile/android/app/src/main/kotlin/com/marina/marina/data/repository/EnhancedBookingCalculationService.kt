package com.marina.marina.data.repository

import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import android.util.Log
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingPriceAdjustmentsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.sync.IdGen
import com.marina.marina.data.sync.SyncEpochs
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
        nowMillis: Long = System.currentTimeMillis(),
        forceRecompute: Boolean = false
    ): List<NightlyBreakdown> {
        val stored = nightsDao.getByBooking(booking.id)
            .map { it.toDomain() }
            .sortedBy { it.sequence }
        if (stored.isNotEmpty() && !forceRecompute) return stored.map { it.toBreakdown() }

        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate) ?: return emptyList()
        val checkoutMillis = HotelTimeEngine.parseDate(booking.actualCheckout) ?: nowMillis
        val nightsCount = HotelTimeEngine.nightsWithCutoff(checkinMillis, checkoutMillis)
        if (nightsCount <= 0) return emptyList()

        val roomRate = roomsDao.getByNumber(booking.roomNumber)?.price ?: 0.0
        val nightKeys = buildNightKeys(checkinMillis, nightsCount)
        val adjustments = activeAdjustments(booking)

        // الخصم الليلي القديم: أول ليالٍ `discountedNights` تحمل خصم الحجز
        // (نفس تقسيم BookingFinancials للخطة الاحتياطية).
        val discountedNights = if (booking.discount > 0 && booking.discountType == "per_night") {
            HotelTimeEngine.countNightsWithDiscount(checkinMillis, checkoutMillis, booking.discountStartDate)
        } else {
            0
        }
        val discountedRate = (roomRate - booking.discount).coerceIn(0.0, roomRate)

        return nightKeys.mapIndexed { index, key ->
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
                val appliedShare = if (index == nightKeys.lastIndex) {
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
                nightStart = "$key 14:01:00",
                nightEnd = "${nextNightKey(key, nightKeys)} 14:00:59",
                baseRate = baseRate,
                adjustmentAmount = adjustmentAmount,
                finalRate = (baseRate + adjustmentAmount).coerceAtLeast(0.0),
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
            fullyPaid = result.financialSummary.isFullyPaid
        )
        return true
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
        booking: Booking,
        nowMillis: Long = System.currentTimeMillis()
    ): Boolean {
        val stored = nightsDao.getByBooking(booking.id)
        if (stored.isEmpty()) return false
        val breakdown = stored.map { it.toDomain() }.sortedBy { it.sequence }.map { it.toBreakdown() }
        val summary = buildFinancialSummary(booking, breakdown, loadPayments(booking.id))
        bookingsDao.updateFinancialCache(
            id = booking.id,
            nights = booking.calculatedNights,
            due = summary.totalDue,
            paid = summary.totalPaid,
            remaining = summary.remainingBalance,
            fullyPaid = summary.isFullyPaid
        )
        return true
    }

    // ─── إعادة بناء الليالي بعد السحب ────────────────────────────

    /**
     * إعادة بناء `booking_nights` لحجز تأثر بسحب — نظير
     * `updateNightlyRecords`/`refreshCompletedStay` في Dart عند
     * `enqueueOutbox: false`.
     *
     * - حجز نشط: يُعاد حساب كل ليلة من سعر الغرفة والتعديلات الحالية
     *   ([buildNightlyBreakdown] بـ`forceRecompute = true`)، ثم تُطبَّق على
     *   الصفوف: القائمة تُحدَّث في مكانها، الناقصة تُدرج بـ`local_uuid`
     *   حتمي، والزائدة تُحذف ناعماً.
     * - حجز منتهٍ فعلاً: لا إعادة تسعير بسعر الغرفة الحالي؛ تُحفظ أسعار
     *   الأساس التاريخية ويُعاد حساب التعديلات فقط، وبلا إدراج أو حذف.
     *
     * لا `outbox` ولا `last_modified` ولا `version` في أي كتابة هنا: هذه
     * قيم محسوبة محلياً، ورفعها يُنشئ حلقة سحب/رفع ويقلب قرار LWW.
     *
     * @return عدد الصفوف التي كُتبت فعلاً (0 = الدفتر متوافق أصلاً).
     */
    suspend fun rebuildNightsForBooking(
        booking: Booking,
        nowMillis: Long = System.currentTimeMillis()
    ): Int {
        val stored = nightsDao.getByBooking(booking.id).map { it.toDomain() }
        val frozen = HotelTimeEngine.parseDate(booking.actualCheckout)
            ?.let { it <= nowMillis } == true
        if (frozen) {
            if (stored.isEmpty()) return 0
            return reconcileFrozenNights(booking, stored, nowMillis)
        }
        val breakdown = buildNightlyBreakdown(booking, nowMillis, forceRecompute = true)
        if (breakdown.isEmpty()) return 0
        return reconcileComputedNights(booking, breakdown, nowMillis)
    }

    /** تطبيق تفكيك محسوب على دفتر الليالي — تحديث/إدراج/حذف ناعم بلا مزامنة. */
    private suspend fun reconcileComputedNights(
        booking: Booking,
        breakdown: List<NightlyBreakdown>,
        moment: Long
    ): Int {
        val keys = breakdown.map { it.hotelDayKey }
        if (keys.any { it.isBlank() } || keys.size != keys.toSet().size) {
            Log.w(TAG, "تفكيك ليلي غير صالح للحجز ${booking.localUuid}: مفاتيح مكررة أو فارغة")
            return 0
        }
        val bookingUuid = booking.localUuid.trim()
        val allRows = nightsDao.getAllByBookingIncludingDeleted(booking.id)
        val activeByKey = allRows.filter { it.deletedAt == null }.groupBy { it.hotelDayKey }
        val tombstonedKeys = allRows.filter { it.deletedAt != null }.map { it.hotelDayKey }.toSet()
        val desiredKeys = keys.toSet()
        val stamp = moment
        val stampIso = HotelTimeEngine.formatIso(stamp)
        var written = 0

        breakdown.forEachIndexed { index, night ->
            val existing = activeByKey[night.hotelDayKey]?.maxByOrNull { it.lastModified }
            val appliedJson = appliedJson(night.appliedAdjustments)
            val appliedUuid = night.appliedAdjustments.singleOrNull()?.uuid
            if (existing != null) {
                val unchanged = sameMoney(existing.baseRate, night.baseRate) &&
                    sameMoney(existing.adjustment, night.adjustmentAmount) &&
                    sameMoney(existing.finalRate, night.finalRate) &&
                    sameMoney(existing.nightlyRate, night.finalRate) &&
                    existing.appliedAdjustmentUuid == appliedUuid &&
                    existing.appliedAdjustmentsJson == appliedJson &&
                    existing.sequence == index + 1 &&
                    existing.bookingUuidCache.orEmpty() == bookingUuid
                if (unchanged) return@forEachIndexed
                written += nightsDao.updateComputedRates(
                    id = existing.id,
                    baseRate = night.baseRate,
                    adjustment = night.adjustmentAmount,
                    finalRate = night.finalRate,
                    appliedUuid = appliedUuid,
                    appliedJson = appliedJson,
                    sequence = index + 1,
                    bookingUuid = bookingUuid.takeIf { it.isNotBlank() },
                    updatedAt = stamp,
                    updatedAtIso = stampIso
                )
                return@forEachIndexed
            }
            if (night.hotelDayKey in tombstonedKeys) {
                // صف محذوف ناعماً ليوم عاد إلى نطاق الحساب: لا إحياء محلياً —
                // القبر قد يكون قادماً من جهاز آخر، والإحياء بلا رفع يقلب
                // القرار بين الأجهزة. السحب يعيد الحقيقة في الدورة التالية.
                Log.d(TAG, "تخطّي إحياء ليلة محذوفة ${night.hotelDayKey} للحجز ${booking.localUuid}")
                return@forEachIndexed
            }
            val nightStart = HotelTimeEngine.parseDate(night.nightStart)
            val nightEnd = HotelTimeEngine.parseDate(night.nightEnd)
            nightsDao.insert(
                BookingNightEntity(
                    bookingLocalId = booking.id,
                    hotelDayKey = night.hotelDayKey,
                    nightStart = nightStart?.let { HotelTimeEngine.formatIso(it) } ?: night.nightStart,
                    nightEnd = nightEnd?.let { HotelTimeEngine.formatIso(it) } ?: night.nightEnd,
                    nightlyRate = night.finalRate,
                    sequence = index + 1,
                    baseRate = night.baseRate,
                    adjustment = night.adjustmentAmount,
                    finalRate = night.finalRate,
                    appliedAdjustmentUuid = appliedUuid,
                    appliedAdjustmentsJson = appliedJson,
                    bookingUuidCache = bookingUuid.takeIf { it.isNotBlank() },
                    localUuid = deterministicNightUuid(bookingUuid, night.hotelDayKey),
                    createdAt = SyncEpochs.nowSeconds(),
                    updatedAt = stamp,
                    deletedAt = null,
                    // مشتقة محلياً: last_modified صفر حتى لا تبدو تعديل مستخدم أحدث.
                    lastModified = 0,
                    createdAtIso = stampIso,
                    updatedAtIso = stampIso,
                    deletedAtIso = null,
                    createdAtEpoch = SyncEpochs.nowSeconds(),
                    lastModifiedEpoch = 0,
                    version = 1,
                    origin = "derived",
                    vectorClock = "{}",
                    deviceId = "",
                    syncTimestamp = 0,
                    idempotencyKey = null
                )
            )
            written++
        }

        activeByKey.forEach { (key, rows) ->
            if (key in desiredKeys) return@forEach
            rows.forEach { row ->
                written += nightsDao.softDeleteDerived(row.id, stamp, stampIso)
            }
        }
        return written
    }

    /** إعادة جمع إقامة مكتملة من لياليها المخزنة — بلا إدراج ولا حذف. */
    private suspend fun reconcileFrozenNights(
        booking: Booking,
        stored: List<BookingNight>,
        moment: Long
    ): Int {
        val adjustments = activeAdjustments(booking)
        val legacyDiscount = if (booking.discountType == "total") 0.0 else booking.discount
        // D8: بلا مصدر تعديل محلي لا تُصفَّر القيم المخزنة (قد يصل المصدر متأخراً).
        if (adjustments.isEmpty() && legacyDiscount <= 0) return 0
        val keys = stored.map { it.hotelDayKey }
        val checkin = HotelTimeEngine.parseDate(booking.checkinDate)
        val checkout = HotelTimeEngine.parseDate(booking.actualCheckout)
        val discountedNights = if (legacyDiscount > 0 && checkin != null) {
            HotelTimeEngine.countNightsWithDiscount(checkin, checkout, booking.discountStartDate)
        } else {
            0
        }
        val stamp = moment
        val stampIso = HotelTimeEngine.formatIso(stamp)
        var written = 0

        stored.forEachIndexed { index, night ->
            val baseRate = storedBaseRate(night)
            var adjustment = 0.0
            val applied = mutableListOf<AppliedAdjustment>()
            adjustments.forEach { adjustmentEntity ->
                if (!night.hotelDayKey.coversHotelDayKey(adjustmentEntity)) return@forEach
                val amount = adjustmentEntity.nightAmount(night.hotelDayKey, keys)
                if (amount == 0.0) return@forEach
                adjustment += amount
                applied.add(
                    AppliedAdjustment(
                        uuid = adjustmentEntity.localUuid.ifBlank { adjustmentEntity.effectiveHotelDay },
                        type = adjustmentEntity.adjustmentMode?.ifBlank { "per_night" } ?: "per_night",
                        amount = amount,
                        reason = adjustmentEntity.reason,
                        appliedBy = adjustmentEntity.appliedBy
                    )
                )
            }
            if (index < discountedNights) {
                adjustment -= legacyDiscount
                applied.add(
                    AppliedAdjustment(
                        uuid = "legacy-discount",
                        type = "per_night",
                        amount = -legacyDiscount,
                        reason = "discountStartDate: ${booking.discountStartDate.orEmpty()}".trim()
                    )
                )
            }
            val finalRate = (baseRate + adjustment).coerceIn(0.0, baseRate * 100)
            val appliedJson = appliedJson(applied)
            val appliedUuid = applied.singleOrNull()?.uuid
            val unchanged = sameMoney(night.baseRate, baseRate) &&
                sameMoney(night.adjustment, adjustment) &&
                sameMoney(night.finalRate, finalRate) &&
                sameMoney(night.nightlyRate, finalRate) &&
                night.appliedAdjustmentUuid == appliedUuid &&
                night.appliedAdjustmentsJson == appliedJson
            if (unchanged) return@forEachIndexed
            written += nightsDao.updateComputedRates(
                id = night.id,
                baseRate = baseRate,
                adjustment = adjustment,
                finalRate = finalRate,
                appliedUuid = appliedUuid,
                appliedJson = appliedJson,
                sequence = night.sequence,
                bookingUuid = booking.localUuid.trim().takeIf { it.isNotBlank() },
                updatedAt = stamp,
                updatedAtIso = stampIso
            )
        }
        return written
    }

    /**
     * سعر الأساس التاريخي للليلة: `base_rate` إن وُجد، وإلا يُستنتج من
     * السعر المخزَّن ناقص التعديل — نفس `_storedBaseRate` في Dart.
     */
    private fun storedBaseRate(night: BookingNight): Double {
        if (night.baseRate > 0) return night.baseRate
        val recordedFinal = if (night.finalRate > 0) night.finalRate else night.nightlyRate
        return (recordedFinal - night.adjustment).coerceAtLeast(0.0)
    }

    private fun deterministicNightUuid(bookingUuid: String, hotelDayKey: String): String =
        if (bookingUuid.isNotBlank()) {
            IdGen.bookingNightUuid(bookingUuid, hotelDayKey)
        } else {
            // لا هوية للحجز بعد: معرّف مؤقت محلي (السحب التالي يجلب الهوية).
            java.util.UUID.randomUUID().toString()
        }

    private fun appliedJson(applied: List<AppliedAdjustment>): String? =
        if (applied.isEmpty()) null else gson.toJson(applied)

    /** مقارنة مالية متسامحة مع فروق الفاصلة العائمة (أقل من نصف سنت). */
    private fun sameMoney(left: Double, right: Double): Boolean =
        kotlin.math.abs(left - right) < 0.005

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
            finalRate = final,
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
     * و`total` يُوزَّع بالتساوي مع حصّة الكسر على الليلة الأخيرة في النطاق
     * (نظير توزيع Dart l.504-508) — الإشارة كما هي (سالب = خصم).
     */
    private fun BookingPriceAdjustmentEntity.nightAmount(
        key: String,
        nightKeys: List<String>
    ): Double {
        val inRange = nightKeys.filter { it.coversHotelDayKey(this) }
        if (inRange.isEmpty() || amount == 0.0) return 0.0
        val mode = adjustmentMode?.ifBlank { "per_night" } ?: "per_night"
        return if (mode == "total" && inRange.size > 1) {
            val share = amount / inRange.size
            if (key == inRange.last()) amount - share * (inRange.size - 1) else share
        } else {
            amount
        }
    }

    /** نهاية الليلة الأخيرة كـ epoch — من حقل نهايتها أو لحظة الخروج. */
    private fun resolveLastNightEpoch(breakdown: List<NightlyBreakdown>, checkoutMillis: Long): Long? {
        val last = breakdown.lastOrNull() ?: return null
        return last.nightEnd.takeIf { it.isNotBlank() }?.let { HotelTimeEngine.parseDate(it) }
            ?: checkoutMillis
    }

    private companion object {
        private const val TAG = "BookingNightsRebuild"
    }
}
