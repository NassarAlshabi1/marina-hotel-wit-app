package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.CountedPaymentPredicate
import com.marina.marina.domain.model.Payment
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelDayCommitGuard
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.IdGen
import com.marina.marina.domain.util.StatusUtils
import javax.inject.Inject
import javax.inject.Singleton

/** نتيجة مغادرة ذرية: مبلغ الرد النقدي المسجل فعلاً وهوية حركته. */
data class CheckoutResult(
    val refundAmount: Double = 0.0,
    val refundPaymentId: Long? = null
)

/**
 * عمليات مالية مركّبة ذرية: تمديد/تفاوض/مغادرة/حجز+دفعة مقدمة.
 *
 * كانت الخطوات متسلسلة بلا معاملة واحدة: فشل الدفعة بعد التمديد أو
 * الزيادة التفاوضية يترك التمديد/الزيادة مطبقة، وإعادة المحاولة
 * تطبّقهما مرة ثانية. الآن كل عملية داخل `db.withTransaction` واحدة
 * (المستودعات الداخلية تنضم للمعاملة القائمة) — إما تكتمل كلها أو
 * لا شيء منها، وإعادة المحاولة آمنة.
 */
@Singleton
class BookingFinanceOperations @Inject constructor(
    private val db: AppDatabase,
    private val bookingsRepository: BookingsRepository,
    private val paymentsRepository: PaymentsRepository,
    private val roomsRepository: RoomsRepository,
    // إنتاجياً يحقنهما Hilt؛ اختياريان أخيران لاختبارات قائمة.
    private val guestPriceAdjustmentService: GuestPriceAdjustmentService? = null,
    private val enhancedCalculation: EnhancedBookingCalculationService? = null,
    private val sessionManager: UserSessionManager? = null,
    private val hotelDayClock: HotelDayClock? = null,
    private val outboxRepository: OutboxRepository? = null
) {

    /** تمديد إقامة + تسجيل الدفعة ذرياً. */
    suspend fun extendAndPay(
        updatedBooking: Booking,
        payment: Payment,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ): Long =
        db.withTransaction {
            HotelDayCommitGuard.requireFreshOrAcknowledged(
                previewHotelDayKey,
                hotelDayClock?.refresh()
                    ?: HotelTimeEngine.currentHotelDayKey(),
                crossingAcknowledged
            )
            sessionManager?.currentUser?.value?.let { user ->
                check(user.canPerform("payments", "create")) {
                    "ليست لديك صلاحية تسجيل دفعة — راجع مدير النظام"
                }
            }
            bookingsRepository.update(updatedBooking)
            paymentsRepository.insert(payment)
        }

    /**
     * زيادة تفاوضية + دفعة ذرياً، عبر خدمة التسوية نفسها:
     * صلاحية/مدير، سبب، معاينة/تدقيق، ورفض رجعي لغير المدير.
     * لا مسار تفاوض خاص خارج العقد.
     */
    suspend fun negotiateAndPay(
        bookingId: Long,
        increasePerNight: Int,
        user: AuthUser?,
        reason: String?,
        payment: Payment,
        effectiveHotelDay: String? = null,
        overlapAcknowledged: Boolean = false,
        legacyAcknowledged: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ): Long = db.withTransaction {
        val service = guestPriceAdjustmentService
            ?: throw IllegalStateException(
                "خدمة التسوية غير متاحة — لا تفاوض خارج عقدها"
            )
        val fromDay = effectiveHotelDay?.trim()?.takeIf { it.isNotEmpty() }
            ?.let {
                com.marina.marina.domain.util.GuestSettlementEngine
                    .parseDay(it)
                    ?: throw IllegalArgumentException(
                        "يوم سريان التفاوض غير صالح"
                    )
            }
            ?: java.time.LocalDate.parse(HotelTimeEngine.currentHotelDayKey())
        service.negotiate(
            bookingId = bookingId,
            increasePerNight = increasePerNight.toLong(),
            fromDay = fromDay,
            reason = reason,
            user = user,
            overlapAcknowledged = overlapAcknowledged,
            legacyAcknowledged = legacyAcknowledged,
            previewHotelDayKey = previewHotelDayKey,
            crossingAcknowledged = crossingAcknowledged
        )
        paymentsRepository.insert(payment)
    }

    /**
     * مغادرة ذرية: تحديث الحجز (مكتمل + خروج فعلي) + رد نقدي اختياري
     * للرصيد الدائن كدفعة سالبة مرتبطة بالحجز بـUUID (تخصم من
     * المقبوضات في الصندوق والتقارير، بلا حذف أي دفعة) + تحرير الغرفة
     * إن كانت مشغولة — كلها أو لا شيء.
     *
     * منع الرد المزدوج ذرياً داخل المعاملة نفسها لا بحارس واجهة:
     *  - يُعاد قراءة الحجز طازجاً؛ مغادرة مسجلة أصلاً (`actual_checkout`)
     *    تُرفض، فلا مغادرة ثانية ولا رد ثانٍ مهما تقادمت الشاشة.
     *  - عند تمرير [totalDueAtCheckout] يُعاد حساب الرصيد الدائن من
     *    دفعات قاعدة البيانات الحالية (غير الملغاة/المعلقة، باتحاد
     *    id/UUID) ويجب أن يساوي مبلغ الرد تماماً بريالات صحيحة، وإلا
     *    تُلغى العملية كلها ليعيد المستخدم التأكيد بالمبلغ الطازج.
     *  - هوية حركة الرد الجديدة حتمية بصيغة Dart
     *    (`IdGen.checkoutRefundUuid`، جيل يبدأ من 0): جهازان يردّان
     *    الرصيد نفسه دون اتصال يولّدان الهوية نفسها فتُدمج عند
     *    المزامنة بدل ردّين، ووجود هوية جيل ملغاة/محذوفة يفتح الجيل
     *    التالي لرد جديد مشروع. هوية أي رد قائم (حتى بصيغة Kotlin
     *    القديمة) لا تُعاد كتابتها. مرجعها `CHECKOUT_REFUND` يميّزها
     *    في السجل والتقارير، وإلغاؤها بنمط void القائم يعيد الرصيد
     *    الدائن كما كان (عكس الرد).
     */
    suspend fun checkout(
        updatedBooking: Booking,
        refundPayment: Payment? = null,
        freeRoomNumber: String? = updatedBooking.roomNumber,
        totalDueAtCheckout: Double? = null
    ): CheckoutResult = db.withTransaction {
        val fresh = db.bookingsDao().getById(updatedBooking.id)
            ?: updatedBooking.localUuid.takeIf { it.isNotBlank() }
                ?.let { db.bookingsDao().getByLocalUuid(it) }
            ?: throw IllegalStateException("الحجز غير موجود")
        check(fresh.deletedAt == null) { "الحجز محذوف" }
        // خروج فعلي مضى = مغادرة مسجلة؛ خروج مستقبلي مخطط لا يمنع.
        val priorCheckoutMillis = HotelTimeEngine.parseDate(fresh.actualCheckout)
        check(
            fresh.actualCheckout.isNullOrBlank() ||
                (priorCheckoutMillis != null &&
                    priorCheckoutMillis > System.currentTimeMillis())
        ) {
            "تم تسجيل مغادرة هذا الحجز مسبقاً — لا رد نقدي ثانٍ"
        }

        // إلغاء أي ليلة زائدة أُضيفت تلقائياً بعد اليوم الفندقي للمغادرة الفعلية
        // (مثلاً: نسيان تسجيل المغادرة ثم تسجيلها بأثر رجعي قبل بداية اليوم الفندقي الجديد).
        val bookingUuid = fresh.localUuid.ifBlank { updatedBooking.localUuid }
        val checkoutHotelDayKey = HotelTimeEngine.computeHotelDayKey(updatedBooking.actualCheckout)
        var extraNightsVoided = false
        if (!checkoutHotelDayKey.isNullOrBlank()) {
            val nowSec = System.currentTimeMillis() / 1000L
            val extraNights = db.bookingNightsDao()
                .getByBookingOrUuid(fresh.id, bookingUuid.ifBlank { null })
                .filter { night ->
                    night.deletedAt == null && night.hotelDayKey > checkoutHotelDayKey
                }
            extraNightsVoided = extraNights.isNotEmpty()
            for (night in extraNights) {
                val deleted = night.copy(
                    deletedAt = nowSec,
                    updatedAt = nowSec,
                    lastModified = nowSec,
                    lastModifiedEpoch = nowSec,
                    version = night.version + 1
                )
                db.bookingNightsDao().update(deleted)
                outboxRepository?.enqueueObject(
                    "booking_nights", "delete", deleted.localUuid, deleted,
                    baseObject = night,
                    allowBookingNights = true
                )
            }
        }

        var preparedRefund: Payment? = null
        var refundAmount = 0.0
        if (refundPayment != null) {
            refundAmount = BookingFinancials.wholeAmount(-refundPayment.amount)
            require(refundPayment.amount < 0 && refundAmount > 0 &&
                BookingFinancials.isWholeAmount(refundPayment.amount)
            ) { "مبلغ الرد النقدي يجب أن يكون ريالات صحيحة موجبة" }
            val payments = db.paymentsDao()
                .getByBookingOrUuidOnce(fresh.id, bookingUuid.ifBlank { null })
            val priorRefunds = payments.filter {
                it.referenceNumber?.startsWith(CHECKOUT_REFUND_REFERENCE) == true
            }
            check(priorRefunds.none { !it.isVoided && it.deletedAt == null }) {
                "سُجّل رد نقدي لهذا الحجز مسبقاً — لا رد ثانٍ"
            }
            if (totalDueAtCheckout != null) {
                // مسند محسوب موحّد نفسه في الدفع/التقارير: ملغاة
                // بأي علامة ورد مغادرة حجز نشط خارج المدفوع.
                val counted = CountedPaymentPredicate(
                    listOf(fresh.toDomain())
                )
                val paid = BookingFinancials.wholeAmount(
                    payments.map { it.toDomain() }
                        .filter { counted(it) }
                        .sumOf { BookingFinancials.wholeAmount(it.amount) }
                )
                // المستحق يُعاد حسابه هنا من الليالي/التعديلات، لا
                // يُوثق برقم واجهة قد يتقادم قبل التأكيد.
                val recomputedDue = enhancedCalculation
                    ?.calculateForBooking(
                        fresh.toDomain().copy(
                            status = updatedBooking.status,
                            actualCheckout = updatedBooking.actualCheckout
                        )
                    )?.financialSummary?.totalDue
                val due = recomputedDue ?: totalDueAtCheckout
                val credit = BookingFinancials.wholeAmount(
                    paid - BookingFinancials.wholeAmount(due)
                )
                // التجاوز مشروط باتساق لقطة الشاشة مع المدفوعات الحالية:
                // الرد المطلوب يجب أن يساوي (المدفوع − المستحق عند
                // التأكيد) حتى يكون اختلافه عن الرصيد المعاد حسابه
                // ناتجاً فقط عن إلغاء الليالي الزائدة. مبلغ متقادم
                // لا يتسق مع أي لقطة يُرفض كما كان قبل التجاوز.
                val snapshotCredit = BookingFinancials.wholeAmount(
                    paid - BookingFinancials.wholeAmount(totalDueAtCheckout)
                )
                if (extraNightsVoided && credit > 0 &&
                    refundAmount == snapshotCredit
                ) {
                    refundAmount = credit
                } else {
                    check(credit == refundAmount) {
                        "تغيّر رصيد النزيل قبل التأكيد (الدائن الآن " +
                            "${credit.coerceAtLeast(0.0).toLong()} ريال) — راجع المبلغ وأعد التأكيد"
                    }
                }
            }
            preparedRefund = refundPayment.copy(
                bookingLocalId = fresh.id,
                bookingUuidCache = bookingUuid.ifBlank { null },
                roomNumber = fresh.roomNumber,
                amount = -refundAmount,
                paymentMethod = "نقدي",
                revenueType = refundPayment.revenueType.ifBlank { "room" },
                referenceNumber = CHECKOUT_REFUND_REFERENCE,
                // الجديد فقط بصيغة Dart: أول جيل هويته غير موجودة
                // بين دفعات الحجز (بمقارنة مطبعة بلا شرطات/حالة).
                // رد قديم ملغى بهوية Kotlin السابقة لا يحجز جيل Dart
                // 0 ولا يُمسّ؛ ورد Dart ملغى/محذوف يفتح الجيل التالي.
                localUuid = refundPayment.localUuid.ifBlank {
                    val existingUuids = payments
                        .map { IdGen.normalizeUuid(it.localUuid) }
                        .toSet()
                    var generation = 0
                    var candidate = IdGen.checkoutRefundUuid(bookingUuid, generation)
                    while (IdGen.normalizeUuid(candidate) in existingUuids) {
                        generation++
                        candidate = IdGen.checkoutRefundUuid(bookingUuid, generation)
                    }
                    candidate
                }
            )
        }

        // الكتابة من النسخة الطازجة داخل المعاملة: حقول المغادرة فقط
        // من الشاشة، وباقي الحقول كما هي متزامنة الآن — نسخة شاشة
        // قديمة لا تدهس تعديلاً وصل أثناء فتحها.
        bookingsRepository.update(
            fresh.toDomain().copy(
                status = updatedBooking.status,
                actualCheckout = updatedBooking.actualCheckout,
                calculatedNights = updatedBooking.calculatedNights
            )
        )
        val refundId = preparedRefund?.let { paymentsRepository.insert(it) }
        val roomToFree = fresh.roomNumber.takeIf { it.isNotBlank() } ?: freeRoomNumber
        if (!roomToFree.isNullOrBlank()) {
            roomsRepository.getByNumber(roomToFree)?.let { room ->
                if (StatusUtils.isRoomOccupied(room.status)) {
                    roomsRepository.update(room.copy(status = "شاغرة"))
                }
            }
        }
        CheckoutResult(refundAmount = refundAmount, refundPaymentId = refundId)
    }

    companion object {
        /** مرجع حركة الرد النقدي عند المغادرة في سجل الدفعات. */
        const val CHECKOUT_REFUND_REFERENCE = "CHECKOUT_REFUND"
    }

    /** إنشاء حجز + دفعة مقدمة اختيارية ذرياً — يعيد معرّف الحجز. */
    suspend fun createBookingWithAdvance(
        booking: Booking,
        advancePayment: Payment?
    ): Long = db.withTransaction {
        val bookingId = bookingsRepository.insert(booking)
        if (advancePayment != null) {
            paymentsRepository.insert(advancePayment.copy(bookingLocalId = bookingId))
        }
        bookingId
    }

    /** تعديل حجز + دفعة مقدمة اختيارية ذرياً. */
    suspend fun updateBookingWithAdvance(
        booking: Booking,
        advancePayment: Payment?,
        transferDecision: com.marina.marina.domain.util.GuestSettlementEngine.TransferDecision? = null,
        actorName: String? = null
    ) {
        db.withTransaction {
            bookingsRepository.update(booking, transferDecision, actorName)
            if (advancePayment != null) {
                paymentsRepository.insert(advancePayment.copy(bookingLocalId = booking.id))
            }
        }
    }
}
