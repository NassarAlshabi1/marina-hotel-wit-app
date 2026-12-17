package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.util.BookingPriceAdjustmentService
import com.marina.marina.domain.util.StatusUtils
import javax.inject.Inject
import javax.inject.Singleton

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
     * مغادرة ذرية: تحديث الحجز (مكتمل + خروج فعلي) + مردود اختياري
     * كدفعة سالبة + تحرير الغرفة إن كانت مشغولة — كلها أو لا شيء.
     */
    suspend fun checkout(
        updatedBooking: Booking,
        refundPayment: Payment? = null,
        freeRoomNumber: String? = updatedBooking.roomNumber
    ) {
        db.withTransaction {
            bookingsRepository.update(updatedBooking)
            if (refundPayment != null) {
                paymentsRepository.insert(refundPayment)
            }
            if (!freeRoomNumber.isNullOrBlank()) {
                roomsRepository.getByNumber(freeRoomNumber)?.let { room ->
                    if (StatusUtils.isRoomOccupied(room.status)) {
                        roomsRepository.update(room.copy(status = "شاغرة"))
                    }
                }
            }
        }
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
