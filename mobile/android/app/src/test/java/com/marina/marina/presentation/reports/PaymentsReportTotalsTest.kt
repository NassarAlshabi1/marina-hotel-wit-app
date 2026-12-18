package com.marina.marina.presentation.reports

import com.marina.marina.domain.model.Booking
import org.junit.Assert.assertEquals
import org.junit.Test

/** تقرير المدفوعات: المتبقي والفائض إجماليان منفصلان بريالات كاملة. */
class PaymentsReportTotalsTest {

    @Test
    fun surplusDoesNotOffsetAnotherGuestsRemaining() {
        val bookings = listOf(
            Booking(id = 1, remainingBalanceCached = 30_000.0),
            Booking(id = 2, remainingBalanceCached = -20_000.0),
            Booking(id = 3, remainingBalanceCached = 0.0)
        )
        val (remaining, surplus) = paymentsReportBalanceTotals(bookings)
        // لا مقاصة: المتبقي 30,000 والفائض 20,000 — لا 10,000.
        assertEquals(30_000.0, remaining, 0.0)
        assertEquals(20_000.0, surplus, 0.0)
    }

    @Test
    fun fractionalBalancesAreTruncatedToWholeRiyals() {
        val bookings = listOf(
            Booking(id = 1, remainingBalanceCached = 10_000.75),
            Booking(id = 2, remainingBalanceCached = -5_000.9)
        )
        val (remaining, surplus) = paymentsReportBalanceTotals(bookings)
        assertEquals(10_000.0, remaining, 0.0)
        assertEquals(5_000.0, surplus, 0.0)
    }
}
