package com.marina.marina.presentation.payments

import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.HotelTimeEngine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PaymentSummaryStateTest {

    @Test
    fun `history hides voided rows like Dart and excludes them from amount and count`() {
        val state = PaymentHistoryUiState(
            payments = listOf(
                Payment(id = 1, amount = 750.0),
                Payment(id = 2, amount = 5000.0, isVoided = true)
            )
        )

        assertEquals(1, state.visible.size)
        assertEquals(1L, state.visible.single().id)
        assertEquals(1, state.nonVoidedVisible.size)
        assertEquals(1, state.paymentCount)
        assertEquals(750.0, state.totalAmount, 0.001)
    }

    @Test
    fun `history with only voided rows shows empty list and zero counted payments`() {
        val state = PaymentHistoryUiState(
            payments = listOf(Payment(id = 7, amount = 2000.0, isVoided = true))
        )

        assertEquals(0, state.visible.size)
        assertEquals(0, state.paymentCount)
        assertEquals(0.0, state.totalAmount, 0.001)
    }

    @Test
    fun `payments overview card shows current hotel day amounts only`() {
        val now = HotelTimeEngine.formatIso(System.currentTimeMillis())
        val todayKey = HotelTimeEngine.currentHotelDayKey()
        val previousKey = HotelTimeEngine.shiftCalendarDateKey(todayKey, -1)!!
        val state = PaymentsUiState(
            payments = listOf(
                Payment(id = 1, amount = 750.0, paymentDate = now, hotelDayKey = todayKey),
                Payment(id = 2, amount = 5000.0, paymentDate = now, hotelDayKey = todayKey, isVoided = true),
                // دفعة يوم فندقي سابق لا تدخل بطاقة اليوم الحالي مهما كبرت.
                Payment(id = 3, amount = 9000.0, paymentDate = now, hotelDayKey = previousKey)
            )
        )

        assertEquals(1, state.todayPayments.size)
        assertEquals(750.0, state.todayTotal, 0.001)
    }

    @Test
    fun `pending legacy payments stay visible but out of every total until resolved`() {
        val now = HotelTimeEngine.formatIso(System.currentTimeMillis())
        val todayKey = HotelTimeEngine.currentHotelDayKey()
        val rows = listOf(
            Payment(id = 1, amount = 750.0, paymentDate = now, hotelDayKey = todayKey),
            Payment(id = 2, amount = 5000.0, paymentDate = now, hotelDayKey = todayKey,
                isPendingBalance = true)
        )
        val history = PaymentHistoryUiState(payments = rows)
        assertEquals(2, history.visible.size)
        assertEquals(1, history.pendingCount)
        assertEquals(1, history.paymentCount)
        assertEquals(750.0, history.totalAmount, 0.001)

        val overview = PaymentsUiState(payments = rows)
        assertEquals(1, overview.todayPayments.size)
        assertEquals(750.0, overview.todayTotal, 0.001)
    }

    @Test
    fun `void button only for counted payments of current hotel day`() {
        val todayKey = HotelTimeEngine.currentHotelDayKey()
        val previousKey = HotelTimeEngine.shiftCalendarDateKey(todayKey, -1)!!
        val state = PaymentHistoryUiState(canVoidPayments = true)

        assertTrue(state.canVoidPayment(
            Payment(id = 1, amount = 7000.0, hotelDayKey = todayKey), todayKey
        ))
        assertFalse(state.canVoidPayment(
            Payment(id = 2, amount = 7000.0, hotelDayKey = previousKey), todayKey
        ))
        assertFalse(state.canVoidPayment(
            Payment(id = 3, amount = 7000.0, hotelDayKey = todayKey,
                isPendingBalance = true), todayKey
        ))
        assertFalse(PaymentHistoryUiState(canVoidPayments = false).canVoidPayment(
            Payment(id = 4, amount = 7000.0, hotelDayKey = todayKey), todayKey
        ))
    }
}
