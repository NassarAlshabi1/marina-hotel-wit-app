package com.marina.marina.presentation.information

import com.marina.marina.domain.util.HotelTimeEngine
import java.util.TimeZone
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * القيمة الافتراضية لـ«تاريخ الدخول» في محرر سجل معلومات جديد هي **اليوم
 * الفندقي** (حدّ 14:01 Asia/Aden) لا اليوم التقويمي — بند P1 رقم 2 في
 * «تقرير-تشخيص-اليوم-الفندقي.md».
 *
 * قبل الإصلاح كان المحرر يكتب `SimpleDateFormat("yyyy-MM-dd").format(Date())`
 * بتوقيت عدن، فتسجيل نزيل الساعة 01:00 يخرج بتاريخ اليوم التقويمي الجديد
 * بينما ليلته وقيوده تخص اليوم الفندقي السابق في كل الشاشات الأخرى.
 */
class InformationEntryDateDefaultTest {

    private val savedDefaultZone = TimeZone.getDefault()

    @After
    fun restoreDefaultTimeZone() {
        TimeZone.setDefault(savedDefaultZone)
    }

    private fun aden(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int = 0): Long =
        HotelTimeEngine.atHotelTime(year, month, day, hour, minute, second)

    @Test
    fun oneAmBelongsToPreviousHotelDay() {
        // 2026-12-28 01:00 عدن → اليوم الفندقي 2026-12-27، لا 28 التقويمي.
        assertEquals("2026-12-27", InformationViewModel.defaultEntryDate(aden(2026, 12, 28, 1, 0)))
    }

    @Test
    fun lastMillisecondBeforeBoundaryIsStillPreviousHotelDay() {
        val justBeforeBoundary = aden(2026, 12, 28, 14, 1) - 1L
        assertEquals("2026-12-27", InformationViewModel.defaultEntryDate(justBeforeBoundary))
    }

    @Test
    fun boundaryInstantStartsNewHotelDay() {
        assertEquals("2026-12-28", InformationViewModel.defaultEntryDate(aden(2026, 12, 28, 14, 1)))
        assertEquals("2026-12-28", InformationViewModel.defaultEntryDate(aden(2026, 12, 28, 23, 59, 59)))
    }

    @Test
    fun crossesMonthAndYearEdgesLikeTheEngine() {
        // 2027-01-01 02:30 عدن آخر ساعات اليوم الفندقي 2026-12-31.
        assertEquals("2026-12-31", InformationViewModel.defaultEntryDate(aden(2027, 1, 1, 2, 30)))
        assertEquals("2026-12-30", InformationViewModel.defaultEntryDate(aden(2026, 12, 31, 2, 30)))
        val samples = listOf(
            aden(2026, 12, 31, 2, 30), aden(2027, 1, 1, 2, 30),
            aden(2027, 1, 1, 14, 1), aden(2026, 3, 1, 13, 0), aden(2026, 3, 1, 14, 1)
        )
        samples.forEach { now ->
            assertEquals("الافتراضي = مفتاح المحرك لنفس اللحظة",
                HotelTimeEngine.hotelDayKey(now), InformationViewModel.defaultEntryDate(now))
        }
    }

    @Test
    fun independentOfDeviceTimeZoneAndAlwaysAsciiKey() {
        listOf("America/Los_Angeles", "Asia/Tokyo", "UTC", "Pacific/Kiritimati").forEach { zone ->
            TimeZone.setDefault(TimeZone.getTimeZone(zone))
            val key = InformationViewModel.defaultEntryDate(aden(2026, 12, 28, 1, 0))
            assertTrue("[$zone] مفتاح بأسكول لا أرقام عربية: $key",
                Regex("^\\d{4}-\\d{2}-\\d{2}$").matches(key))
            assertEquals("[$zone]", "2026-12-27", key)
        }
    }
}
