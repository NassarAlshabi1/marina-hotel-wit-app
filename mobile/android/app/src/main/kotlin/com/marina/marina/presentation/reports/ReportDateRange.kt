package com.marina.marina.presentation.reports

import com.marina.marina.domain.util.HotelTimeEngine
import java.util.Calendar

/**
 * Shared report date-range filter — 1:1 port of the Flutter
 * `widgets/report_date_filter.dart`:
 * - Presets: اليوم الفندقي / الأسبوع / الشهر / السنة
 * - Custom pickers where "من" snaps to 14:01 and "إلى" snaps to 14:00:59
 * - The Dart "+1 second" rule: `fromHotelDay = hotelDayKey(from + 1s)`
 *   (without it the preset range resolves to the previous day).
 */
data class ReportDateRange(val from: Long, val to: Long) {
    /** Dart +1s rule (payments/expenses/income/salary screens). */
    val fromHotelDayKey: String get() = HotelTimeEngine.hotelDayKey(from + 1000L)

    /** `toHotelDay = hotelDayKey(to)` — 14:00:59.999 stays on the same day. */
    val toHotelDayKey: String get() = HotelTimeEngine.hotelDayKey(to)

    val isCurrentHotelDay: Boolean
        get() = fromHotelDayKey == HotelTimeEngine.currentHotelDayKey()

    val label: String
        get() {
            // اليوم الفندقي E ينتهي 14:00 من اليوم التقويمي التالي.
            val endDate = runCatching {
                java.time.LocalDate.parse(toHotelDayKey).plusDays(1).toString()
            }.getOrDefault(toHotelDayKey)
            return "النطاق: ${fromHotelDayKey} 14:01 - $endDate 14:00"
        }

    companion object {
        /** Default on every report screen = the current hotel day. */
        fun defaultHotelDay(): ReportDateRange {
            val now = System.currentTimeMillis()
            return ReportDateRange(HotelTimeEngine.hotelDayStart(now), HotelTimeEngine.hotelDayEnd(now) - 1)
        }

        /**
         * Dart `computeQuickFilterRange` (l.51-129) — كل تواريخ الأساس تُشتق
         * بتوقيت الفندق `Asia/Aden` (لا المنطقة الزمنية للجهاز)، والأسبوع
         * يبدأ بالاثنين (Dart `weekday - 1` حيث الاثنين = 1).
        */
        fun quick(type: String, nowMillis: Long = System.currentTimeMillis()): ReportDateRange {
            val hotelZone = java.util.TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID)
            // The selected period follows the active hotel-day date. Before
            // 14:01, a calendar date is still part of the previous hotel day.
            val currentHotelDayStart = HotelTimeEngine.hotelDayStart(nowMillis)
            return when (type) {
                "week" -> {
                    val weekStart = Calendar.getInstance(hotelZone, java.util.Locale.US).apply {
                        timeInMillis = currentHotelDayStart
                        // Kotlin: الأحد=1..السبت=7 → الاثنين=0..الأحد=6.
                        val daysSinceMonday = (get(Calendar.DAY_OF_WEEK) + 5) % 7
                        add(Calendar.DAY_OF_YEAR, -daysSinceMonday)
                        set(Calendar.HOUR_OF_DAY, HotelTimeEngine.BOUNDARY_HOUR)
                        set(Calendar.MINUTE, HotelTimeEngine.BOUNDARY_MINUTE)
                        set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0)
                    }
                    val hotelTodayEnd = HotelTimeEngine.hotelDayEnd(nowMillis) - 1
                    ReportDateRange(weekStart.timeInMillis, hotelTodayEnd)
                }
                "month" -> {
                    val monthStart = Calendar.getInstance(hotelZone, java.util.Locale.US).apply {
                        timeInMillis = currentHotelDayStart
                        set(Calendar.DAY_OF_MONTH, 1)
                        set(Calendar.HOUR_OF_DAY, HotelTimeEngine.BOUNDARY_HOUR)
                        set(Calendar.MINUTE, HotelTimeEngine.BOUNDARY_MINUTE)
                        set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0)
                    }
                    ReportDateRange(monthStart.timeInMillis, HotelTimeEngine.hotelDayEnd(nowMillis) - 1)
                }
                "year" -> {
                    val yearStart = Calendar.getInstance(hotelZone, java.util.Locale.US).apply {
                        timeInMillis = currentHotelDayStart
                        set(Calendar.MONTH, Calendar.JANUARY)
                        set(Calendar.DAY_OF_MONTH, 1)
                        set(Calendar.HOUR_OF_DAY, HotelTimeEngine.BOUNDARY_HOUR)
                        set(Calendar.MINUTE, HotelTimeEngine.BOUNDARY_MINUTE)
                        set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0)
                    }
                    ReportDateRange(yearStart.timeInMillis, HotelTimeEngine.hotelDayEnd(nowMillis) - 1)
                }
                else -> defaultHotelDay()
            }
        }
    }
}
