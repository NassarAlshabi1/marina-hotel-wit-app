package com.marina.marina.domain.util

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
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
        assertNull(CurrencyFormatter.parseAmount("1000.99"))
        assertNull(CurrencyFormatter.parseAmount("١٠٠٠٫٩٩"))
    }

    @Test
    fun `arabic and persian digits parse as english never zero`() {
        // بند 6: راتب ٥٠٠٠ عربي يُحفظ 5000 لا صفراً صامتاً.
        assertEquals(5000.0, CurrencyFormatter.parseAmount("٥٠٠٠")!!, 0.0)
        assertEquals(5000.0, CurrencyFormatter.parseAmount("۵۰۰۰")!!, 0.0)
        assertEquals(1500.0, CurrencyFormatter.parseAmount("١٬٥٠٠")!!, 0.0)
        assertEquals(2500.0, CurrencyFormatter.parseAmount("٢,٥٠٠")!!, 0.0)
        assertEquals(-500.0, CurrencyFormatter.parseAmount("−٥٠٠")!!, 0.0)
    }

    @Test
    fun `malformed amounts are rejected not salvaged`() {
        // بند 21: المشوّه يُرفض (null) ولا يتحول رقماً آخر.
        for (bad in listOf(
            "", " ", "abc", "12a34", "100ريال", "1.2.3", "١٫٢٫٣", "12,34",
            "1,5000", ",500", "500,", "5-", "--5", "- 5", ".5", "5.", "-",
            ".", "1 000", "1_000", "+500", "9999999999999999"
        )) {
            assertNull("expected null for <$bad>", CurrencyFormatter.parseAmount(bad))
        }
    }

    @Test
    fun `whole amount rejects fraction but accepts zero fraction`() {
        assertEquals(100.0, CurrencyFormatter.parseWholeAmount("١٠٠")!!, 0.0)
        assertNull(CurrencyFormatter.parseWholeAmount("100.0"))
        assertNull(CurrencyFormatter.parseWholeAmount("100.5"))
        assertNull(CurrencyFormatter.parseWholeAmount("١٠٠٫٥"))
    }

    @Test
    fun `typing normalization converts arabic digits to english`() {
        assertEquals("5000", CurrencyFormatter.normalizeAmountInput("٥٠٠٠"))
        assertEquals("5000", CurrencyFormatter.normalizeAmountInput("۵۰۰۰"))
        assertEquals("1500", CurrencyFormatter.normalizeAmountInput("١٬٥٠٠"))
        assertEquals("100", CurrencyFormatter.normalizeAmountInput("100.5"))
        assertEquals("100", CurrencyFormatter.normalizeAmountInput("١٠٠٫٥"))
        assertEquals("967734587456", CurrencyFormatter.normalizeDigits("٩٦٧٧٣٤٥٨٧٤٥٦"))
        assertEquals("+967-734", CurrencyFormatter.normalizeDigits("+٩٦٧-٧٣٤"))
    }

    @Test
    fun `english digits forced at input in every numeric field kind`() {
        // Owner rule 2027-01-01: instant conversion, never displayed Arabic.
        assertEquals("1234", CurrencyFormatter.forceEnglishDigits("١٢٣٤"))
        assertEquals("1234", CurrencyFormatter.forceEnglishDigits("۱۲۳۴"))
        assertEquals("50000", CurrencyFormatter.normalizeAmountInput("٥٠٬٠٠٠"))
        assertEquals("+967734587456", CurrencyFormatter.normalizePhoneInput("+٩٦٧٧٣٤٥٨٧٤٥٦"))
        assertEquals("2027-01-01", CurrencyFormatter.normalizeDateInput("٢٠٢٧-٠١-٠١"))
        assertEquals("14:01", CurrencyFormatter.normalizeDateInput("١٤:٠١"))
        // Alphanumeric ID keeps its letters, digits become English.
        assertEquals("A1234567", CurrencyFormatter.normalizeIdInput("A١٢٣٤٥٦٧"))
        // Free Arabic text is untouched by the central mechanism.
        assertEquals("نزيل غرفة 101", CurrencyFormatter.forceEnglishDigits("نزيل غرفة ١٠١"))
        assertEquals("ملاحظة بلا أرقام", CurrencyFormatter.forceEnglishDigits("ملاحظة بلا أرقام"))
    }

    @Test
    fun `whole int accepts arabic digits and rejects malformed`() {
        assertEquals(42, CurrencyFormatter.parseWholeInt("٤٢"))
        assertEquals(-3, CurrencyFormatter.parseWholeInt("-٣"))
        assertNull(CurrencyFormatter.parseWholeInt("4.2"))
        assertNull(CurrencyFormatter.parseWholeInt("٤٫٢"))
        assertNull(CurrencyFormatter.parseWholeInt("1,000"))
        assertNull(CurrencyFormatter.parseWholeInt("9999999999"))
        assertNull(CurrencyFormatter.parseWholeInt(""))
    }
}
