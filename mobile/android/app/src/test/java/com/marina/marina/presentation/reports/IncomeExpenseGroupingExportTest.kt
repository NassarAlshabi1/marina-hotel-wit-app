package com.marina.marina.presentation.reports

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class IncomeExpenseGroupingExportTest {
    private fun entry(
        day: String,
        income: Boolean,
        amount: Double,
        salary: Boolean = false,
        description: String = "قيد"
    ) = IncomeExpenseEntry(
        date = 0L,
        dateKey = day,
        isIncome = income,
        description = description,
        amount = amount,
        roomNumber = "",
        guestName = "",
        paymentMethod = "",
        revenueType = if (salary) "رواتب" else "تشغيل",
        isSalary = salary
    )

    private val entries = listOf(
        entry("2026-12-26", true, 1000.0),
        entry("2026-12-26", false, 300.0, salary = true),
        entry("2026-12-27", false, 200.0),
        entry("2027-01-01", true, 500.0)
    )

    @Test
    fun groupsDailyMonthlyYearly() {
        val daily = buildIncomeExpenseGroups(entries, "daily")
        assertEquals(listOf("2027-01-01", "2026-12-27", "2026-12-26"), daily.map { it.key })
        assertEquals(700.0, daily.last().net, 0.0)
        assertEquals(300.0, daily.last().salaryTotal, 0.0)

        val monthly = buildIncomeExpenseGroups(entries, "monthly")
        assertEquals(listOf("2027-01", "2026-12"), monthly.map { it.key })
        assertEquals(500.0, monthly.last().net, 0.0)
        assertTrue(monthly.last().label.contains("ديسمبر"))

        val yearly = buildIncomeExpenseGroups(entries, "yearly")
        assertEquals(listOf("2027", "2026"), yearly.map { it.key })
        assertEquals(500.0, yearly.last().net, 0.0)
    }

    @Test
    fun csvStartsWithGroupedSummaryThenDetails() {
        val state = IncomeExpenseReportUiState(
            groupBy = "monthly",
            entries = entries,
            incomeTotal = 1500.0,
            expenseTotal = 500.0,
            salaryTotal = 300.0,
            net = 1000.0
        )
        val csv = buildIncomeExpenseCsv(state)
        assertTrue(csv.startsWith("\uFEFFملخص مجمع شهري"))
        assertTrue(csv.contains("\"2026-12\",1000,500,300,500,3"))
        assertTrue(csv.indexOf("ملخص مجمع") < csv.indexOf("القيود التفصيلية"))
        assertTrue(csv.contains("\"دخل\",\"2026-12-26\""))
    }
}
