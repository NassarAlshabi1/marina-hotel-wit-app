package com.marina.marina.presentation.payments

import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.HotelTimeEngine
import org.junit.Assert.assertEquals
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
    fun `payments overview excludes voided rows from daily monthly and grand totals`() {
        val now = HotelTimeEngine.formatIso(System.currentTimeMillis())
        val todayKey = HotelTimeEngine.currentHotelDayKey()
        val state = PaymentsUiState(
            payments = listOf(
                Payment(id = 1, amount = 750.0, paymentDate = now, hotelDayKey = todayKey),
                Payment(id = 2, amount = 5000.0, paymentDate = now, hotelDayKey = todayKey, isVoided = true)
            )
        )

        assertEquals(1, state.todayPayments.size)
        assertEquals(750.0, state.todayTotal, 0.001)
        assertEquals(750.0, state.monthTotal, 0.001)
        assertEquals(750.0, state.grandTotal, 0.001)
    }
}
