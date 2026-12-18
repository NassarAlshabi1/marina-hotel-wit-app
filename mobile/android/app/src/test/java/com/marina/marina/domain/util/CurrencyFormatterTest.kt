package com.marina.marina.domain.util

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

/**
 * Owner rule (2026-12-18): no decimal fractions in any financial screen,
 * report or PDF — money, percentages, ratios and averages are whole
 * numbers. These tests pin the shared formatter every screen uses.
 */
class CurrencyFormatterTest {

    @Test
    fun `amounts never show a decimal fraction`() {
        assertEquals("1,000", CurrencyFormatter.formatAmount(1000.0))
        assertEquals("1,000", CurrencyFormatter.formatAmount(1000.99))
        assertEquals("999", CurrencyFormatter.formatAmount(999.5))
        assertEquals("-500", CurrencyFormatter.formatAmount(-500.9))
        assertEquals("0", CurrencyFormatter.formatAmount(0.4))
        assertEquals("0", CurrencyFormatter.formatAmount(-0.4))
        assertFalse(CurrencyFormatter.formatAmount(1234567.89).contains("."))
    }

    @Test
    fun `average truncates to whole riyals`() {
        // متوسط الراتب: 100,000 / 3 موظفين — لا كسر ريال في العرض.
        assertEquals("33,333", CurrencyFormatter.formatAmount(100_000.0 / 3))
    }

    @Test
    fun `non finite amounts render as zero`() {
        assertEquals("0", CurrencyFormatter.formatAmount(Double.NaN))
        assertEquals("0", CurrencyFormatter.formatAmount(Double.POSITIVE_INFINITY))
        assertEquals("0", CurrencyFormatter.formatAmount(Double.NEGATIVE_INFINITY))
    }

    @Test
    fun `percentages are whole numbers without decimals`() {
        assertEquals("13%", CurrencyFormatter.formatPercent(12.6))
        assertEquals("12%", CurrencyFormatter.formatPercent(12.4))
        assertEquals("100%", CurrencyFormatter.formatPercent(100.0))
        assertEquals("0%", CurrencyFormatter.formatPercent(0.0))
        assertEquals("0%", CurrencyFormatter.formatPercent(-0.4))
        assertEquals("-13%", CurrencyFormatter.formatPercent(-12.6))
        assertEquals("0%", CurrencyFormatter.formatPercent(Double.NaN))
        assertFalse(CurrencyFormatter.formatPercent(33.333).contains("."))
    }

    @Test
    fun `percent of part and whole is whole and safe on zero whole`() {
        assertEquals("33%", CurrencyFormatter.formatPercentOf(1.0, 3.0))
        assertEquals("100%", CurrencyFormatter.formatPercentOf(500.0, 500.0))
        assertEquals("0%", CurrencyFormatter.formatPercentOf(500.0, 0.0))
        assertEquals("0%", CurrencyFormatter.formatPercentOf(500.0, -10.0))
    }

    @Test
    fun `ratios are whole numbers without decimals`() {
        assertEquals("2", CurrencyFormatter.formatRatio(1.75))
        assertEquals("1", CurrencyFormatter.formatRatio(1.4))
        assertEquals("0", CurrencyFormatter.formatRatio(0.49))
        assertEquals("0", CurrencyFormatter.formatRatio(-0.4))
        assertEquals("0", CurrencyFormatter.formatRatio(Double.POSITIVE_INFINITY))
        assertFalse(CurrencyFormatter.formatRatio(2.99).contains("."))
    }

    @Test
    fun `parsing truncates any typed fraction`() {
        assertEquals(1000.0, CurrencyFormatter.parseAmount("1000.99")!!, 0.0)
        assertEquals(1000.0, CurrencyFormatter.parseAmount("١٠٠٠٫٩٩")!!, 0.0)
    }
}
