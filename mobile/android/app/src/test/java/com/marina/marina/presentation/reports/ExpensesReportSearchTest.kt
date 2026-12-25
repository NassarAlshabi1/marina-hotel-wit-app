package com.marina.marina.presentation.reports

import com.marina.marina.domain.util.CurrencyFormatter
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * بحث تقرير المصروفات: تطبيع عربي + كلمات AND + مبلغ + موظف، والمجاميع
 * وجدول PDF من الصفوف المطابقة المعروضة فقط.
 */
class ExpensesReportSearchTest {

    private fun row(
        type: String,
        description: String,
        amount: Double,
        employeeName: String? = null,
        isSalaryWithdrawal: Boolean = false,
        hasUnresolvedMirror: Boolean = false
    ) = ExpenseReportRow(
        date = "2026-09-25 15:00:00",
        displayDate = "2026-09-25",
        type = type,
        description = description,
        amount = amount,
        employeeId = if (employeeName != null) 7L else null,
        employeeName = employeeName,
        isSalaryWithdrawal = isSalaryWithdrawal,
        hasUnresolvedMirror = hasUnresolvedMirror
    )

    private val groups = listOf(
        ExpenseTypeGroup(
            type = "صيانة",
            rows = listOf(
                row("صيانة", "أحمد صيانة كهرباء", 15_000.0),
                row("صيانة", "سباكة حمامات", 4_000.0)
            ),
            subtotal = 19_000.0
        ),
        ExpenseTypeGroup(
            type = "وقود",
            rows = listOf(row("وقود", "ديزل مولد", 9_000.0)),
            subtotal = 9_000.0
        ),
        ExpenseTypeGroup(
            type = "سحب راتب",
            rows = listOf(
                row(
                    "سحب راتب", "سحب جزئي", 5_000.0,
                    employeeName = "محمد أحمد",
                    isSalaryWithdrawal = true,
                    hasUnresolvedMirror = true
                )
            ),
            subtotal = 5_000.0
        )
    )

    @Test
    fun `arabic normalization and multi word AND filter groups and totals`() {
        val result = searchExpensesReport(groups, "احمد كهرباء")

        assertEquals(1, result.groups.size)
        assertEquals("صيانة", result.groups.single().type)
        assertEquals(15_000.0, result.groups.single().subtotal, 0.0)
        assertEquals(15_000.0, result.totalAmount, 0.0)
        assertEquals(0.0, result.salaryTotal, 0.0)
        assertEquals(0, result.salaryCount)
        assertEquals(0, result.unresolvedMirrorCount)

        // كلمة غير مطابقة تُسقط الصف (AND لا OR).
        assertTrue(searchExpensesReport(groups, "احمد وقود").groups.isEmpty())
    }

    @Test
    fun `amount search with arabic digits`() {
        val result = searchExpensesReport(groups, "١٥٠٠٠")

        assertEquals(1, result.groups.flatMap { it.rows }.size)
        assertEquals(15_000.0, result.totalAmount, 0.0)
    }

    @Test
    fun `employee name search keeps salary totals of displayed rows only`() {
        val result = searchExpensesReport(groups, "محمد")

        assertEquals(1, result.groups.flatMap { it.rows }.size)
        assertEquals(5_000.0, result.totalAmount, 0.0)
        assertEquals(5_000.0, result.salaryTotal, 0.0)
        assertEquals(1, result.salaryCount)
        assertEquals(1, result.unresolvedMirrorCount)
    }

    @Test
    fun `blank query returns everything`() {
        val result = searchExpensesReport(groups, "  ")

        assertEquals(4, result.groups.flatMap { it.rows }.size)
        assertEquals(33_000.0, result.totalAmount, 0.0)
        assertEquals(5_000.0, result.salaryTotal, 0.0)
    }

    @Test
    fun `pdf table exports only displayed search results with matching total`() {
        val result = searchExpensesReport(groups, "احمد كهرباء")
        val state = ExpensesReportUiState(
            searchQuery = "احمد كهرباء",
            groups = result.groups,
            totalAmount = result.totalAmount,
            salaryTotal = result.salaryTotal,
            salaryCount = result.salaryCount
        )

        val table = expensesPdfTable(state)

        assertEquals(1, table.rows.size)
        assertTrue(table.rows.single().contains("أحمد صيانة كهرباء"))
        assertEquals(
            CurrencyFormatter.formatAmount(15_000.0),
            table.totalRow?.get(1)
        )
    }
}
