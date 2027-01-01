package com.marina.marina.domain.util

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.repository.BookingDerivedRefreshService
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.billableNights
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.repository.BookingNightsRepository
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.RoomsRepository
import java.time.LocalDate
import javax.inject.Inject
import javax.inject.Singleton

/**
 * «التفاوض على سعر الغرفة من شاشة الدفع» — نظير الجزء المحدود من Flutter
 * `BookingPriceAdjustmentService.applyNegotiatedRateIncrease`
 * (`mobile/lib/services/booking_price_adjustment_service.dart` l.131-291،
 * فرع `refactor/performance-fixes-v2`).
 *
 * ⚠️ هذا **ليس** نقلاً كاملاً لخدمة Dart — فقط مسار التفاوض المستخدم من
 * شاشة الدفع عند تجاوز المبلغ المتبقي (`previewAdjustment`، الخصومات
 * اليدوية من إدارة الضيوف، تقارير الإيراد الضائع، ونقل التعديلات بين
 * الغرف تبقى خارج هذا النطاق — لا مقابل لها هنا).
 *
 * القواعد المنقولة حرفياً:
 * - سقف 5,000 ريال/ليلة لكل زيادة مُدخلة، وللزيادات المجمّعة النشطة
 *   (Dart l.144, l.251-262).
 * - نافذة منع التكرار 10 ثوانٍ لنفس المبلغ ونفس السبب (Dart l.148-160, 238-249).
 * - تسري من يوم الدخول الفندقي وبلا تاريخ نهاية — كل ليالي الحجز الحالية
 *   وأي ليلة تُضاف لاحقاً (Dart l.264-280).
 * - تعديل مالي فقط: لا يمسّ تاريخ المغادرة ولا عدد الليالي ولا ينشئ دفعة.
 */
@Singleton
class BookingPriceAdjustmentService @Inject constructor(
    private val bookingsRepository: BookingsRepository,
    private val roomsRepository: RoomsRepository,
    private val nightsRepository: BookingNightsRepository,
    // إنتاجياً يحقنهما Hilt: معاملة واحدة + إعادة بناء كنونية.
    // اختيارية أخيرة لاختبارات الوحدة القائمة بمستودعات وهمية؛
    // عند غيابهما يسقط المسار لبناء الليالي اليدوي القديم.
    private val db: AppDatabase? = null,
    private val derivedRefresh: BookingDerivedRefreshService? = null
) {
    private suspend fun <T> inTransaction(block: suspend () -> T): T =
        db?.withTransaction { block() } ?: block()


    /** نظير Dart `applyNegotiatedRateIncrease`، تُستدعى من شاشة الدفع فقط. */
    suspend fun applyNegotiatedRateIncrease(
        bookingId: Long,
        amount: Int,
        appliedBy: String?
    ): BookingPriceAdjustment = inTransaction {
        require(amount in 1..MAX_NEGOTIATED_PER_NIGHT_INCREASE) {
            "الزيادة التفاوضية يجب أن تكون بين 1 و$MAX_NEGOTIATED_PER_NIGHT_INCREASE ريال لكل ليلة"
        }
        val booking = bookingsRepository.getById(bookingId)
            ?: throw IllegalStateException("الحجز غير موجود — ربما حُذف")
        val bookingUuid = booking.localUuid.trim()
        check(bookingUuid.isNotEmpty()) {
            "لا يمكن التفاوض على سعر الغرفة قبل تثبيت local_uuid للحجز"
        }

        val now = System.currentTimeMillis()
        val active = nightsRepository.getActiveAdjustments(bookingUuid)

        // نافذة منع التكرار — ضغطة مكررة/استدعاء متزامن يُعامَل كطلب واحد
        // ويعيد السجل الموجود دون تسجيل مكرر (Dart l.238-249).
        active.firstOrNull { adj ->
            adj.adjustmentType == ADJUSTMENT_TYPE_SURCHARGE &&
                adj.adjustmentMode == ADJUSTMENT_MODE_PER_NIGHT &&
                adj.amount == amount.toDouble() &&
                adj.reason == NEGOTIATED_RATE_REASON &&
                appliedAtMillis(adj.appliedAt) >= now - NEGOTIATION_DEDUPE_WINDOW_MS
        }?.let { return@inTransaction it }

        // سقف السعر الكلّي: الزيادات النشطة + المُدخلة ≤ 5000 فوق السعر
        // الأصلي للّيلة (Dart l.251-262).
        val existingPerNight = active
            .filter { it.adjustmentType == ADJUSTMENT_TYPE_SURCHARGE && it.adjustmentMode == ADJUSTMENT_MODE_PER_NIGHT }
            .sumOf { it.amount.toInt() }
        check(existingPerNight + amount <= MAX_NEGOTIATED_PER_NIGHT_INCREASE) {
            "سعر الليلة النهائي يتجاوز الحد — الزيادات النشطة ($existingPerNight) + " +
                "المُدخل ($amount) = ${existingPerNight + amount} > $MAX_NEGOTIATED_PER_NIGHT_INCREASE. " +
                "للتعديلات الأكبر استخدم شاشة إدارة الضيوف في الإعدادات"
        }

        // تسري من يوم الدخول الفندقي وبلا نهاية — كل ليالي الحجز الحالية
        // وأي ليلة تُضاف لاحقاً (Dart l.264-280).
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate)
        val effectiveHotelDay = checkinMillis?.let { HotelTimeEngine.hotelDayKey(it) }
            ?: HotelTimeEngine.currentHotelDayKey()

        val id = nightsRepository.upsertAdjustment(
            BookingPriceAdjustment(
                bookingLocalUuid = bookingUuid,
                bookingLocalId = booking.id,
                bookingUuid = bookingUuid,
                roomNumber = booking.roomNumber,
                amount = amount.toDouble(),
                effectiveHotelDay = effectiveHotelDay,
                endHotelDay = null,
                isActive = true,
                reason = NEGOTIATED_RATE_REASON,
                adjustmentType = ADJUSTMENT_TYPE_SURCHARGE,
                adjustmentMode = ADJUSTMENT_MODE_PER_NIGHT,
                appliedBy = appliedBy,
                // عقد السلك (#22): applied_at ثوانٍ epoch — الميلي كان
                // يُطبَّع خادمياً ثم يعود بالسحب ثوانٍ فينكسر منع التكرار.
                appliedAt = now / 1_000L
            )
        )

        // إعادة بناء كنونية داخل المعاملة نفسها: سجل التعديل ودفتر
        // الليالي وإجماليات الحجز إما تُكتب كلها أو لا شيء، وقرار
        // المالك أن تُرفع الليالي والإجماليات عند هذا التعديل فقط
        // (لا بعد كل مزامنة/توليد). غرفة مجهولة بلا دفتر:
        // لا تُبنى ليالٍ بقاعدة صفر؛ التعديل محفوظ ويُطبَّق عند إعادة
        // البناء بسعر معروف.
        val refresh = derivedRefresh
        if (refresh != null) {
            val hasNights = nightsRepository.getByBooking(booking.id)
                .billableNights().isNotEmpty()
            val roomRate = roomsRepository.getByNumber(booking.roomNumber)?.price ?: 0.0
            if (hasNights || roomRate > 0) {
                refresh.refreshForBookingId(
                    booking.id, enqueueOutbox = true, uploadBookingTotals = true
                )
            }
        } else {
            applySurchargeToNights(booking, amount.toDouble())
        }

        nightsRepository.getActiveAdjustments(bookingUuid).first { it.id == id }
    }

    /**
     * يرفع السعر الفعلي لكل ليالي الحجز الحالية بقيمة الزيادة. إن كان دفتر
     * الليالي فارغاً (الحالة الشائعة اليوم — لا مسار إنتاجي يبنيه بعد) يُبنى
     * من الصفر بسعر الغرفة الحالي، نظير مسار `effectiveNights` الاحتياطي في
     * Dart (`previewAdjustment`، l.414-432) عند غياب سجلات الليالي.
     */
    private suspend fun applySurchargeToNights(booking: Booking, increase: Double) {
        val existing = nightsRepository.getByBooking(booking.id).billableNights()
        val updated: List<BookingNight> = if (existing.isNotEmpty()) {
            existing.map { night ->
                night.copy(
                    adjustment = night.adjustment + increase,
                    finalRate = night.finalRate + increase
                )
            }
        } else {
            val roomRate = roomsRepository.getByNumber(booking.roomNumber)?.price ?: 0.0
            // سعر غرفة مجهول (غرفة محذوفة/أُعيد ترقيمها): لا تُبنى ليالٍ
            // بقاعدة صفر — دفتر «نظيف» بسعر نهائي = الزيادة وحدها كان
            // سيُفوتر النزيل بأقل من سعر الغرفة. سجل التعديل نفسه محفوظ
            // وسيُطبَّق عند إعادة بناء الليالي بسعر معروف.
            if (roomRate <= 0) return
            val checkin = HotelTimeEngine.parseDate(booking.checkinDate) ?: return
            val checkout = HotelTimeEngine.parseDate(booking.actualCheckout)
            val count = HotelTimeEngine.nightsWithCutoff(checkin, checkout)
            if (count <= 0) return
            val firstDate = LocalDate.parse(HotelTimeEngine.hotelDayKey(checkin))
            (0 until count).map { index ->
                val day = firstDate.plusDays(index.toLong())
                val nightStart = HotelTimeEngine.atHotelTime(
                    day.year, day.monthValue, day.dayOfMonth,
                    HotelTimeEngine.BOUNDARY_HOUR, HotelTimeEngine.BOUNDARY_MINUTE
                )
                BookingNight(
                    bookingLocalId = booking.id,
                    hotelDayKey = day.toString(),
                    nightStart = HotelTimeEngine.formatIso(nightStart),
                    nightEnd = HotelTimeEngine.formatIso(nightStart + NIGHT_MILLIS),
                    nightlyRate = roomRate,
                    sequence = index + 1,
                    baseRate = roomRate,
                    adjustment = increase,
                    finalRate = roomRate + increase,
                    bookingUuidCache = booking.localUuid
                )
            }
        }
        nightsRepository.replaceNights(booking.id, updated)
    }

    companion object {
        /**
         * applied_at المخزّن إلى ميلي للمقارنة: ثوانٍ هي العقد (#22)،
         * وقيم ميلي إرثية محلية (قبل الإصلاح/من عميل قديم لم تُطبَّع
         * بعد) تُقرأ كما هي. العتبة نفسها عند الـWorker
         * (`normalizeAppliedAtSeconds`: فوق 2100 بالثواني = ميلي).
         */
        internal fun appliedAtMillis(appliedAt: Long?): Long {
            val value = appliedAt ?: return 0L
            return if (value > APPLIED_AT_MILLIS_THRESHOLD) value else value * 1_000L
        }

        private const val APPLIED_AT_MILLIS_THRESHOLD: Long = 4_102_444_800L

        /** نظير Dart l.144: أقصى زيادة فوق سعر الليلة الأصلي، لكل ليلة. */
        const val MAX_NEGOTIATED_PER_NIGHT_INCREASE: Int = 5000

        /** نظير Dart l.148 — علامة سبب تميّز تعديلات التفاوض من شاشة الدفع. */
        const val NEGOTIATED_RATE_REASON: String = "تفاوض سعر الغرفة من شاشة الدفع"

        private const val NEGOTIATION_DEDUPE_WINDOW_MS: Long = 10_000L
        private const val NIGHT_MILLIS: Long = 24L * 3600 * 1000

        /** نظير Dart `AdjustmentType.surcharge.value`. */
        private const val ADJUSTMENT_TYPE_SURCHARGE: Int = 1

        /** نظير Dart `AdjustmentMode.perNight.value`. */
        private const val ADJUSTMENT_MODE_PER_NIGHT: String = "per_night"
    }
}
