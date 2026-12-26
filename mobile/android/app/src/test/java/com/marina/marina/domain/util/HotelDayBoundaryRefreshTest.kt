package com.marina.marina.domain.util

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * إصلاح عبور حدّ 14:01 مع بقاء الشاشة مفتوحة: حدود `hotelDayKey` عند
 * 14:00:59/14:01:00، وحساب المدة حتى الحدّ التالي، وسلوك الحالة
 * التفاعلية (نبضة حية عبر الحدّ + قراءة فورية عند «الاستئناف») كما
 * تستهلكها `GuestsViewModel.refreshHotelDay` وقسم التسوية.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class HotelDayBoundaryRefreshTest {

    private fun millis(day: Int, hour: Int, minute: Int, second: Int = 0, ms: Int = 0): Long =
        HotelTimeEngine.atHotelTime(2026, 9, day, hour, minute, second, ms)

    // ---------------------------------------------------------------------
    // حدود المفتاح نفسه
    // ---------------------------------------------------------------------

    @Test
    fun `hotel day key at 140059 is previous day and at 140100 is current day`() {
        assertEquals("2026-09-17", HotelTimeEngine.hotelDayKey(millis(18, 14, 0, 59)))
        assertEquals("2026-09-18", HotelTimeEngine.hotelDayKey(millis(18, 14, 1, 0)))
        assertEquals("2026-09-17", HotelTimeEngine.hotelDayKey(millis(18, 14, 0, 59, 999)))
        assertEquals("2026-09-18", HotelTimeEngine.hotelDayKey(millis(18, 14, 1, 0, 1)))
    }

    // ---------------------------------------------------------------------
    // المدة حتى الحدّ التالي
    // ---------------------------------------------------------------------

    @Test
    fun `millis until next boundary at 140059 is one second`() {
        assertEquals(1_000L, HotelTimeEngine.millisUntilNextHotelDayBoundary(millis(18, 14, 0, 59)))
        assertEquals(1L, HotelTimeEngine.millisUntilNextHotelDayBoundary(millis(18, 14, 0, 59, 999)))
    }

    @Test
    fun `millis until next boundary at 140100 is a full day to tomorrow boundary`() {
        assertEquals(
            24L * 60 * 60 * 1000,
            HotelTimeEngine.millisUntilNextHotelDayBoundary(millis(18, 14, 1, 0))
        )
        assertEquals(
            millis(19, 14, 1) - millis(18, 14, 1),
            HotelTimeEngine.millisUntilNextHotelDayBoundary(millis(18, 14, 1, 0))
        )
    }

    @Test
    fun `millis until next boundary before boundary counts to today 1401`() {
        assertEquals(
            60_000L,
            HotelTimeEngine.millisUntilNextHotelDayBoundary(millis(18, 14, 0, 0))
        )
        assertEquals(
            millis(18, 14, 1) - millis(18, 0, 0),
            HotelTimeEngine.millisUntilNextHotelDayBoundary(millis(18, 0, 0))
        )
    }

    @Test
    fun `millis until next boundary is always positive and lands on 1401`() {
        val probes = listOf(
            millis(18, 0, 0), millis(18, 13, 59, 59), millis(18, 14, 0, 59),
            millis(18, 14, 1, 0), millis(18, 23, 59, 59), millis(19, 2, 30)
        )
        for (now in probes) {
            val wait = HotelTimeEngine.millisUntilNextHotelDayBoundary(now)
            assertTrue("wait must be > 0 for $now", wait > 0)
            assertEquals(millis(18, 14, 1) % (24L * 60 * 60 * 1000),
                (now + wait) % (24L * 60 * 60 * 1000))
        }
    }

    // ---------------------------------------------------------------------
    // الحالة التفاعلية: بقاء المستمع حياً أثناء عبور الحدّ
    // ---------------------------------------------------------------------

    @Test
    fun `reactive day stays on previous day then flips at 1401 while listener lives`() = runTest {
        var now = millis(18, 14, 0, 30)
        val ticker = HotelDayTicker { now }
        val received = mutableListOf<String>()
        val job = launch {
            ticker.ticks().collect { received += it.hotelDayKey }
        }
        runCurrent()
        assertTrue(received.isEmpty())

        // عبور الحدّ أثناء حياة المستمع: نبضة حيّة واحدة بالمفتاح الجديد.
        now = millis(18, 14, 1, 0)
        advanceTimeBy(30_000L)
        runCurrent()
        assertEquals(listOf("2026-09-18"), received)
        job.cancel()
    }

    // ---------------------------------------------------------------------
    // الاستئناف بعد الخلفية: قراءة الساعة الآن (منطق refreshHotelDay)
    // ---------------------------------------------------------------------

    @Test
    fun `resume reread after background crossing picks new day without any tick`() {
        // الشاشة فُتحت قبل الحدّ وحُفظ المفتاح القديم؛ التطبيق نام عبر
        // 14:01 في الخلفية ثم عاد — refreshHotelDay يقرأ الساعة الآن.
        val openedAt = millis(18, 13, 0)
        var currentKey = HotelTimeEngine.hotelDayKey(openedAt)
        assertEquals("2026-09-17", currentKey)

        val resumedAt = millis(18, 15, 30)
        val reread = HotelTimeEngine.hotelDayKey(resumedAt)
        if (reread != currentKey) currentKey = reread
        assertEquals("2026-09-18", currentKey)

        // استئناف ثانٍ في اليوم نفسه: لا تغير (لا إعادة تركيب عبثية).
        val again = HotelTimeEngine.hotelDayKey(millis(18, 20, 0))
        assertEquals(currentKey, again)
    }

    @Test
    fun `first emitted key after opening past boundary is current day`() = runTest {
        var now = millis(18, 14, 0, 59)
        val ticker = HotelDayTicker { now }
        // قبل الحدّ بدقيقة: لا انبعاث فوري، والمفتاح الحالي هو السابق.
        assertEquals("2026-09-17", HotelTimeEngine.hotelDayKey(now))
        // الاشتراك قبل الحدّ ثم التقدم ثانية واحدة: أول انبعاث هو
        // نبضة الحدّ الحية بالمفتاح الجديد — بجمع محدود حتى لا
        // يعلّق الاختبار إن لم تصل النبضة.
        val received = mutableListOf<String>()
        val job = launch { ticker.ticks().collect { received += it.hotelDayKey } }
        runCurrent()
        assertTrue(received.isEmpty())
        now = millis(18, 14, 1, 0)
        advanceTimeBy(1_000L)
        runCurrent()
        assertEquals(listOf("2026-09-18"), received)
        job.cancel()
    }
}
