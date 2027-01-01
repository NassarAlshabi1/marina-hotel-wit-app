package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.SalaryWithdrawal
import java.util.Calendar
import java.util.TimeZone
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * بنود المالية العالية 1–3 و5 (وحدة): سحوبات مباشرة، دورة شهرية
 * بمجاميع الدورة، خصم إداري فوق ليلي، حارس نقر مزدوج.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class FinanceHighItemsUnitTest {

    private fun millis(year: Int, month: Int, day: Int): Long =
        Calendar.getInstance(TimeZone.getTimeZone("Asia/Aden")).apply {
            clear()
            set(year, month - 1, day, 12, 0, 0)
        }.timeInMillis

    private val employee = Employee(
        id = 7, name = "موظف", basicSalary = 100_000.0,
        hireDate = "2026-01-15", status = "نشط", localUuid = "emp-uuid"
    )

    // ── بند 1: سحوبات مباشرة غير مرتبطة بمصروف ──────────────────────

    @Test
    fun directWithdrawalsDeductedFromEntitlementMirrorsExcluded() {
        val now = millis(2026, 4, 20) // 3 أشهر + 5 أيام متناسبة من دورة 30 يوماً
        val expenses = listOf(
            Expense(
                id = 1, localUuid = "exp-1", employeeUuid = "emp-uuid",
                expenseType = "سحب راتب", amount = 10_000.0, date = "2026-02-01"
            )
        )
        val withdrawals = listOf(
            // مرآة المصروف أعلاه — لا تُعد مرتين.
            SalaryWithdrawal(
                employeeId = 7, employeeUuid = "emp-uuid", expenseUuid = "exp-1",
                amount = 10_000.0, withdrawDate = millis(2026, 2, 1),
                withdrawalType = "سحب راتب", localUuid = "wd-mirror"
            ),
            // مباشرة بلا مصروف — تُخصم.
            SalaryWithdrawal(
                employeeId = 7, employeeUuid = "emp-uuid", expenseUuid = null,
                amount = 30_000.0, withdrawDate = millis(2026, 3, 1),
                withdrawalType = "سحب راتب", localUuid = "wd-direct",
                reason = "direct_withdrawal_1"
            ),
            // سلفة مباشرة — خانة السلف.
            SalaryWithdrawal(
                employeeId = 7, employeeUuid = "emp-uuid",
                amount = 20_000.0, withdrawDate = millis(2026, 3, 10),
                withdrawalType = "سلفة", localUuid = "wd-advance",
                reason = "direct_withdrawal_2"
            ),
            // موظف آخر — تُتجاهل رغم تطابق الرقمي.
            SalaryWithdrawal(
                employeeId = 7, employeeUuid = "other-uuid",
                amount = 99_000.0, withdrawDate = millis(2026, 3, 10),
                withdrawalType = "سحب راتب", localUuid = "wd-other"
            ),
            // محذوفة — تُتجاهل.
            SalaryWithdrawal(
                employeeId = 7, employeeUuid = "emp-uuid",
                amount = 5_000.0, withdrawDate = millis(2026, 3, 11),
                withdrawalType = "سحب راتب", localUuid = "wd-deleted",
                deletedAt = 1L
            )
        )
        val result = SalaryEntitlementCalculator.calculateEmployeeEntitlement(
            employee, expenses, now, withdrawals
        )
        assertEquals(316_666.0, result.totalEntitlement, 0.0)
        assertEquals(40_000.0, result.totalWithdrawals, 0.0) // 10k مصروف + 30k مباشرة
        assertEquals(20_000.0, result.totalAdvances, 0.0)
        assertEquals(50_000.0, result.directWithdrawalsTotal, 0.0)
        assertEquals(256_666.0, result.netEntitlement, 0.0)
    }

    @Test
    fun directCashLoanRepaymentOnlyReducesAdvanceBalance() {
        val now = millis(2026, 4, 20)
        val withdrawals = listOf(
            SalaryWithdrawal(
                employeeId = 7, employeeUuid = "emp-uuid",
                amount = 50_000.0, withdrawDate = millis(2026, 2, 1),
                withdrawalType = "سلفة", localUuid = "wd-adv",
                reason = "direct_withdrawal_1"
            ),
            SalaryWithdrawal(
                employeeId = 7, employeeUuid = "emp-uuid",
                amount = -20_000.0, withdrawDate = millis(2026, 3, 1),
                withdrawalType = "تسديد سلفة", localUuid = "wd-repay"
            )
        )
        val result = SalaryEntitlementCalculator.calculateEmployeeEntitlement(
            employee, emptyList(), now, withdrawals
        )
        assertEquals(50_000.0, result.totalAdvances, 0.0)
        assertEquals(20_000.0, result.installmentsPaid, 0.0)
        // التسديد النقدي لا يمس الصافي (النقد عاد للصندوق لا للموظف).
        assertEquals(266_666.0, result.netEntitlement, 0.0)
    }

    // ── بند 2: بطاقة دورة بمجاميع الدورة لا العمر ────────────────────

    @Test
    fun monthlyCycleUsesCycleTotalsNotLifetime() {
        // تعيين 15 يناير؛ الآن 20 أبريل ⇒ الدورة الحالية 15 أبريل–14 مايو.
        val now = millis(2026, 4, 20)
        val expenses = listOf(
            // دورة فبراير: سحب 40k (ضمن راتب الشهر — لا مرحّل).
            Expense(
                id = 1, localUuid = "e1", employeeUuid = "emp-uuid",
                expenseType = "سحب راتب", amount = 40_000.0, date = "2026-02-20"
            ),
            // الدورة الحالية: سحب 25k.
            Expense(
                id = 2, localUuid = "e2", employeeUuid = "emp-uuid",
                expenseType = "سحب راتب", amount = 25_000.0, date = "2026-04-16"
            )
        )
        val withdrawals = listOf(
            // مباشرة في الدورة الحالية: 5k.
            SalaryWithdrawal(
                employeeId = 7, employeeUuid = "emp-uuid",
                amount = 5_000.0, withdrawDate = millis(2026, 4, 18),
                withdrawalType = "سحب راتب", localUuid = "wd-cycle",
                reason = "direct_withdrawal_9"
            )
        )
        val cycle = SalaryEntitlementCalculator.calculateCurrentCycle(
            employee, expenses, withdrawals, now
        )
        assertEquals(30_000.0, cycle.withdrawals, 0.0)
        // فائض الدورات السابقة يرحل موقّعاً ولا يختفي.
        assertEquals(-260_000.0, cycle.carriedOverFromPrevious, 0.0)
        assertEquals(330_000.0, cycle.remainingBalance, 0.0)
        assertEquals(-330_000.0, cycle.carryOverToNext, 0.0)
    }

    @Test
    fun monthlyCycleCarriesOverPreviousCycleDeficit() {
        // دورة مارس: سحب 130k يغطيه فائض سابق مرحّل قبل أن يصير عجزاً.
        val now = millis(2026, 4, 20)
        val expenses = listOf(
            Expense(
                id = 1, localUuid = "e1", employeeUuid = "emp-uuid",
                expenseType = "سحب راتب", amount = 130_000.0, date = "2026-03-20"
            ),
            Expense(
                id = 2, localUuid = "e2", employeeUuid = "emp-uuid",
                expenseType = "سحب راتب", amount = 10_000.0, date = "2026-04-16"
            )
        )
        val cycle = SalaryEntitlementCalculator.calculateCurrentCycle(
            employee, expenses, emptyList(), now
        )
        assertEquals(10_000.0, cycle.withdrawals, 0.0)
        // فائض يناير/فبراير المرحّل يغطي تجاوز مارس قبل أي عجز.
        assertEquals(-170_000.0, cycle.carriedOverFromPrevious, 0.0)
        assertEquals(260_000.0, cycle.remainingBalance, 0.0)
    }

    // ── بند 3: خصم إداري لا يدمر خصماً ليلياً ────────────────────────

    @Test
    fun adminDiscountPreservesPerNightDiscountValue() {
        // دخول 1 سبتمبر 15:00 ومغادرة 6 سبتمبر 12:00 = 5 ليالٍ فندقية.
        val checkin = millis(2026, 9, 1) + 3L * 3600 * 1000
        val booking = Booking(
            roomNumber = "101",
            checkinDate = HotelTimeEngine.formatIso(checkin),
            actualCheckout = HotelTimeEngine.formatIso(checkin + (4L * 24 + 21) * 3600 * 1000),
            discount = 1_000.0,
            discountType = "per_night"
        )
        val total = BookingFinancials.adminDiscountTotal(
            booking, additionalAmount = 500.0, nowMillis = checkin + 10L * 24 * 3600 * 1000,
            nights = emptyList()
        )
        assertEquals(5_500.0, total, 0.0)
    }

    @Test
    fun adminDiscountOnTotalOrNone() {
        val totalBooking = Booking(discount = 2_000.0, discountType = "total")
        assertEquals(2_500.0, BookingFinancials.adminDiscountTotal(totalBooking, 500.0, nights = emptyList()), 0.0)
        assertEquals(500.0, BookingFinancials.adminDiscountTotal(Booking(), 500.0, nights = emptyList()), 0.0)
    }

    // ── بند 5: حارس نقر مزدوج ───────────────────────────────────────

    @Test
    fun singleFlightGuardAdmitsOneOperation() {
        val guard = SingleFlightGuard()
        assertTrue(guard.tryAcquire())
        assertFalse(guard.tryAcquire())
        guard.release()
        assertTrue(guard.tryAcquire())
        guard.release()
        assertFalse(guard.isInFlight)
    }
}
