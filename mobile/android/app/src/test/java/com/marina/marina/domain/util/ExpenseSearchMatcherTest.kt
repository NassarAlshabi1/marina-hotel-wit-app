package com.marina.marina.domain.util

import com.marina.marina.domain.model.Expense
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ExpenseSearchMatcherTest {
    private val expense = Expense(
        expenseType = "صيانة",
        description = "أحمد صيانة كهرباء خصم 50%",
        amount = 15000.0,
        date = "2026-09-25 15:00:00",
        hotelDayKey = "2026-09-25"
    )

    @Test
    fun `arabic variants and multi word`() {
        assertTrue(ExpenseSearchMatcher.matches(expense, "احمد كهرباء"))
        assertFalse(ExpenseSearchMatcher.matches(expense, "احمد وقود"))
    }

    @Test
    fun `amount arabic digits and literal percent`() {
        assertTrue(ExpenseSearchMatcher.matches(expense, "١٥٠٠٠"))
        assertTrue(ExpenseSearchMatcher.matches(expense, "50%"))
        assertFalse(ExpenseSearchMatcher.matches(expense, "9000"))
    }
}
