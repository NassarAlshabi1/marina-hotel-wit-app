package com.marina.marina.domain.util

import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.CountedPaymentPredicate
import com.marina.marina.domain.model.Payment
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * مسند الدفعة المحسوبة الموحّد: رد CHECKOUT_REFUND الملغي ‎-134000
 * (علامة إلغاء دون علم isVoided) لا يدخل إيراد Telegram/NightAudit
 * ولا مدفوع الحجز، والرد الصحيح بعد مغادرة فعلية يبقى محسوبًا.
 */
class CountedPaymentPredicateTest {

    private val day = "2026-12-25"

    private val activeBooking = Booking(
        id = 1,
        roomNumber = "401",
        status = "نشط",
        checkinDate = "2026-12-20 15:00:00",
        actualCheckout = null,
        localUuid = "booking-active"
    )

    private val leftBooking = Booking(
        id = 2,
        roomNumber = "402",
        status = "checked_out",
        checkinDate = "2026-12-20 15:00:00",
        actualCheckout = "2026-12-25 15:00:00",
        localUuid = "booking-left"
    )

    private fun payment(
        uuid: String,
        amount: Double,
        booking: Booking,
        reference: String? = null,
        voidedAt: Long? = null,
        voidReason: String? = null,
        pending: Boolean = false
    ) = Payment(
        bookingLocalId = booking.id,
        bookingUuidCache = booking.localUuid,
        amount = amount,
        paymentDate = "2026-12-25 16:00:00",
        hotelDayKey = day,
        paymentMethod = "نقدي",
        referenceNumber = reference,
        isVoided = false,
        voidedAt = voidedAt,
        voidReason = voidReason,
        isPendingBalance = pending,
        localUuid = uuid
    )

    private val payments = listOf(
        payment("pay-normal", 200_000.0, activeBooking),
        // الرد الملغي: isVoided=false لكن علامتا الإلغاء موجودتان.
        payment(
            "pay-voided-refund", -134_000.0, activeBooking,
            reference = "CHECKOUT_REFUND",
            voidedAt = 1_766_700_000L,
            voidReason = "إلغاء مغادرة خاطئة"
        ),
        // رد بلا علامة لكن الحجز نشط بلا مغادرة فعلية.
        payment(
            "pay-active-refund", -5_000.0, activeBooking,
            reference = "CHECKOUT_REFUND"
        ),
        // رد صحيح بعد مغادرة فعلية: محسوب.
        payment(
            "pay-left-refund", -7_000.0, leftBooking,
            reference = "CHECKOUT_REFUND"
        ),
        payment("pay-pending", 9_000.0, activeBooking, pending = true)
    )

    @Test
    fun `predicate excludes voided marked and active refund only`() {
        val predicate = CountedPaymentPredicate(listOf(activeBooking, leftBooking))
        val counted = payments.filter { predicate(it) }
        assertEquals(
            listOf("pay-normal", "pay-left-refund"),
            counted.map { it.localUuid }
        )
        assertEquals(193_000.0, counted.sumOf { it.amount }, 0.0)
    }

    @Test
    fun `night audit revenue ignores cancelled refund and lists voided`() {
        val summary = NightAuditReportBuilder.build(
            hotelDayKey = day,
            generatedAtLabel = "2026-12-25 23:30:00",
            rooms = emptyList(),
            bookings = listOf(activeBooking, leftBooking),
            payments = payments,
            expenses = emptyList(),
            debts = emptyList(),
            salaryWithdrawals = emptyList()
        )
        assertEquals(193_000.0, summary.revenue, 0.0)
        assertEquals(2, summary.paymentCount)
        assertEquals(-134_000.0, summary.voidedPaymentsToday, 0.0)
        assertEquals(1, summary.voidedPaymentCountToday)
        assertEquals(9_000.0, summary.pendingPayments, 0.0)
    }

    @Test
    fun `booking paid amount ignores cancelled refund`() {
        val summary = BookingFinancials.calculate(
            booking = activeBooking,
            roomRate = 10_000.0,
            payments = payments.filter { it.bookingLocalId == activeBooking.id },
            nowMillis = HotelTimeEngine.parseDate("2026-12-25 16:00:00") ?: 0L
        )
        assertEquals(200_000.0, summary.paidAmount, 0.0)
    }

    @Test
    fun `telegram gate is admin or manager only`() {
        assertTrue(AuthUser(userType = "admin").canManageTelegramConfig)
        assertTrue(AuthUser(userType = "manager").canManageTelegramConfig)
        assertTrue(
            AuthUser(userType = "employee", permissions = listOf("all"))
                .canManageTelegramConfig
        )
        assertFalse(AuthUser(userType = "supervisor").canManageTelegramConfig)
        assertFalse(AuthUser(userType = "employee").canManageTelegramConfig)
    }
}
