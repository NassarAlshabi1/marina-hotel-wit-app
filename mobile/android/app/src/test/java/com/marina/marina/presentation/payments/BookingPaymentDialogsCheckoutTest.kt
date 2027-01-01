package com.marina.marina.presentation.payments

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * انحدار حوار المغادرة: المستحق عند تقصير الليالي جمع أسعار الليالي
 * الباقية فعلاً لا نسبة تناسبية، والمغادرة المستقبلية مرفوضة.
 */
class BookingPaymentDialogsCheckoutTest {

    private fun night(sequence: Int, rate: Double) = BookingNight(
        hotelDayKey = "2026-09-0$sequence",
        nightlyRate = rate,
        sequence = sequence,
        baseRate = rate,
        finalRate = rate,
        localUuid = "night-$sequence"
    )

    @Test
    fun `effective due sums remaining nights not proportional share`() {
        // ليلتان 20,000 ثم 10,000 ومدفوع 25,000 ومغادرة بعد الأولى:
        // المستحق 20,000 والرد 5,000 — التناسبي كان يعطي مستحق
        // 15,000 ورداً وهمياً 10,000.
        val booking = Booking(
            roomNumber = "101",
            checkinDate = "2026-09-01 15:00",
            checkoutDate = "2026-09-03 12:00",
            status = "محجوزة",
            localUuid = "b-dialog-due"
        )
        val due = checkoutDialogEffectiveDue(
            booking = booking,
            roomPrice = 10_000.0,
            nights = listOf(night(1, 20_000.0), night(2, 10_000.0)),
            adjustments = emptyList(),
            summaryTotalAmount = 30_000.0,
            baseNights = 2,
            selectedNights = 1
        )
        assertEquals(20_000.0, due, 0.0)
        assertEquals(5_000.0, 25_000.0 - due, 0.0)
    }

    @Test
    fun `no shortening keeps summary total and total discount stays frozen`() {
        val nights = listOf(night(1, 20_000.0), night(2, 10_000.0))
        val booking = Booking(
            roomNumber = "101",
            checkinDate = "2026-09-01 15:00",
            checkoutDate = "2026-09-03 12:00",
            status = "محجوزة",
            discount = 5_000.0,
            discountType = "total",
            localUuid = "b-dialog-discount"
        )
        // بلا تقصير: مستحق الملخص حرفياً.
        assertEquals(
            25_000.0,
            checkoutDialogEffectiveDue(
                booking, 10_000.0, nights, emptyList(),
                summaryTotalAmount = 25_000.0,
                baseNights = 2, selectedNights = 2
            ),
            0.0
        )
        // تقصير لليلة الأولى: 20,000 − خصم كلي مجمد 5,000 = 15,000
        // لا حصة تناسبية من الصافي.
        assertEquals(
            15_000.0,
            checkoutDialogEffectiveDue(
                booking, 10_000.0, nights, emptyList(),
                summaryTotalAmount = 25_000.0,
                baseNights = 2, selectedNights = 1
            ),
            0.0
        )
    }

    @Test
    fun `future checkout is rejected`() {
        val now = 1_700_000_000_000L
        assertTrue(isFutureCheckoutMillis(now + 1, now))
        assertFalse(isFutureCheckoutMillis(now, now))
        assertFalse(isFutureCheckoutMillis(now - 1, now))
    }
}
