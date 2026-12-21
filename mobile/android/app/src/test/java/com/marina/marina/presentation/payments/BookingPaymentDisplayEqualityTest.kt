package com.marina.marina.presentation.payments

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * اعتماد نسخة الخادم أثناء الرفع التلقائي يغيّر طوابع المزامنة وحدها؛
 * شاشة المدفوعات لا تعيد الحساب/التركيب عندها (اهتزاز الشاشة)،
 * وأي تغيير مرئي حقيقي يمرّ فوراً.
 */
class BookingPaymentDisplayEqualityTest {

    @Test
    fun `booking stamp-only sync change is display-equal`() {
        val booking = Booking(id = 1, guestName = "نزيل", roomNumber = "103", version = 1)
        val adopted = booking.copy(serverId = 9, serverBookingId = 9, updatedAt = 999L, version = 2)
        assertTrue(bookingDisplayEquals(booking, adopted))
        assertTrue(bookingDisplayEquals(null, null))
        assertFalse(bookingDisplayEquals(booking, null))
    }

    @Test
    fun `booking visible change is not display-equal`() {
        val booking = Booking(id = 1, guestName = "نزيل", totalPaidCached = 1000.0)
        assertFalse(bookingDisplayEquals(booking, booking.copy(guestName = "آخر")))
        assertFalse(bookingDisplayEquals(booking, booking.copy(totalPaidCached = 2000.0)))
    }

    @Test
    fun `payment stamp-only sync change is display-equal`() {
        val payment = Payment(id = 1, amount = 5000.0, version = 1)
        val adopted = payment.copy(serverId = 7, updatedAt = 999L, version = 2)
        assertTrue(paymentsDisplayEquals(listOf(payment), listOf(adopted)))
        assertFalse(paymentsDisplayEquals(listOf(payment), listOf(payment.copy(amount = 6000.0))))
        assertFalse(paymentsDisplayEquals(listOf(payment), emptyList()))
    }
}
