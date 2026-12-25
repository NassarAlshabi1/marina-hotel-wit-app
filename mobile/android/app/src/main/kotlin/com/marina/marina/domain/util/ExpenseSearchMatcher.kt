package com.marina.marina.domain.util

import com.marina.marina.domain.model.Expense
import kotlin.math.abs

/** بحث المصروفات: كلمات متعددة (AND) بتطبيع عربي، ويشمل المبلغ والتاريخ. */
object ExpenseSearchMatcher {
    fun matches(expense: Expense, query: String?): Boolean = matchesFields(
        description = expense.description,
        type = expense.expenseType,
        amount = expense.amount,
        date = expense.date,
        hotelDayKey = expense.hotelDayKey.orEmpty(),
        query = query
    )

    /**
     * نفس عقد [matches] لصفوف ليست [Expense] كاملة — كصفوف تقرير
     * المصروفات التي تضم سحوبات رواتب مولّدة واسم الموظف المعروض.
     * [extraText] نص معروض إضافي يدخل البحث (اسم الموظف مثلاً).
     */
    fun matchesFields(
        description: String,
        type: String,
        amount: Double,
        date: String,
        hotelDayKey: String,
        extraText: String = "",
        query: String?
    ): Boolean {
        val tokens = ArabicQuery.tokenizeQuery(query.orEmpty(), maxWords = 8)
        if (tokens.isEmpty()) return true
        val text = ArabicQuery.normalizeArabicForSearch(
            listOf(description, type, extraText).joinToString(" ")
        )
        val dates = listOf(date, hotelDayKey)
            .joinToString(" ") { CurrencyFormatter.normalizeDigits(it) }
        return tokens.all { token ->
            val parsedAmount = ArabicQuery.tryParseAmount(token)
            text.contains(token) ||
                dates.contains(CurrencyFormatter.normalizeDigits(token)) ||
                (parsedAmount != null && abs(amount - parsedAmount) < 0.5)
        }
    }
}
