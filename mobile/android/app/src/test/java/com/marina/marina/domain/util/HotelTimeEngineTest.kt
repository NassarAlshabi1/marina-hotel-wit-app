package com.marina.marina.domain.util

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.TimeZone

/**
 * HotelTimeEngine unit tests — the financial day-boundary contract
 * (14:01 hotel day) ported from the Flutter `hotel_time_engine_test.dart`
 * expectations.
 */
class HotelTimeEngineTest {

    private fun millis(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int = 0): Long =
        // Built in the hotel zone so the suite never depends on the test JVM zone.
        HotelTimeEngine.atHotelTime(year, month, day, hour, minute, second)

    // -------------------------------------------------------------------------
    // Hotel day key resolution
    // -------------------------------------------------------------------------

    @Test
    fun `before 1401 belongs to previous hotel day`() {
        // 2026-09-18 14:00:59 → hotel day 2026-09-17
        val key = HotelTimeEngine.hotelDayKey(millis(2026, 9, 18, 14, 0, 59))
        assertEquals("2026-09-17", key)
    }

    @Test
    fun `exactly 1401 starts the current hotel day`() {
        val key = HotelTimeEngine.hotelDayKey(millis(2026, 9, 18, 14, 1, 0))
        assertEquals("2026-09-18", key)
    }

    @Test
    fun `after 1401 belongs to current hotel day`() {
        val key = HotelTimeEngine.hotelDayKey(millis(2026, 9, 18, 23, 30, 0))
        assertEquals("2026-09-18", key)
    }

    @Test
    fun `early morning belongs to previous calendar day`() {
        // 2026-09-18 01:00 → hotel day 2026-09-17
        val key = HotelTimeEngine.hotelDayKey(millis(2026, 9, 18, 1, 0, 0))
        assertEquals("2026-09-17", key)
    }

    @Test
    fun `noon belongs to previous calendar day`() {
        val key = HotelTimeEngine.hotelDayKey(millis(2026, 9, 18, 12, 0, 0))
        assertEquals("2026-09-17", key)
    }

    // -------------------------------------------------------------------------
    // Cutoff helper
    // -------------------------------------------------------------------------

    @Test
    fun `cutoff boundaries`() {
        assertFalse(HotelTimeEngine.isAfterCutoff(millis(2026, 9, 18, 13, 59, 59)))
        assertTrue(HotelTimeEngine.isAfterCutoff(millis(2026, 9, 18, 14, 1, 0)))
        assertTrue(HotelTimeEngine.isAfterCutoff(millis(2026, 9, 18, 15, 0, 0)))
        assertFalse(HotelTimeEngine.isAfterCutoff(millis(2026, 9, 18, 0, 0, 0)))
    }

    // -------------------------------------------------------------------------
    // Day count / pricing
    // -------------------------------------------------------------------------

    @Test
    fun `one night when checkout next day before 1401`() {
        // Check-in 2026-09-01 14:01 → Check-out 2026-09-02 14:00 = 1 day
        val days = HotelTimeEngine.calculateDays(
            millis(2026, 9, 1, 14, 1, 0),
            millis(2026, 9, 2, 14, 0, 0)
        )
        assertEquals(1, days)
    }

    @Test
    fun `two nights when checkout at or after 1401`() {
        // Check-in 2026-09-01 14:01 → Check-out 2026-09-02 14:01 = 2 days
        val days = HotelTimeEngine.calculateDays(
            millis(2026, 9, 1, 14, 1, 0),
            millis(2026, 9, 2, 14, 1, 0)
        )
        assertEquals(2, days)
    }

    @Test
    fun `same calendar dates count as at least one day`() {
        // Check-in 01:00 → Check-out 10:00 same date (before the 14:01 cutoff):
        // calendar diff 0 → minimum 1 day, no cutoff surcharge = 1 day.
        val days = HotelTimeEngine.calculateDays(
            millis(2026, 9, 1, 1, 0, 0),
            millis(2026, 9, 1, 10, 0, 0)
        )
        assertEquals(1, days)
    }

    @Test
    fun `same-day checkout after cutoff bills one day`() {
        // Dart parity: calculateDays delegates to Time.nightsWithCutoff
        // (hotel_time_engine.dart:274-276) — same hotel day = 1 night,
        // no calendar-diff + cutoff surcharge.
        val days = HotelTimeEngine.calculateDays(
            millis(2026, 9, 1, 15, 0, 0),
            millis(2026, 9, 1, 20, 0, 0)
        )
        assertEquals(1, days)
        assertEquals(
            HotelTimeEngine.nightsWithCutoff(millis(2026, 9, 1, 1, 0, 0), millis(2026, 9, 2, 14, 1, 0)),
            HotelTimeEngine.calculateDays(millis(2026, 9, 1, 1, 0, 0), millis(2026, 9, 2, 14, 1, 0))
        )
    }

    @Test
    fun `calculation moment returns captured instant unchanged`() {
        val captured = millis(2026, 9, 18, 14, 1, 0)
        assertEquals(captured, HotelTimeEngine.calculationMoment(captured))
    }

    @Test
    fun `hotel day range ends at 1400 59 999 inclusive`() {
        // Dart getHotelDayRange: 14:00:59 belongs to the day that started
        // yesterday 14:01 and ends today 14:00:59.999.
        val (start, end) = HotelTimeEngine.hotelDayRange(millis(2026, 9, 18, 14, 0, 59))
        assertEquals(millis(2026, 9, 17, 14, 1, 0), start)
        assertEquals(millis(2026, 9, 18, 14, 1, 0) - 1L, end)
        val (start2, end2) = HotelTimeEngine.hotelDayRange(millis(2026, 9, 18, 14, 1, 0))
        assertEquals(millis(2026, 9, 18, 14, 1, 0), start2)
        assertEquals(millis(2026, 9, 19, 14, 1, 0) - 1L, end2)
    }

    @Test
    fun `total amount multiplies days by nightly price`() {
        val total = HotelTimeEngine.calculateTotalAmount(
            pricePerNight = 250.0,
            checkIn = millis(2026, 9, 1, 14, 1, 0),
            checkOut = millis(2026, 9, 3, 14, 0, 0)
        )
        assertEquals(500.0, total, 0.001)
    }

    @Test
    fun `discount subtracted and clamped to zero`() {
        val total = HotelTimeEngine.calculateTotalAmount(
            pricePerNight = 200.0,
            checkIn = millis(2026, 9, 1, 14, 1, 0),
            checkOut = millis(2026, 9, 2, 14, 0, 0),
            discount = 300.0
        )
        assertEquals(0.0, total, 0.001)
    }

    // -------------------------------------------------------------------------
    // Interval helpers
    // -------------------------------------------------------------------------

    @Test
    fun `hotel day start and end bracket the day`() {
        val ref = millis(2026, 9, 18, 20, 0, 0)
        val start = HotelTimeEngine.hotelDayStart(ref)
        val end = HotelTimeEngine.hotelDayEnd(ref)

        assertEquals(HotelTimeEngine.atHotelTime(2026, 9, 18, 14, 1), start)
        assertEquals(86_400_000L, end - start)
    }

    // -------------------------------------------------------------------------
    // Parsing
    // -------------------------------------------------------------------------

    @Test
    fun `parses iso and display formats`() {
        assertTrue(HotelTimeEngine.parseDate("2026-09-18T20:15:00") != null)
        assertTrue(HotelTimeEngine.parseDate("2026-09-18 20:15") != null)
        assertTrue(HotelTimeEngine.parseDate("18/09/2026 20:15") != null)
        assertNull(HotelTimeEngine.parseDate(null))
        assertNull(HotelTimeEngine.parseDate(""))
    }

    // -------------------------------------------------------------------------
    // Hotel timezone pinning (parity with Flutter HotelTimezone)
    // -------------------------------------------------------------------------

    @Test
    fun `hotel day key ignores the device timezone`() {
        val previous = TimeZone.getDefault()
        try {
            val instant = HotelTimeEngine.atHotelTime(2026, 5, 19, 14, 0, 59)
            for (zone in listOf("UTC", "America/Los_Angeles", "Pacific/Kiritimati")) {
                TimeZone.setDefault(TimeZone.getTimeZone(zone))
                assertEquals("zone $zone", "2026-05-18", HotelTimeEngine.hotelDayKey(instant))
            }
        } finally {
            TimeZone.setDefault(previous)
        }
    }

    @Test
    fun `date without time keeps its own hotel day`() {
        assertEquals("2026-05-19", HotelTimeEngine.computeHotelDayKey("2026-05-19"))
        assertEquals("2026-05-19", HotelTimeEngine.computeHotelDayKey("2026-05-19 22:00:00"))
        assertEquals("2026-05-18", HotelTimeEngine.computeHotelDayKey("2026-05-19 08:00:00"))
        assertNull(HotelTimeEngine.computeHotelDayKey("nope"))
    }

    @Test
    fun `explicit offset is an instant not wall clock`() {
        val utc = HotelTimeEngine.parseHotelDateTime("2026-05-19T10:00:00Z")
        val offset = HotelTimeEngine.parseHotelDateTime("2026-05-19T13:00:00+03:00")
        assertEquals(HotelTimeEngine.atHotelTime(2026, 5, 19, 13, 0), utc)
        assertEquals(utc, offset)
    }

    @Test
    fun `stored payment hotel day key wins over the timestamp`() {
        assertEquals(
            "2026-05-01",
            HotelTimeEngine.resolvePaymentHotelDayKey("2026-05-01", "2026-05-19 08:00:00"),
        )
        assertEquals(
            "2026-05-19",
            HotelTimeEngine.resolvePaymentHotelDayKey(null, "2026-05-19"),
        )
        assertNull(HotelTimeEngine.resolvePaymentHotelDayKey(null, ""))
    }

    @Test
    fun `calendar candidate bounds shift across month and year in hotel zone`() {
        assertEquals("2026-11-01", HotelTimeEngine.shiftCalendarDateKey("2026-10-30", 2))
        assertEquals("2027-01-01", HotelTimeEngine.shiftCalendarDateKey("2026-12-30", 2))
        assertNull(HotelTimeEngine.shiftCalendarDateKey(null, 2))
    }

    // -------------------------------------------------------------------------
    // Expense hotelDayKey (parity with Flutter HotelDayKeyFixService)
    // -------------------------------------------------------------------------

    @Test
    fun `expense hotelDayKey derived from expense date not current time`() {
        // A past expense date (before 14:01) belongs to the previous hotel day.
        val pastBeforeCutoff = "2026-05-19 10:00:00"
        assertEquals("2026-05-18", HotelTimeEngine.computeHotelDayKey(pastBeforeCutoff))
        // A past expense date (after 14:01) belongs to that hotel day.
        val pastAfterCutoff = "2026-05-19 22:00:00"
        assertEquals("2026-05-19", HotelTimeEngine.computeHotelDayKey(pastAfterCutoff))
        // Date-only (no time) keeps its own hotel day.
        assertEquals("2026-05-19", HotelTimeEngine.computeHotelDayKey("2026-05-19"))
        // Future date works the same way.
        val future = "2026-12-25 08:00:00"
        assertEquals("2026-12-24", HotelTimeEngine.computeHotelDayKey(future))
    }

    @Test
    fun `salary withdrawal hotel day stored key wins and legacy derives by 1401`() {
        // سحب 2026-12-25 01:00 بلا مفتاح = يوم فندقي 2026-12-24،
        // والمفتاح المخزّن يغلب، والفارغ كالغائب، والثواني تُرفع لميلي.
        val earlyMorning = HotelTimeEngine.atHotelTime(2026, 12, 25, 1, 0)
        assertEquals(
            "2026-12-24",
            HotelTimeEngine.resolveWithdrawalHotelDayKey(null, earlyMorning)
        )
        assertEquals(
            "2026-12-24",
            HotelTimeEngine.resolveWithdrawalHotelDayKey("  ", earlyMorning / 1000)
        )
        assertEquals(
            "2026-12-20",
            HotelTimeEngine.resolveWithdrawalHotelDayKey("2026-12-20", earlyMorning)
        )
        assertNull(HotelTimeEngine.resolveWithdrawalHotelDayKey(null, 0L))
    }

    // -------------------------------------------------------------------------
    // حدود الليالي: مستقبلي/معكوس/سقف/كبيسة/مفتوحة
    // -------------------------------------------------------------------------

    @Test
    fun `checkout boundary seconds decide the extra night`() {
        val checkin = millis(2026, 9, 1, 14, 1, 0)
        // 14:00:59 نهاية اليوم الفندقي: ليلة واحدة.
        assertEquals(1, HotelTimeEngine.nightsWithCutoff(
            checkin, millis(2026, 9, 2, 14, 0, 59)))
        // 14:01:00 بداية يوم جديد: ليلتان. 14:02 كذلك.
        assertEquals(2, HotelTimeEngine.nightsWithCutoff(
            checkin, millis(2026, 9, 2, 14, 1, 0)))
        assertEquals(2, HotelTimeEngine.nightsWithCutoff(
            checkin, millis(2026, 9, 2, 14, 2, 0)))
        assertEquals("2026-09-02",
            HotelTimeEngine.hotelDayKey(millis(2026, 9, 2, 14, 2, 0)))
    }

    @Test
    fun `arrival day itself is one night once arrived`() {
        // وصول بعد الحد وخروج مساء اليوم نفسه: ليلة يوم الوصول.
        assertEquals(1, HotelTimeEngine.nightsWithCutoff(
            millis(2026, 9, 1, 15, 0, 0), millis(2026, 9, 1, 20, 0, 0)))
        // وصول صباحي قبل الحد ينتمي لليوم الفندقي السابق: ليلة واحدة
        // إن خرج قبل حد اليوم نفسه.
        assertEquals(1, HotelTimeEngine.nightsWithCutoff(
            millis(2026, 9, 1, 10, 0, 0), millis(2026, 9, 1, 12, 0, 0)))
        // النهاية عند لحظة الوصول نفسها وصولٌ تمّ: ليلة.
        val arrival = millis(2026, 9, 1, 14, 1, 0)
        assertEquals(1, HotelTimeEngine.nightsWithCutoff(arrival, arrival))
    }

    @Test
    fun `future arrival has no entitlement until it arrives`() {
        val now = millis(2026, 9, 5, 15, 0, 0)
        // الآن قبل الوصول: لا ليلة، مفتوحة كانت أم بخروج مخطط لاحق
        // محسوباً إلى الآن.
        assertEquals(0, HotelTimeEngine.nightsWithCutoff(
            millis(2026, 9, 6, 14, 1, 0), now))
        assertEquals(0, HotelTimeEngine.calculateDays(
            millis(2026, 9, 10, 15, 0, 0), now))
        // مفتوحة بلا خروج: وصول بعد يوم من الآن الحقيقي صفر أيضاً.
        assertEquals(0, HotelTimeEngine.nightsWithCutoff(
            System.currentTimeMillis() + 86_400_000L))
        assertEquals(0.0, HotelTimeEngine.calculateTotalAmount(
            10_000.0, millis(2026, 9, 6, 14, 1, 0), now), 0.0)
    }

    @Test
    fun `reversed range is explicit zero not a minimum night`() {
        assertEquals(0, HotelTimeEngine.nightsWithCutoff(
            millis(2026, 9, 2, 15, 0, 0), millis(2026, 9, 1, 10, 0, 0)))
        // خروج قبل دخول صباحي ولو بعد بداية يومه الفندقي: صفر.
        assertEquals(0, HotelTimeEngine.nightsWithCutoff(
            millis(2026, 9, 2, 1, 0, 0), millis(2026, 9, 1, 20, 0, 0)))
    }

    @Test
    fun `open ended stay accrues to now`() {
        // بلا خروج: الليالي حتى الآن. وصول قبل يومين فندقيين من
        // بداية اليوم الجاري + ساعة = 3 ليالٍ (يوم الوصول والجاري
        // وما بينهما) ما لم يعبر التشغيل حد 14:01 في أثنائه.
        val dayStart = HotelTimeEngine.hotelDayStart(
            System.currentTimeMillis())
        val checkin = dayStart - 2 * 86_400_000L + 3_600_000L
        val nights = HotelTimeEngine.nightsWithCutoff(checkin)
        if (HotelTimeEngine.hotelDayStart(
                System.currentTimeMillis()) == dayStart) {
            assertEquals(3, nights)
        }
        // خصم مفتوح النهاية (بلا تاريخ بداية) على كل ليالي النطاق.
        assertEquals(3, HotelTimeEngine.countNightsWithDiscount(
            millis(2026, 9, 1, 14, 1, 0), millis(2026, 9, 4, 14, 0, 59),
            null))
        // بداية خصم بتاريخ بلا وقت: يومها الفندقي نفسه (14:01).
        assertEquals(1, HotelTimeEngine.countNightsWithDiscount(
            millis(2026, 9, 1, 14, 1, 0), millis(2026, 9, 4, 14, 0, 59),
            "2026-09-03"))
    }

    @Test
    fun `leap day 2028 counts as a real hotel day`() {
        val checkin = millis(2028, 2, 28, 14, 1, 0)
        assertEquals(1, HotelTimeEngine.nightsWithCutoff(
            checkin, millis(2028, 2, 29, 14, 0, 59)))
        assertEquals(2, HotelTimeEngine.nightsWithCutoff(
            checkin, millis(2028, 2, 29, 14, 1, 0)))
        assertEquals(2, HotelTimeEngine.nightsWithCutoff(
            checkin, millis(2028, 3, 1, 14, 0, 59)))
        assertEquals("2028-02-29",
            HotelTimeEngine.computeHotelDayKey("2028-02-29"))
        // 29 فبراير في سنة غير كبيسة تاريخ فاسد يُرفض.
        assertNull(HotelTimeEngine.parseDate("2026-02-29"))
        assertNull(HotelTimeEngine.computeHotelDayKey("2026-02-29"))
    }

    @Test
    fun `night cap rejects year typo instead of billing centuries`() {
        // وصول بسنة 1027 بدل 2027: صفر صريح لا مئات آلاف الليالي،
        // ولا قصّ صامت عند السقف يبدو مستحقاً.
        assertEquals(0, HotelTimeEngine.nightsWithCutoff(
            millis(1027, 1, 1, 14, 1, 0), millis(2026, 1, 1, 14, 1, 0)))
        // السقف نفسه مسموح: 366 ليلة، و367 مرفوضة.
        val checkin = millis(2028, 1, 1, 14, 1, 0)
        assertEquals(HotelTimeEngine.MAX_NIGHTS,
            HotelTimeEngine.nightsWithCutoff(
                checkin, checkin + 365L * 86_400_000L))
        assertEquals(0, HotelTimeEngine.nightsWithCutoff(
            checkin, checkin + 366L * 86_400_000L))
    }

    @Test
    fun `date without time has one semantics everywhere`() {
        val pinned = HotelTimeEngine.atHotelTime(2026, 5, 19, 14, 1)
        assertEquals(pinned, HotelTimeEngine.parseDate("2026-05-19"))
        assertEquals(pinned, HotelTimeEngine.parseHotelDateTime("2026-05-19"))
        assertEquals(pinned, HotelTimeEngine.parseDate("19/05/2026"))
        // يومه الفندقي نفسه من كل طريق، لا السابق بمنتصف الليل.
        assertEquals("2026-05-19",
            HotelTimeEngine.hotelDayKey(HotelTimeEngine.parseDate("2026-05-19")!!))
        assertEquals("2026-05-19",
            HotelTimeEngine.computeHotelDayKey("2026-05-19"))
    }

    @Test
    fun `arabic digits are normalized in parsing`() {
        assertEquals(
            HotelTimeEngine.parseDate("2026-09-18 20:15"),
            HotelTimeEngine.parseDate("٢٠٢٦-٠٩-١٨ ٢٠:١٥"))
        assertEquals(
            HotelTimeEngine.parseDate("2026-05-19"),
            HotelTimeEngine.parseHotelDateTime("۲۰۲۶-۰۵-۱۹"))
        assertEquals("2026-05-19",
            HotelTimeEngine.computeHotelDayKey("٢٠٢٦-٠٥-١٩"))
        assertEquals("2026-05-19",
            HotelTimeEngine.resolvePaymentHotelDayKey("٢٠٢٦-٠٥-١٩", null))
    }

    @Test
    fun `corrupt time is rejected never read as midnight`() {
        assertNull(HotelTimeEngine.parseDate("2026-09-18 25:00"))
        assertNull(HotelTimeEngine.parseDate("2026-09-18T25:00:00"))
        assertNull(HotelTimeEngine.parseHotelDateTime("2026-09-18 25:00"))
        assertNull(HotelTimeEngine.parseDate("٢٠٢٦-٠٩-١٨ ٢٥:٠٠"))
        // ذيل فاسد بعد وقت صالح يُرفض أيضاً (استهلاك كامل).
        assertNull(HotelTimeEngine.parseDate("2026-09-18 20:15junk"))
        assertNull(HotelTimeEngine.parseDate("2026-13-01 10:00"))
    }

    @Test
    fun `hotel hour follows Asia Aden not device zone for late windows`() {
        // نوافذ التأخر 22:00/23:00 بساعة الفندق: جهاز بمنطقة أخرى
        // (UTC هنا، فارق 3 ساعات) لا يبدّل الساعة ولا ألوان الحالة.
        val original = TimeZone.getDefault()
        try {
            TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
            assertEquals(22, HotelTimeEngine.hotelHour(millis(2026, 12, 25, 22, 30)))
            assertEquals(23, HotelTimeEngine.hotelHour(millis(2026, 12, 25, 23, 0)))
            assertEquals(4, HotelTimeEngine.hotelHour(millis(2026, 12, 26, 4, 59)))
            assertEquals(9, HotelTimeEngine.hotelHour(millis(2026, 12, 25, 9, 0)))
            TimeZone.setDefault(TimeZone.getTimeZone("America/New_York"))
            assertEquals(22, HotelTimeEngine.hotelHour(millis(2026, 12, 25, 22, 30)))
        } finally {
            TimeZone.setDefault(original)
        }
    }
}
