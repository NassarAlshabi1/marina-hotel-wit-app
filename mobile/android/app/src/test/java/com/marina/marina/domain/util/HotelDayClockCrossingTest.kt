package com.marina.marina.domain.util

import com.marina.marina.domain.model.AuthUser
import com.marina.marina.presentation.common.HotelDayCrossingState
import com.marina.marina.presentation.reports.ReportDateRange
import java.util.TimeZone
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * عبور اليوم الفندقي 14:01 Asia/Aden بساعة محقونة: مصدر تفاعلي
 * واحد لكل مستمع، حوار مفتوح، خلفية وعودة، مدير وغير مدير،
 * منطقة جهاز مختلفة، قفزة ساعة، سحب صلاحية أثناء حوار،
 * وجهازان على جانبي الحدّ.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class HotelDayClockCrossingTest {

    private fun millis(
        day: Int, hour: Int, minute: Int, second: Int = 0
    ): Long = HotelTimeEngine.atHotelTime(2026, 9, day, hour, minute, second)

    @Test
    fun `open listener crosses 140059 to 140100`() = runTest {
        var now = millis(18, 14, 0, 59)
        val clock = HotelDayClock({ now }, backgroundScope)
        assertEquals("2026-09-17", clock.hotelDayKey.value)
        val seen = mutableListOf<String>()
        val job = launch { clock.hotelDayKey.collect { seen += it } }
        runCurrent()
        now = millis(18, 14, 1, 0)
        advanceTimeBy(2_000)
        runCurrent()
        assertEquals(listOf("2026-09-17", "2026-09-18"), seen)
        job.cancel()
    }

    @Test
    fun `later listener after crossing immediately receives new day`() =
        runTest {
            var now = millis(18, 14, 0, 59)
            val clock = HotelDayClock({ now }, backgroundScope)
            now = millis(18, 14, 30)
            clock.refresh()
            // مستمع يبدأ بعد العبور: آخر قيمة فوراً، لا انتظار حدّ تالٍ.
            assertEquals("2026-09-18", clock.hotelDayKey.value)
        }

    @Test
    fun `background across boundary then resume refresh picks new day`() =
        runTest {
            var now = millis(18, 13, 0)
            val clock = HotelDayClock({ now }, backgroundScope)
            assertEquals("2026-09-17", clock.hotelDayKey.value)
            // العملية نائمة في الخلفية عبر الحدّ: لا حلقة تستيقظ،
            // وإعادة القراءة عند RESUMED وحدها تلتقط اليوم الجديد.
            now = millis(18, 16, 0)
            assertEquals("2026-09-18", clock.refresh())
        }

    @Test
    fun `open dialog blocks confirm until acknowledgement input kept`() {
        val crossing = HotelDayCrossingState("2026-09-17")
        assertFalse(crossing.needsAcknowledgement("2026-09-17"))
        assertTrue(crossing.needsAcknowledgement("2026-09-18"))
        crossing.acknowledge("2026-09-18")
        assertFalse(crossing.needsAcknowledgement("2026-09-18"))
        // عبور ثانٍ يعيد طلب الإقرار.
        assertTrue(crossing.needsAcknowledgement("2026-09-19"))
    }

    @Test
    fun `commit guard rejects stale preview without acknowledgement`() {
        try {
            HotelDayCommitGuard.requireFreshOrAcknowledged(
                "2026-09-17", "2026-09-18", crossingAcknowledged = false
            )
            fail("يجب رفض معاينة يوم سابق بلا إقرار")
        } catch (expected: IllegalStateException) {
            // متوقع
        }
        // بإقرار صريح بعد إعادة المعاينة يمرّ الحارس.
        HotelDayCommitGuard.requireFreshOrAcknowledged(
            "2026-09-17", "2026-09-18", crossingAcknowledged = true
        )
        HotelDayCommitGuard.requireFreshOrAcknowledged(
            "2026-09-18", "2026-09-18", crossingAcknowledged = false
        )
    }

    @Test
    fun `manager may acknowledge retroactive non manager may not`() {
        val manager = AuthUser(username = "m", userType = "manager")
        val supervisor = AuthUser(
            username = "s", userType = "supervisor",
            permissions = listOf("payments.discount")
        )
        assertTrue(manager.canRetroactivePriceCorrection)
        assertTrue(supervisor.canDiscountPayments)
        // المشرف لا يرث رجعية المدير ولو ملك صلاحية الخصم.
        assertFalse(supervisor.canRetroactivePriceCorrection)
        assertTrue(
            HotelDayCommitGuard.isRetroactive("2026-09-17", "2026-09-18")
        )
        assertFalse(
            HotelDayCommitGuard.isRetroactive("2026-09-18", "2026-09-18")
        )
    }

    @Test
    fun `different device timezone does not move hotel day`() {
        val original = TimeZone.getDefault()
        try {
            // منطقة جهاز بعيدة شرقاً وأخرى غرباً: اليوم بعدن ثابت.
            for (zoneId in listOf("Pacific/Kiritimati", "America/New_York")) {
                TimeZone.setDefault(TimeZone.getTimeZone(zoneId))
                assertEquals(
                    "2026-09-17",
                    HotelTimeEngine.hotelDayKey(millis(18, 14, 0, 59))
                )
                assertEquals(
                    "2026-09-18",
                    HotelTimeEngine.hotelDayKey(millis(18, 14, 1, 0))
                )
                // حساب أيام الحجز يحفظ وقت حائط عدن.
                val shifted = HotelTimeEngine.addHotelDays(
                    millis(18, 14, 1, 0), 1
                )
                assertEquals(millis(19, 14, 1, 0), shifted)
            }
        } finally {
            TimeZone.setDefault(original)
        }
    }

    @Test
    fun `clock jump forward beyond a day publishes actual day`() = runTest {
        var now = millis(18, 14, 0, 59)
        val clock = HotelDayClock({ now }, backgroundScope)
        now = millis(20, 15, 0)
        assertEquals("2026-09-20", clock.refresh())
    }

    @Test
    fun `clock jump backward never moves published day backward`() =
        runTest {
            var now = millis(18, 14, 1, 0)
            val clock = HotelDayClock({ now }, backgroundScope)
            assertEquals("2026-09-18", clock.hotelDayKey.value)
            // تصحيح ساعة للخلف داخل عمر العملية: لا رجوع صامت.
            now = millis(18, 13, 0)
            assertEquals("2026-09-18", clock.refresh())
            assertEquals("2026-09-18", clock.hotelDayKey.value)
        }

    @Test
    fun `permission revocation during dialog disables confirm`() {
        val session = MutableStateFlow<AuthUser?>(
            AuthUser(
                username = "e", userType = "employee",
                permissions = listOf("payments.discount")
            )
        )
        fun confirmEnabled(): Boolean =
            session.value?.canDiscountPayments == true
        assertTrue(confirmEnabled())
        // سحب الصلاحية والحوار مفتوح: الجلسة الحية تعطّل التأكيد.
        session.value = AuthUser(username = "e", userType = "employee")
        assertFalse(confirmEnabled())
    }

    @Test
    fun `two devices either side of boundary publish adjacent days`() =
        runTest {
            val before = HotelDayClock(
                { millis(18, 14, 0, 59) }, backgroundScope
            )
            val after = HotelDayClock(
                { millis(18, 14, 1, 0) }, backgroundScope
            )
            assertEquals("2026-09-17", before.hotelDayKey.value)
            assertEquals("2026-09-18", after.hotelDayKey.value)
            // معاينة الجهاز الأول لا تُنفّذ عند الثاني صامتاً.
            assertTrue(
                HotelDayCommitGuard.isStale(
                    before.hotelDayKey.value, after.hotelDayKey.value
                )
            )
        }

    @Test
    fun `default and quick report ranges follow manual range untouched`() {
        val previousInstant = millis(18, 14, 1)
        for (type in listOf("hotelDay", "week", "month", "year")) {
            val followed = ReportDateRange.quick(type, previousInstant)
                .followHotelDayCrossing("2026-09-18", "2026-09-19")
            assertEquals(
                ReportDateRange.quick(type, millis(19, 14, 1)), followed
            )
        }
        val manual = ReportDateRange(
            millis(10, 14, 1), millis(12, 14, 0, 59)
        )
        assertNull(
            manual.followHotelDayCrossing("2026-09-18", "2026-09-19")
        )
    }

    @Test
    fun `server drift published for warning implausible ignored`() = runTest {
        val now = millis(18, 14, 1)
        val clock = HotelDayClock({ now }, backgroundScope)
        clock.noteServerTimeSeconds((now - 10 * 60_000L) / 1000L)
        val drift = clock.clockDriftMillis.value
        assertTrue(drift != null && drift >= HotelDayClock.DRIFT_WARNING_MS)
        // الانحراف تنبيه فقط: اليوم المحلي لا يتبدّل.
        assertEquals("2026-09-18", clock.hotelDayKey.value)
        clock.noteServerTimeSeconds(0L)
        assertEquals(drift, clock.clockDriftMillis.value)
        clock.noteServerTimeSeconds(null)
        assertEquals(drift, clock.clockDriftMillis.value)
    }
}
