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
    ): Long = db.withTransaction {
        // عقد الهوية الثابتة: دفعة بلا UUID مستقر من المستدعي
        // تُرفض هنا لا تُمنح هوية جديدة عند كل إعادة محاولة.
        require(payment.localUuid.isNotBlank()) {
            "دفعة التمديد تحتاج هوية ثابتة (pendingPaymentUuid)"
        }
        // إعادة محاولة بعد موت العملية/ضياع النجاح: الدفعة
        // القائمة بهذه الهوية تعني التمديد نُفّذ، فلا تمديد ثانٍ.
        db.paymentsDao().getByLocalUuid(payment.localUuid.trim())
            ?.let { existing ->
                check(existing.deletedAt == null) {
                    "دفعة التمديد بهذه الهوية محذوفة سابقاً"
                }
                return@withTransaction existing.id
            }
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
        require(payment.localUuid.isNotBlank()) {
            "دفعة التفاوض تحتاج هوية ثابتة (pendingPaymentUuid)"
        }
        db.paymentsDao().getByLocalUuid(payment.localUuid.trim())
            ?.let { existing ->
                check(existing.deletedAt == null) {
                    "دفعة التفاوض بهذه الهوية محذوفة سابقاً"
                }
                return@withTransaction existing.id
            }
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
        val adjustmentCreated = service.negotiate(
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
        if (!adjustmentCreated) {
            // حارس تكرار التفاوض (10 ثوانٍ) قال «نُفّذ»: لا دفعة
            // ثانية. الدفعة الأصلية بهوية ثابتة كانت ستُعاد
            // أعلاه؛ غيابها يعني تكراراً بهوية مختلفة فيُرفض
            // صراحة بدل نجاح وهمي أو مضاعفة.
            throw IllegalStateException(
                "تفاوض مطابق نُفّذ خلال 10 ثوانٍ — لم تُسجَّل دفعة ثانية"
            )
        }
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
     *    تُرفض، فلا مغادرة ثانية ولا رد ثانٍ مهما تقادمت الشاشة،
     *    ومغادرة فعلية بتاريخ مستقبلي تُرفض قبل أي كتابة.
     *  - يُعاد حساب الرد دائماً داخل المعاملة من دفعات قاعدة البيانات
     *    الحالية (غير الملغاة/المعلقة، باتحاد id/UUID) والمستحق بعد
     *    إلغاء الليالي الزائدة عن يوم المغادرة، لا من رصيد الشاشة:
     *    مغادرة رجعية بعد دفع مسبق كامل رصيد شاشتها صفر، لكن إلغاء
     *    الليلة الزائدة يصنع رصيداً دائناً — تُنشأ حركة الرد متى صار
     *    الرصيد دائناً ولو كان صفراً قبلها، ولو لم يُمرَّر قالب رد
     *    أصلاً ([refundPayment] فارغ أو بمبلغ صفر يعني «لا رد متوقع
     *    من الشاشة» لا «لا رد»). قالب صريح بمبلغ موجب يجب أن يساوي
     *    الرصيد المعاد حسابه تماماً بريالات صحيحة — إلا فرقاً سببه
     *    وحده إلغاء الليالي الزائدة باتساق مع لقطة [totalDueAtCheckout]
     *    فيُرد الرصيد الكامل — وإلا تُلغى العملية كلها ليعيد
     *    المستخدم التأكيد بالمبلغ الطازج.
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
        // مغادرة فعلية لم تحدث بعد لا تُسجَّل: مستقبلها يلغي ليالي
        // لم تُستهلك ويصنع رداً وهمياً. الرفض هنا قبل أي كتابة،
        // والحوار وViewModel يرفضانها قبله أيضاً.
        val checkoutMillis = HotelTimeEngine.parseDate(updatedBooking.actualCheckout)
        require(
            checkoutMillis == null ||
                checkoutMillis <= System.currentTimeMillis()
        ) {
            "لا يمكن تسجيل مغادرة بتاريخ مستقبلي — اختر وقت المغادرة الفعلي"
        }

        // إلغاء أي ليلة زائدة أُضيفت تلقائياً بعد اليوم الفندقي للمغادرة الفعلية
        // (مثلاً: نسيان تسجيل المغادرة ثم تسجيلها بأثر رجعي قبل بداية اليوم الفندقي الجديد).
        // حجز إرثي فارغ الهوية يأخذ UUID عشوائياً يُحفظ مع
        // المغادرة قبل أي هوية رد حتمية أو رفع.
        val bookingUuid = fresh.localUuid.ifBlank { updatedBooking.localUuid }
            .ifBlank { java.util.UUID.randomUUID().toString() }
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

        // إعادة حساب الرد دائماً — لا فقط عند تمرير قالب رد: رصيد
        // الشاشة صفر قبل إلغاء الليلة الزائدة لا يعني صفراً بعدها.
        // قالب فارغ أو بمبلغ صفر = لا رد متوقع من الشاشة، وحركة
        // الرد تُنشأ متى صار الرصيد المعاد حسابه دائناً.
        val requestedRefund = refundPayment?.let {
            BookingFinancials.wholeAmount(-it.amount)
        } ?: 0.0
        if (refundPayment != null) {
            require(refundPayment.amount <= 0 && requestedRefund >= 0 &&
                BookingFinancials.isWholeAmount(refundPayment.amount)
            ) { "مبلغ الرد النقدي يجب أن يكون ريالات صحيحة موجبة" }
        }
        val payments = db.paymentsDao()
            .getByBookingOrUuidOnce(fresh.id, bookingUuid.ifBlank { null })
        // مسند محسوب موحّد نفسه في الدفع/التقارير: ملغاة بأي علامة
        // ورد مغادرة حجز نشط خارج المدفوع.
        val counted = CountedPaymentPredicate(listOf(fresh.toDomain()))
        val paid = BookingFinancials.wholeAmount(
            payments.map { it.toDomain() }
                .filter { counted(it) }
                .sumOf { BookingFinancials.wholeAmount(it.amount) }
        )
        // المستحق يُعاد حسابه هنا بعد إلغاء الليالي الزائدة من
        // الليالي/التعديلات الطازجة، لا يُوثق برقم واجهة قد يتقادم
        // قبل التأكيد؛ لقطة الشاشة احتياط فقط بلا محرك حساب.
        val recomputedDue = enhancedCalculation
            ?.calculateForBooking(
                fresh.toDomain().copy(
                    status = updatedBooking.status,
                    actualCheckout = updatedBooking.actualCheckout
                )
            )?.financialSummary?.totalDue
        val due = recomputedDue ?: totalDueAtCheckout
        var refundAmount = 0.0
        if (due == null) {
            // بلا محرك ولا لقطة مستحق لا يُخترع رد من فراغ؛ قالب
            // صريح موجب يبقى كما كان قبل إعادة الحساب.
            refundAmount = requestedRefund
        } else {
            val credit = BookingFinancials.wholeAmount(
                paid - BookingFinancials.wholeAmount(due)
            )
            refundAmount = when {
                // متبقٍّ موجب أو صفر وبلا رد متوقع: مغادرة بلا حركة.
                credit <= 0 && requestedRefund == 0.0 -> 0.0
                // صار الرصيد دائناً بعد إلغاء الليالي ولو كان صفراً
                // في الشاشة: الرد كاملاً، لا بقاء مال النزيل بلا حركة.
                credit > 0 && requestedRefund == 0.0 -> credit
                credit == requestedRefund -> credit.coerceAtLeast(0.0)
                // تجاوز الرد الصريح مشروط باتساق لقطة الشاشة مع
                // المدفوعات الحالية: الرد المطلوب يجب أن يساوي
                // (المدفوع − المستحق عند التأكيد) حتى يكون اختلافه
                // عن الرصيد المعاد حسابه ناتجاً فقط عن تقصير
                // المغادرة. التقصير يثبت بإلغاء ليلة زائدة مخزنة،
                // أو بمغادرة رجعية ليوم فندقي قبل الجاري نقص بها
                // المستحق المعاد عن لقطة الشاشة ولو بلا صف مخزن
                // لليلة المقصّرة (مدفوع 35,000 ومستحق معروض
                // 30,000 وتقصير ليلة 10,000 ← رد 15,000 لا رفض).
                // مبلغ متقادم لا يتسق مع أي لقطة يُرفض.
                credit > requestedRefund &&
                    totalDueAtCheckout != null &&
                    requestedRefund == BookingFinancials.wholeAmount(
                        paid - BookingFinancials.wholeAmount(totalDueAtCheckout)
                    ).coerceAtLeast(0.0) &&
                    (extraNightsVoided ||
                        (checkoutHotelDayKey != null &&
                            checkoutHotelDayKey <
                                HotelTimeEngine.currentHotelDayKey() &&
                            BookingFinancials.wholeAmount(due) <
                                BookingFinancials.wholeAmount(
                                    totalDueAtCheckout
                                ))) -> credit
                else -> throw IllegalStateException(
                    "تغيّر رصيد النزيل قبل التأكيد (الدائن الآن " +
                        "${credit.coerceAtLeast(0.0).toLong()} ريال) — راجع المبلغ وأعد التأكيد"
                )
            }
        }
        var preparedRefund: Payment? = null
        if (refundAmount > 0) {
            val priorRefunds = payments.filter {
                it.referenceNumber?.startsWith(CHECKOUT_REFUND_REFERENCE) == true
            }
            check(priorRefunds.none { !it.isVoided && it.deletedAt == null }) {
                "سُجّل رد نقدي لهذا الحجز مسبقاً — لا رد ثانٍ"
            }
            val template = refundPayment ?: Payment(
                paymentMethod = "نقدي",
                revenueType = "room",
                notes = "رد نقدي عند المغادرة - رصيد دائن للنزيل"
            )
            preparedRefund = template.copy(
                bookingLocalId = fresh.id,
                bookingUuidCache = bookingUuid.ifBlank { null },
                roomNumber = fresh.roomNumber,
                amount = -refundAmount,
                paymentMethod = "نقدي",
                revenueType = template.revenueType.ifBlank { "room" },
                referenceNumber = CHECKOUT_REFUND_REFERENCE,
                // حركة نقدية الآن لا رصيد معلّق ولا ملغاة: تُحسب
                // في الصندوق فوراً مهما حمل القالب.
                isPendingBalance = false,
                isVoided = false,
                // الجديد فقط بصيغة Dart: أول جيل هويته غير موجودة
                // بين دفعات الحجز (بمقارنة مطبعة بلا شرطات/حالة).
                // رد قديم ملغى بهوية Kotlin السابقة لا يحجز جيل Dart
                // 0 ولا يُمسّ؛ ورد Dart ملغى/محذوف يفتح الجيل التالي.
                localUuid = template.localUuid.ifBlank {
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
                localUuid = bookingUuid,
                status = updatedBooking.status,
                actualCheckout = updatedBooking.actualCheckout,
                calculatedNights = updatedBooking.calculatedNights
            )
        )
        val refundId = preparedRefund?.let { paymentsRepository.insert(it) }
        // مصالحة الدين داخل معاملة المغادرة والرد: متبقٍّ بعد
        // الرد وحده يحدد الدين، والمسدد لا يُفتح بالمغادرة.
        if (due != null && outboxRepository != null) {
            val remainingAfterCheckout = BookingFinancials.wholeAmount(
                BookingFinancials.wholeAmount(due) - (paid - refundAmount)
            ).coerceAtLeast(0.0)
            DebtReconciliation.reconcileBookingRemaining(
                db = db,
                outboxRepository = outboxRepository,
                bookingId = fresh.id,
                bookingUuid = bookingUuid,
                bookingRemaining = remainingAfterCheckout
            )
        }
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
