package com.marina.marina.domain.util

import java.text.DecimalFormat
import java.text.DecimalFormatSymbols
import java.util.Locale

/**
 * Currency rules ported 1:1 from the Flutter app's
 * `lib/utils/currency_formatter.dart` (Yemeni Rial, integer-only money).
 *
 * Contract:
 * - Format `#,##0` with `en_US` grouping — **no decimals ever**.
 * - Truncation, not rounding: a positive amount floors, a negative amount
 *   ceils ("never add to a guest's bill via rounding").
 * - Parsing accepts Arabic-Indic / Persian digits and Arabic thousands
 *   separators, then truncates any fraction (`1000.5 -> 1000`).
 * - Owner rule (2026-12-18): no decimal fractions anywhere in financial
 *   screens, reports or PDFs — money, percentages, ratios and averages
 *   alike. Percentages/ratios are whole numbers too (see [formatPercent]
 *   and [formatRatio]); averages go through [formatAmount], which
 *   truncates the fractional riyal.
 */
object CurrencyFormatter {

    private val format: DecimalFormat = DecimalFormat("#,##0", DecimalFormatSymbols(Locale.US)).apply {
        isDecimalSeparatorAlwaysShown = false
    }

    /**
     * Formats an amount with thousands commas, truncating toward zero.
     * Non-finite values render as `0` — never `NaN`/`∞` on a financial
     * screen. Synchronized: [DecimalFormat] is not thread-safe and this
     * formatter is shared app-wide.
     */
    fun formatAmount(amount: Double): String =
        if (amount.isNaN() || amount.isInfinite()) "0"
        else synchronized(format) {
            // ‎-0.4 يقصّ إلى ‎-0.0 فيعرض DecimalFormat ‏"-0" — الصفر بلا إشارة.
            val truncated = truncate(amount)
            format.format(if (truncated == 0.0) 0.0 else truncated)
        }

    /**
     * Whole-number percentage with no decimal fraction: `12.6 -> "13%"`,
     * `-0.4 -> "0%"` (never `-0%`). Display statistics round to the
     * nearest whole percent; money itself still truncates via
     * [formatAmount] so a bill is never rounded up.
     */
    fun formatPercent(percent: Double): String = "${wholeRounded(percent)}%"

    /** [part] as a whole-number percentage of [whole]; `0%` when [whole] <= 0. */
    fun formatPercentOf(part: Double, whole: Double): String =
        if (whole > 0) formatPercent(part / whole * 100) else "0%"

    /**
     * Whole-number ratio (e.g. debt coverage): `1.75 -> "2"`, callers add
     * any suffix such as `x`. No decimal fraction, never `-0`.
     */
    fun formatRatio(ratio: Double): String = wholeRounded(ratio)

    /** Rounds half-up to a whole number as text; `-0` and non-finite become `0`. */
    private fun wholeRounded(value: Double): String {
        if (value.isNaN() || value.isInfinite()) return "0"
        val text = String.format(Locale.US, "%.0f", value)
        return if (text == "-0") "0" else text
    }

    /**
     * Truncates toward zero (Dart contract: floor for >= 0, ceil for < 0) so
     * rounding can never increase a guest's bill.
     */
    fun truncate(amount: Double): Double = if (amount >= 0) kotlin.math.floor(amount) else kotlin.math.ceil(amount)

    private val arabicDigits = mapOf(
        '٠' to '0', '١' to '1', '٢' to '2', '٣' to '3', '٤' to '4',
        '٥' to '5', '٦' to '6', '٧' to '7', '٨' to '8', '٩' to '9',
        '۰' to '0', '۱' to '1', '۲' to '2', '۳' to '3', '۴' to '4',
        '۵' to '5', '۶' to '6', '۷' to '7', '۸' to '8', '۹' to '9'
    )

    /**
     * Maps Arabic-Indic (٠-٩) and Persian (۰-۹) digits to ASCII, leaving
     * every other character untouched. Phone/ID normalizers use this so an
     * Arabic-typed number is converted, never kept as-is or dropped.
     */
    fun normalizeDigits(raw: String): String {
        val sb = StringBuilder(raw.length)
        for (ch in raw) sb.append(arabicDigits[ch] ?: ch)
        return sb.toString()
    }

    /**
     * Sanitizes a money/quantity field while typing: Arabic/Persian digits
     * become ASCII (٥٠٠٠ -> "5000", visible to the user) and anything that
     * is not a digit is dropped. With [allowDecimal] a single decimal point
     * (`.` or `٫`) is kept so fraction validation can reject it explicitly
     * instead of silently truncating.
     */
    fun normalizeAmountInput(raw: String, allowDecimal: Boolean = false): String {
        val sb = StringBuilder(raw.length)
        var dotSeen = false
        for (ch in raw) {
            val mapped = arabicDigits[ch]
            when {
                mapped != null -> sb.append(mapped)
                ch in '0'..'9' -> sb.append(ch)
                allowDecimal && (ch == '.' || ch == '٫') && !dotSeen -> {
                    sb.append('.')
                    dotSeen = true
                }
                else -> Unit
            }
        }
        return sb.toString()
    }

    // Strict amount shape after digit/separator normalization: optional
    // leading minus, plain digits or correctly grouped thousands
    // (1,500 / 12,500,000), optional fraction with digits on both sides.
    // Anything else — letters, currency labels, inner spaces, "1.2.3",
    // "12,34", "5-", "--5", ".5", "5." — is malformed and rejected, never
    // salvaged into a different number (audit items 6/21).
    private val amountPattern = Regex("""-?(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]+)?""")

    /** Exact (untruncated) strict parse; `null` when malformed/empty. */
    private fun parseExact(raw: String): Double? {
        val normalized = normalizeDigits(raw.trim())
            .replace('٫', '.')
            .replace('٬', ',')
            .replace('،', ',')
            .replace('−', '-')
        if (!amountPattern.matches(normalized)) return null
        // Whole riyals must stay exact in a Double: cap the integer part
        // well below 2^53 instead of accepting a silently rounded fortune.
        val integerDigits = normalized.substringBefore('.').count { it in '0'..'9' }
        if (integerDigits > 15) return null
        val value = normalized.replace(",", "").toDoubleOrNull() ?: return null
        if (value.isNaN() || value.isInfinite()) return null
        return value
    }

    /**
     * Parses a user-typed amount: Arabic digits and Arabic thousands
     * separators are accepted, any fraction truncates (whole riyals).
     * Returns `null` when the text is empty or malformed — callers must
     * reject with a message, never substitute `0.0` silently.
     */
    fun parseAmount(raw: String): Double? = parseExact(raw)?.let { truncate(it) }

    /**
     * Like [parseAmount] but a non-zero fraction is malformed (`100.5`
     * rejected, `100.0` accepted) — for fields where truncating a typed
     * fraction would silently change the money (e.g. discount).
     */
    fun parseWholeAmount(raw: String): Double? {
        val value = parseExact(raw) ?: return null
        return if (value == truncate(value)) value else null
    }

    /**
     * Strict whole-number parse for quantities/counts: Arabic digits
     * accepted, optional leading minus, digits only (no separators, no
     * fraction), `null` on malformed or out-of-Int-range input.
     */
    fun parseWholeInt(raw: String): Int? {
        val normalized = normalizeDigits(raw.trim()).replace('−', '-')
        if (!Regex("""-?[0-9]+""").matches(normalized)) return null
        return normalized.toIntOrNull()
    }
}
