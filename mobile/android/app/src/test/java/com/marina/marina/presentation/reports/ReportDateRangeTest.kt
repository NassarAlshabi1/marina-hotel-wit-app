package com.marina.marina.presentation.reports

import com.marina.marina.domain.util.HotelTimeEngine
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone
import org.junit.Assert.assertEquals
import org.junit.Test

class ReportDateRangeTest {
    @Test
    fun startKeepsLegacyOneSecondAdjustmentAndEndStaysInclusive() {
        val range = ReportDateRange(time(4, 14, 0, 59), time(5, 14, 0, 59))
        assertEquals("2026-10-04", range.fromHotelDayKey)
        assertEquals("2026-10-04", range.toHotelDayKey)
        assertEquals("النطاق: 2026-10-04 14:01 - 2026-10-05 14:00", range.label)
    }

    @Test
    fun endAtCutoffBelongsToNextHotelDay() {
        val range = ReportDateRange(time(4, 14, 1, 0), time(5, 14, 1, 0))
        assertEquals("2026-10-04", range.fromHotelDayKey)
        assertEquals("2026-10-05", range.toHotelDayKey)
    }

    @Test
    fun quickWeekUsesHotelDayOnBothSidesOfCutoff() {
        // Monday 14:00:59 still belongs to Sunday, but 14:01 starts Monday.
        val before = ReportDateRange.quick("week", time(5, 14, 0, 59))
        val after = ReportDateRange.quick("week", time(5, 14, 1, 0))
        assertEquals("2026-09-28", before.fromHotelDayKey)
        assertEquals("2026-10-04", before.toHotelDayKey)
        assertEquals("2026-10-05", after.fromHotelDayKey)
        assertEquals("2026-10-05", after.toHotelDayKey)
    }

    @Test
    fun quickMonthAndYearFollowTheActiveHotelDateAtBoundary() {
        val before = time(1, 14, 0, 59)
        val after = time(1, 14, 1, 0)
        assertEquals("2026-09-01", ReportDateRange.quick("month", before).fromHotelDayKey)
        assertEquals("2026-10-01", ReportDateRange.quick("month", after).fromHotelDayKey)

        val yearBefore = ReportDateRange.quick("year", HotelTimeEngine.atHotelTime(2026, Calendar.JANUARY + 1, 1, 14, 0, 59))
        val yearAfter = ReportDateRange.quick("year", HotelTimeEngine.atHotelTime(2026, Calendar.JANUARY + 1, 1, 14, 1, 0))
        assertEquals("2025-01-01", yearBefore.fromHotelDayKey)
        assertEquals("2026-01-01", yearAfter.fromHotelDayKey)
    }

    private fun time(day: Int, hour: Int, minute: Int, second: Int): Long = Calendar.getInstance(
        TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID), Locale.US
    ).apply {
        clear()
        set(2026, Calendar.OCTOBER, day, hour, minute, second)
    }.timeInMillis
}
