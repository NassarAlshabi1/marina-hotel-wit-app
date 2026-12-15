package com.marina.marina.domain.util

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * HotelDayTicker — حدّ 14:01 بتوقيت الفندق (Asia/Aden): جدولة الحدّ
 * التالي، والنبضة الفائتة لأول مستمع فقط خلال ساعة بعد الحدّ.
 * الساعة مزيفة قابلة للضبط؛ `delay` يعمل بزمن الاختبار الافتراضي.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class HotelDayTickerTest {

    private fun millis(day: Int, hour: Int, minute: Int, second: Int = 0): Long =
        HotelTimeEngine.atHotelTime(2026, 9, day, hour, minute, second)

    // ---------------------------------------------------------------------
    // جدولة الحدّ التالي
    // ---------------------------------------------------------------------

    @Test
    fun `next boundary before 1401 is today 1401`() {
        assertEquals(millis(18, 14, 1), HotelDayTicker.nextBoundary(millis(18, 14, 0, 59)))
        assertEquals(millis(18, 14, 1), HotelDayTicker.nextBoundary(millis(18, 0, 0)))
    }

    @Test
    fun `next boundary at or after 1401 is tomorrow 1401`() {
        assertEquals(millis(19, 14, 1), HotelDayTicker.nextBoundary(millis(18, 14, 1)))
        assertEquals(millis(19, 14, 1), HotelDayTicker.nextBoundary(millis(18, 23, 59, 59)))
    }

    // ---------------------------------------------------------------------
    // النبضة الفائتة: أول مستمع فقط، خلال ساعة بعد الحدّ
    // ---------------------------------------------------------------------

    @Test
    fun `missed tick within one hour after boundary goes to first listener only`() {
        val ticker = HotelDayTicker { millis(18, 14, 30) }
        val tick = ticker.missedTick(millis(18, 14, 30))
        assertNotNull(tick)
        assertEquals(millis(18, 14, 1), tick!!.boundaryMillis)
        assertEquals("2026-09-18", tick.hotelDayKey)
        assertTrue(tick.missed)
        // مستمع ثانٍ في النافذة نفسها: لا تعويض.
        assertNull(ticker.missedTick(millis(18, 14, 31)))
    }

    @Test
    fun `missed tick at exactly one hour after boundary still delivered`() {
        val ticker = HotelDayTicker { millis(18, 15, 1) }
        assertNotNull(ticker.missedTick(millis(18, 15, 1)))
    }

    @Test
    fun `no missed tick more than one hour after boundary`() {
        val ticker = HotelDayTicker { millis(18, 15, 1, 1) }
        assertNull(ticker.missedTick(millis(18, 15, 1, 1)))
        assertNull(ticker.missedTick(millis(18, 20, 0)))
    }

    @Test
    fun `no missed tick before boundary or exactly at it`() {
        val ticker = HotelDayTicker { millis(18, 14, 0, 59) }
        assertNull(ticker.missedTick(millis(18, 14, 0, 59)))
        assertNull(ticker.missedTick(millis(18, 14, 1)))
    }

    @Test
    fun `missed tick is per boundary - next day boundary can miss again`() {
        val ticker = HotelDayTicker { millis(18, 14, 30) }
        assertNotNull(ticker.missedTick(millis(18, 14, 30)))
        assertNull(ticker.missedTick(millis(18, 14, 45)))
        val nextDay = ticker.missedTick(millis(19, 14, 10))
        assertNotNull(nextDay)
        assertEquals("2026-09-19", nextDay!!.hotelDayKey)
    }

    // ---------------------------------------------------------------------
    // البثّ الحيّ عبر Flow
    // ---------------------------------------------------------------------

    @Test
    fun `flow emits missed tick immediately to first collector within window`() = runTest {
        var now = millis(18, 14, 30)
        val ticker = HotelDayTicker { now }
        val tick = ticker.ticks().first()
        assertTrue(tick.missed)
        assertEquals(millis(18, 14, 1), tick.boundaryMillis)
        now = millis(18, 14, 31)
        // جامع ثانٍ: لا تعويض، ينتظر الحدّ التالي (لا إصدار فوري).
        val received = mutableListOf<HotelDayTick>()
        val job = launch { ticker.ticks().collect { received += it } }
        runCurrent()
        assertTrue(received.isEmpty())
        job.cancel()
    }

    @Test
    fun `flow emits live tick at boundary then schedules next`() = runTest {
        var now = millis(18, 13, 59)
        val ticker = HotelDayTicker { now }
        val received = mutableListOf<HotelDayTick>()
        val job = launch { ticker.ticks().collect { received += it } }
        runCurrent()
        assertTrue(received.isEmpty())

        // بلوغ الحدّ: الساعة المزيفة تتقدم مع زمن الاختبار الافتراضي.
        now = millis(18, 14, 1)
        advanceTimeBy(2 * 60 * 1000L)
        runCurrent()
        assertEquals(1, received.size)
        assertFalse(received[0].missed)
        assertEquals(millis(18, 14, 1), received[0].boundaryMillis)
        assertEquals("2026-09-18", received[0].hotelDayKey)

        // الحدّ التالي مجدول لليوم التالي 14:01 — لا نبضة قبلها.
        now = millis(19, 14, 0, 59)
        advanceTimeBy(24L * 60 * 60 * 1000)
        runCurrent()
        assertEquals(1, received.size)
        now = millis(19, 14, 1)
        advanceTimeBy(60 * 1000L)
        runCurrent()
        assertEquals(2, received.size)
        assertEquals("2026-09-19", received[1].hotelDayKey)
        job.cancel()
    }

    @Test
    fun `live tick marks boundary delivered so late joiner gets no missed tick`() = runTest {
        var now = millis(18, 14, 0)
        val ticker = HotelDayTicker { now }
        val received = mutableListOf<HotelDayTick>()
        val job = launch { ticker.ticks().collect { received += it } }
        runCurrent()
        now = millis(18, 14, 1)
        advanceTimeBy(60 * 1000L)
        runCurrent()
        assertEquals(1, received.size)
        // منضمّ بعد 10 دقائق من الحدّ: الحدّ سُلّم حياً فلا تعويض له.
        assertNull(ticker.missedTick(millis(18, 14, 11)))
        job.cancel()
    }
}
