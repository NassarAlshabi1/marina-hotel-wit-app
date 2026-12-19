package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.BookingPriceAdjustmentService
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import java.nio.charset.StandardCharsets
import java.util.UUID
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
    private val priceAdjustmentService: BookingPriceAdjustmentService
) {

    /** تمديد إقامة + تسجيل الدفعة ذرياً. */
    suspend fun extendAndPay(updatedBooking: Booking, payment: Payment): Long =
        db.withTransaction {
            bookingsRepository.update(updatedBooking)
            paymentsRepository.insert(payment)
        }

    /** زيادة تفاوضية + تسجيل الدفعة ذرياً. */
    suspend fun negotiateAndPay(
        bookingId: Long,
        increasePerNight: Int,
        appliedBy: String?,
        payment: Payment
    ): Long = db.withTransaction {
        priceAdjustmentService.applyNegotiatedRateIncrease(
            bookingId = bookingId,
            amount = increasePerNight,
            appliedBy = appliedBy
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
     *  - هوية حركة الرد حتمية من UUID الحجز وعدد ردوده السابقة:
     *    جهازان يردّان الرصيد نفسه دون اتصال يولّدان الهوية نفسها
     *    فتُدمج عند المزامنة بدل ردّين، وإلغاء (void) ردٍّ سابق يفتح
     *    رقماً تالياً لرد جديد مشروع. مرجعها `CHECKOUT_REFUND` يميّزها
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

        var preparedRefund: Payment? = null
        var refundAmount = 0.0
        if (refundPayment != null) {
            refundAmount = BookingFinancials.wholeAmount(-refundPayment.amount)
            require(refundPayment.amount < 0 && refundAmount > 0 &&
                BookingFinancials.isWholeAmount(refundPayment.amount)
            ) { "مبلغ الرد النقدي يجب أن يكون ريالات صحيحة موجبة" }
            val bookingUuid = fresh.localUuid.ifBlank { updatedBooking.localUuid }
            val payments = db.paymentsDao()
                .getByBookingOrUuidOnce(fresh.id, bookingUuid.ifBlank { null })
            val priorRefunds = payments.filter {
                it.referenceNumber?.startsWith(CHECKOUT_REFUND_REFERENCE) == true
            }
            check(priorRefunds.none { !it.isVoided && it.deletedAt == null }) {
                "سُجّل رد نقدي لهذا الحجز مسبقاً — لا رد ثانٍ"
            }
            if (totalDueAtCheckout != null) {
                val paid = BookingFinancials.wholeAmount(
                    payments.filter { !it.isVoided && !it.isPendingBalance && it.deletedAt == null }
                        .sumOf { BookingFinancials.wholeAmount(it.amount) }
                )
                val credit = BookingFinancials.wholeAmount(
                    paid - BookingFinancials.wholeAmount(totalDueAtCheckout)
                )
                check(credit == refundAmount) {
                    "تغيّر رصيد النزيل قبل التأكيد (الدائن الآن " +
                        "${credit.coerceAtLeast(0.0).toLong()} ريال) — راجع المبلغ وأعد التأكيد"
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
                localUuid = refundPayment.localUuid.ifBlank {
                    UUID.nameUUIDFromBytes(
                        "checkout-refund:$bookingUuid:${priorRefunds.size + 1}"
                            .toByteArray(StandardCharsets.UTF_8)
                    ).toString()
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
        advancePayment: Payment?
    ) {
        db.withTransaction {
            bookingsRepository.update(booking)
            if (advancePayment != null) {
                paymentsRepository.insert(advancePayment.copy(bookingLocalId = booking.id))
            }
        }
    }
}
