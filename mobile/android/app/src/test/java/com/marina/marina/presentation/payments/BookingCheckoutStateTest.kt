package com.marina.marina.presentation.payments

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.HotelTimeEngine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

/**
 * نظير حساب `booking_checkout_screen.dart` (build l.188-260): دفتر نظيف
 * فقط، مدفوع بلا ملغاة/معلّقة، ومتبقٍّ موقّع لا يُقصّ إلى صفر.
 */
class BookingCheckoutStateTest {

    private fun booking() = Booking(
        checkinDate = "2026-09-01 14:01",
        checkoutDate = "2026-09-03 14:00",
        actualCheckout = "2026-09-03 14:00",
        expectedNights = 2,
        localUuid = "checkout-state-1"
    )

    private fun night(sequence: Int, finalRate: Double) = BookingNight(
        sequence = sequence, nightlyRate = finalRate,
        baseRate = finalRate, finalRate = finalRate
    )

    @Test
    fun `pending balance excluded and remaining stays signed`() {
        val state = CheckoutUiState(
            booking = booking(),
            nights = listOf(night(1, 5000.0), night(2, 5000.0)),
            payments = listOf(
                Payment(amount = 12000.0),
                Payment(amount = 3000.0, isPendingBalance = true),
                Payment(amount = 1000.0, isVoided = true)
            ),
            roomPrice = 5000.0
        )
        assertEquals(10000.0, state.totalDue, 0.001)
        assertEquals(12000.0, state.totalPaid, 0.001)
        // رصيد دائن للنزيل: سالب، لا صفر مقصوص.
        assertEquals(-2000.0, state.remaining, 0.001)
        assertEquals(2, state.nightsCount)
    }

    @Test
    fun `fallback applies active price adjustments per night`() {
        // بلا دفتر نظيف: زيادة تفاوض 500/ليلة من يوم الدخول تسري على
        // الليلتين — تجاهل booking_price_adjustments كان ينقص المستحق.
        val state = CheckoutUiState(
            booking = booking(),
            nights = emptyList(),
            adjustments = listOf(
                BookingPriceAdjustment(
                    bookingLocalUuid = "checkout-state-1", amount = 500.0,
                    effectiveHotelDay = "2026-09-01", adjustmentType = 1,
                    adjustmentMode = "per_night"
                )
            ),
            roomPrice = 5000.0
        )
        assertEquals(11000.0, state.nightTotal, 0.001)
        assertEquals(11000.0, state.totalDue, 0.001)
    }

    @Test
    fun `fallback applies scheduled discount adjustment only on its day`() {
        val state = CheckoutUiState(
            booking = booking(),
            nights = emptyList(),
            adjustments = listOf(
                BookingPriceAdjustment(
                    bookingLocalUuid = "checkout-state-1", amount = 1000.0,
                    effectiveHotelDay = "2026-09-02", endHotelDay = "2026-09-02",
                    adjustmentType = 0, adjustmentMode = "per_night"
                )
            ),
            roomPrice = 5000.0
        )
        // ليلة كاملة 5000 + ليلة مخصومة 4000.
        assertEquals(9000.0, state.nightTotal, 0.001)
    }

    @Test
    fun `dirty ledger falls back to live nights at room price`() {
        val state = CheckoutUiState(
            booking = booking(),
            // فجوة تسلسل (1،3): دفتر متسخ يُهمل كلياً كما في Dart.
            nights = listOf(night(1, 4000.0), night(3, 4000.0)),
            payments = emptyList(),
            roomPrice = 5000.0
        )
        assertFalse(state.nightsAreClean)
        assertEquals(2, state.actualNights)
        assertEquals(2, state.nightsCount)
        assertEquals(10000.0, state.nightTotal, 0.001)
        assertEquals(
            HotelTimeEngine.nightsWithCutoff(
                HotelTimeEngine.parseDate("2026-09-01 14:01")!!,
                HotelTimeEngine.parseDate("2026-09-03 14:00")
            ),
            state.actualNights
        )
    }
}
