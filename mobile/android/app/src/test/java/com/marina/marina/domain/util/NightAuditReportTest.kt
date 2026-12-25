package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.CashTransaction
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.ExpenseKind
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.model.SalaryWithdrawal
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NightAuditReportTest {

    private val day = "2026-12-24"

    @Test
    fun `builds executive rooms movement finance balances and alerts`() {
        val summary = NightAuditReportBuilder.build(
            hotelDayKey = day,
            generatedAtLabel = "2026-12-24 23:30:00",
            rooms = listOf(
                Room(roomNumber = "101", status = "محجوزة"),
                Room(roomNumber = "102", status = "شاغرة"),
                Room(roomNumber = "103", status = "صيانة"),
                Room(roomNumber = "104", status = "مغلقة")
            ),
            bookings = listOf(
                Booking(
                    roomNumber = "101",
                    status = "نشط",
                    checkinDate = "2026-12-24 15:00:00",
                    checkoutDate = "2026-12-24",
                    hotelDayCheckin = day,
                    remainingBalanceCached = 10_000.9,
                    isOverdue = true,
                    needsCheckoutReview = true
                ),
                Booking(
                    roomNumber = "105",
                    status = "نشط",
                    checkinDate = "2026-12-23 15:00:00",
                    hotelDayCheckin = "2026-12-23",
                    remainingBalanceCached = -5_000.9
                ),
                Booking(
                    roomNumber = "106",
                    status = "checked_out",
                    checkinDate = "2026-12-22 15:00:00",
                    hotelDayCheckin = "2026-12-22",
                    actualCheckout = "2026-12-24 12:00:00",
                    hotelDayCheckout = day
                )
            ),
            payments = listOf(
                Payment(
                    amount = 100_000.9,
                    paymentDate = "2026-12-24 16:00:00",
                    hotelDayKey = day,
                    paymentMethod = "نقدي",
                    revenueType = "غرف"
                ),
                Payment(
                    amount = 50_000.0,
                    paymentDate = "2026-12-24 17:00:00",
                    hotelDayKey = day,
                    paymentMethod = "تحويل",
                    revenueType = "غرف"
                ),
                Payment(
                    amount = 9_000.0,
                    paymentDate = "2026-12-24 18:00:00",
                    hotelDayKey = day,
                    isVoided = true
                ),
                Payment(
                    amount = 7_000.0,
                    paymentDate = "2026-12-20 18:00:00",
                    hotelDayKey = "2026-12-20",
                    isPendingBalance = true
                ),
                Payment(
                    amount = 80_000.0,
                    paymentDate = "2026-12-23 18:00:00",
                    hotelDayKey = "2026-12-23"
                )
            ),
            expenses = listOf(
                Expense(
                    expenseType = "سحب راتب",
                    expenseKind = ExpenseKind.WITHDRAWAL,
                    amount = 20_000.0,
                    date = "2026-12-24 16:00:00",
                    hotelDayKey = day,
                    relatedId = 1L,
                    localUuid = "salary-expense-1"
                ),
                Expense(
                    expenseType = "كهرباء",
                    expenseKind = ExpenseKind.NORMAL,
                    amount = 30_000.0,
                    date = "2026-12-24 16:00:00",
                    hotelDayKey = day
                ),
                Expense(
                    expenseType = "خصم من الراتب",
                    expenseKind = ExpenseKind.DEDUCTION,
                    amount = 7_000.0,
                    date = "2026-12-24 16:00:00",
                    hotelDayKey = day
                )
            ),
            debts = listOf(
                Debt(
                    remainingAmount = 12_000.0,
                    isSettled = false,
                    hotelDayOpened = day
                ),
                Debt(
                    remainingAmount = 3_000.0,
                    isSettled = false,
                    hotelDayOpened = "2026-12-20"
                ),
                Debt(
                    remainingAmount = 0.0,
                    isSettled = true,
                    hotelDayClosed = day
                )
            ),
            salaryWithdrawals = listOf(
                // مرآة مصروف الرواتب أعلاه: لا تُعدّ نقدًا مرة ثانية.
                SalaryWithdrawal(
                    employeeId = 1L,
                    expenseUuid = "salary-expense-1",
                    amount = 20_000.0,
                    withdrawDate = HotelTimeEngine.atHotelTime(2026, 12, 24, 16, 0),
                    hotelDayKey = day,
                    withdrawalType = "سحب راتب",
                    localUuid = "mirror-1"
                ),
                // سحب مباشر بلا مصروف مقابل: يدخل الرواتب والمصروفات.
                SalaryWithdrawal(
                    employeeId = 2L,
                    amount = 10_000.0,
                    withdrawDate = HotelTimeEngine.atHotelTime(2026, 12, 24, 17, 0),
                    hotelDayKey = day,
                    withdrawalType = "سلفة",
                    reason = "direct_withdrawal_test",
                    localUuid = "direct-1"
                )
            ),
            cashTransactions = listOf(
                CashTransaction(
                    transactionType = "receipt",
                    amount = 150_000.0,
                    transactionTime = "2026-12-24 18:00:00"
                )
            ),
            syncPendingCount = 2,
            syncDeadLetterCount = 1
        )

        assertEquals(4, summary.totalRooms)
        assertEquals(1, summary.occupiedRooms)
        assertEquals(1, summary.vacantRooms)
        assertEquals(1, summary.maintenanceRooms)
        assertEquals(1, summary.otherRooms)
        assertEquals(25.0, summary.occupancyPercent, 0.0)
        assertEquals(2, summary.activeBookings)
        assertEquals(1, summary.checkinsToday)
        assertEquals(1, summary.actualCheckoutsToday)
        assertEquals(1, summary.expectedCheckoutsToday)
        assertEquals(1, summary.overdueBookings)
        assertEquals(1, summary.checkoutReviewBookings)

        assertEquals(150_000.0, summary.revenue, 0.0)
        assertEquals(2, summary.paymentCount)
        assertEquals(60_000.0, summary.cashExpenses, 0.0)
        assertEquals(3, summary.cashExpenseCount)
        assertEquals(30_000.0, summary.salaryExpenses, 0.0)
        assertEquals(2, summary.salaryExpenseCount)
        assertEquals(10_000.0, summary.directSalaryWithdrawals, 0.0)
        assertEquals(30_000.0, summary.otherExpenses, 0.0)
        assertEquals(90_000.0, summary.net, 0.0)
        assertEquals(7_000.0, summary.nonCashSalaryAdjustments, 0.0)

        assertEquals(10_000.0, summary.activeRemaining, 0.0)
        assertEquals(5_000.0, summary.guestCredit, 0.0)
        assertEquals(15_000.0, summary.unsettledDebts, 0.0)
        assertEquals(2, summary.unsettledDebtCount)
        assertEquals(1, summary.debtsOpenedToday)
        assertEquals(1, summary.debtsClosedToday)
        assertEquals(7_000.0, summary.pendingPayments, 0.0)
        assertEquals(9_000.0, summary.voidedPaymentsToday, 0.0)
        assertTrue(summary.alertCount > 0)
    }

    @Test
    fun `formatter has all sections english numerals and whole riyals`() {
        val summary = NightAuditReportBuilder.build(
            hotelDayKey = day,
            generatedAtLabel = "2026-12-24 23:30:00",
            rooms = listOf(Room(roomNumber = "101", status = "محجوزة")),
            bookings = emptyList(),
            payments = listOf(
                Payment(
                    amount = 1_234.9,
                    paymentDate = "2026-12-24 16:00:00",
                    hotelDayKey = day,
                    paymentMethod = "نقدي ١",
                    revenueType = "غرف"
                )
            ),
            expenses = emptyList(),
            debts = emptyList(),
            salaryWithdrawals = emptyList()
        )

        val text = NightAuditReportFormatter.format(summary)

        assertTrue(text.contains("【الملخص التنفيذي】"))
        assertTrue(text.contains("【الغرف】"))
        assertTrue(text.contains("【حركة الحجوزات】"))
        assertTrue(text.contains("【المالي - اليوم الفندقي】"))
        assertTrue(text.contains("【الأرصدة"))
        assertTrue(text.contains("【المعاملات】"))
        assertTrue(text.contains("【التنبيهات】"))
        assertTrue(text.contains("1,234 ريال"))
        assertFalse(text.any { it in '٠'..'٩' || it in '۰'..'۹' })
        assertFalse(text.contains("1,234.9"))
    }

    @Test
    fun `empty day is explicit and safe`() {
        val summary = NightAuditReportBuilder.build(
            hotelDayKey = day,
            generatedAtLabel = "",
            rooms = emptyList(),
            bookings = emptyList(),
            payments = emptyList(),
            expenses = emptyList(),
            debts = emptyList(),
            salaryWithdrawals = emptyList()
        )

        assertEquals(0.0, summary.occupancyPercent, 0.0)
        assertEquals(0.0, summary.net, 0.0)
        assertEquals(0, summary.alertCount)
        assertTrue(NightAuditReportFormatter.format(summary).contains("لا تنبيهات"))
    }
}
