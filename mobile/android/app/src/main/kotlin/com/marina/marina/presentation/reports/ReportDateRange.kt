package com.marina.marina.presentation.reports

import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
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

    /**
     * عبور حدّ 14:01 والشاشة مفتوحة: إن كان هذا النطاق هو
     * الافتراضي/السريع (يوم/أسبوع/شهر/سنة) ليوم [previousHotelDayKey]
     * يُعاد النطاق نفسه محسوباً ليوم [newHotelDayKey] فتُعاد
     * المعاينة/الجلب باليوم الجديد. النطاق اليدوي المخصص لا
     * يطابق أي سريع فيُعاد null ولا يُمسّ أبداً.
     */
    fun followHotelDayCrossing(
        previousHotelDayKey: String,
        newHotelDayKey: String
    ): ReportDateRange? {
        if (previousHotelDayKey == newHotelDayKey) return null
        val previousInstant =
            HotelTimeEngine.parseDate("$previousHotelDayKey 14:01:00")
                ?: return null
        val newInstant =
            HotelTimeEngine.parseDate("$newHotelDayKey 14:01:00")
                ?: return null
        for (type in listOf("hotelDay", "week", "month", "year")) {
            if (this == quick(type, previousInstant)) {
                return quick(type, newInstant)
            }
        }
        return null
    }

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
        fun defaultHotelDay(
            nowMillis: Long = System.currentTimeMillis()
        ): ReportDateRange = ReportDateRange(
            HotelTimeEngine.hotelDayStart(nowMillis),
            HotelTimeEngine.hotelDayEnd(nowMillis) - 1
        )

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
                else -> defaultHotelDay(nowMillis)
            }
        }
    }
}

/**
 * متابعة عبور 14:01 لتقرير مفتوح: النطاق الافتراضي/السريع يتبع
 * اليوم الجديد ويُعاد جلبه عبر [applyRange]، واليدوي لا يُمسّ.
 * غياب الساعة (اختبارات تبني الـViewModel يدوياً) يعني لا متابعة.
 */
fun HotelDayClock?.followReportRange(
    scope: CoroutineScope,
    currentRange: () -> ReportDateRange,
    applyRange: (ReportDateRange) -> Unit
) {
    val clock = this ?: return
    var lastHotelDayKey = clock.hotelDayKey.value
    clock.hotelDayKey.onEach { key ->
        if (key == lastHotelDayKey) return@onEach
        val previous = lastHotelDayKey
        lastHotelDayKey = key
        currentRange().followHotelDayCrossing(previous, key)
            ?.let(applyRange)
    }.launchIn(scope)
}
