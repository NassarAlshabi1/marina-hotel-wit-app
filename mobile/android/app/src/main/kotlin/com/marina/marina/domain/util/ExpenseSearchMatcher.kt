package com.marina.marina.domain.util

import com.marina.marina.domain.model.Expense
import kotlin.math.abs

/** بحث المصروفات: كلمات متعددة (AND) بتطبيع عربي، ويشمل المبلغ والتاريخ. */
object ExpenseSearchMatcher {
    fun matches(expense: Expense, query: String?): Boolean {
        val tokens = ArabicQuery.tokenizeQuery(query.orEmpty(), maxWords = 8)
        if (tokens.isEmpty()) return true
        val text = ArabicQuery.normalizeArabicForSearch(
            listOf(expense.description, expense.expenseType).joinToString(" ")
        )
        val dates = listOf(expense.date, expense.hotelDayKey.orEmpty())
            .joinToString(" ") { CurrencyFormatter.normalizeDigits(it) }
        return tokens.all { token ->
            val amount = ArabicQuery.tryParseAmount(token)
            text.contains(token) ||
                dates.contains(CurrencyFormatter.normalizeDigits(token)) ||
                (amount != null && abs(expense.amount - amount) < 0.5)
        }
    }
}
