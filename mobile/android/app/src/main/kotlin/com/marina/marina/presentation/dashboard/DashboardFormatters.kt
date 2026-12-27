package com.marina.marina.presentation.dashboard

import com.marina.marina.domain.util.CurrencyFormatter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Dashboard formatting utilities — kept free of Compose references so plain
 * JVM unit tests can verify them (same strings the Dart screen produced via
 * `NumberFormat('#,##0', 'en_US')` and `DateFormat('HH:mm')`).
 */
internal object DashboardFormatters {

    /**
     * Thousands-separated whole-riyal currency, no decimals ever.
     * Delegates to [CurrencyFormatter] so the Dashboard truncates a
     * fractional riyal toward zero like every other financial screen
     * instead of rounding it up (owner rule: no decimal fractions).
     */
    fun currency(amount: Double): String = CurrencyFormatter.formatAmount(amount)

    /** "HH:mm" — the Dart `DateFormat('HH:mm')` shift-start label. */
    fun hourMinute(epochMillis: Long): String =
        SimpleDateFormat("HH:mm", Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }.format(Date(epochMillis))
}
