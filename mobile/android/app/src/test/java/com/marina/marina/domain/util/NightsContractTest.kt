package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import java.time.LocalDate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * عقد الليالي الجذري: أيام فجوة إلغاء مستبعدة من النموذج نفسه،
 * وعدّ مصنّف (مستقبلي/معكوس/فوق سقف) لا صفر يخفي السبب، وختم
 * إنشاء مباشر — بسيناريو أرقام القبول نفسه.
 */
class NightsContractTest {

    private fun night(
        day: String,
        sequence: Int,
        origin: String = "local",
        deletedAt: Long? = null
    ) = BookingNight(
        hotelDayKey = day,
        nightStart = "${day}T14:01:00",
        nightEnd = "${day}T23:59:00",
        nightlyRate = 100.0,
        sequence = sequence,
        baseRate = 100.0,
        finalRate = if (origin == BookingNight.CANCELLED_GAP_ORIGIN) 0.0 else 100.0,
        localUuid = "night-$day",
        origin = origin,
        deletedAt = deletedAt
    )

    /** دخول Jan1 سعر 100، إلغاء Jan3، إعادة تفعيل Jan6. */
    private fun gapLedger() = listOf(
        night("2026-01-01", 1),
        night("2026-01-02", 2),
        night("2026-01-03", 3),
        night(
            "2026-01-04", 0,
            origin = BookingNight.CANCELLED_GAP_ORIGIN, deletedAt = 456L
        ),
        night(
            "2026-01-05", 0,
            origin = BookingNight.CANCELLED_GAP_ORIGIN, deletedAt = 456L
        ),
        night("2026-01-06", 6)
    )

    private fun gapBooking() = Booking(
        roomNumber = "101",
        checkinDate = "2026-01-01T14:01:00",
        checkoutDate = "2026-01-10T14:01:00",
        status = "محجوزة",
        expectedNights = 9,
        calculatedNights = 4,
        localUuid = "gap-b1"
    )

    @Test
    fun cancelledGapDueIs400Not600InPaymentEngine() {
        val jan6 = HotelTimeEngine.atHotelTime(2026, 1, 6, 15, 0)
        val summary = BookingFinancials.calculate(
            gapBooking(), roomRate = 100.0, payments = emptyList(),
            nights = gapLedger(), nowMillis = jan6
        )
        assertEquals(400.0, summary.totalAmount, 0.0)
        assertEquals(4, summary.actualNights)
        assertEquals(4, summary.nightsCount)
        assertEquals(
            setOf("2026-01-04", "2026-01-05"), summary.excludedHotelDays
        )
        // التسوية على أيام التفكيك المفوترة وحدها تعطي الرقم نفسه.
        val settled = GuestSettlementEngine.settle(
            nights = listOf(
                "2026-01-01", "2026-01-02", "2026-01-03", "2026-01-06"
            ).map {
                GuestSettlementEngine.NightInput(
                    LocalDate.parse(it), "101", 100L
                )
            },
            adjustments = emptyList(),
            legacy = GuestSettlementEngine.LegacyDiscount(),
            paid = 0L,
            futureBaseRate = 100L,
            futureStartDay = LocalDate.parse("2026-01-07")
        )
        assertEquals(400L, settled.totalDue)
        // عدّ الشاشة المفوتر لا التقويمي.
        assertEquals(
            4,
            BookingFinancials.billableNightCount(
                HotelTimeEngine.atHotelTime(2026, 1, 1, 14, 1),
                jan6,
                gapLedger()
            )
        )
    }

    @Test
    fun nightCountClassifiesFutureReversedAndOverCap() {
        val jan1 = HotelTimeEngine.atHotelTime(2026, 1, 1, 15, 0)
        val jan6 = HotelTimeEngine.atHotelTime(2026, 1, 6, 15, 0)
        assertEquals(
            HotelTimeEngine.NightCountResult.Valid(6),
            HotelTimeEngine.nightCount(jan1, jan6)
        )
        assertEquals(
            HotelTimeEngine.NightCountResult.Reversed,
            HotelTimeEngine.nightCount(jan6, jan1)
        )
        // وصول مستقبلي بلا نهاية صريحة: الآن قبل الوصول.
        val future = System.currentTimeMillis() + 86_400_000L
        assertEquals(
            HotelTimeEngine.NightCountResult.FutureCheckin,
            HotelTimeEngine.nightCount(future, null)
        )
        // إقامة 2026-01-01 عند 2027-01-02: 367 خاماً فوق السقف.
        val overCap = HotelTimeEngine.nightCount(
            HotelTimeEngine.atHotelTime(2026, 1, 1, 14, 1),
            HotelTimeEngine.atHotelTime(2027, 1, 2, 15, 0)
        )
        assertTrue(overCap is HotelTimeEngine.NightCountResult.OverCap)
        assertEquals(
            367L,
            (overCap as HotelTimeEngine.NightCountResult.OverCap).rawNights
        )
    }

    @Test
    fun overCapFreezesOnStoredLedger36600() {
        val first = LocalDate.parse("2026-01-01")
        val ledger = (0 until 366).map { index ->
            night(first.plusDays(index.toLong()).toString(), index + 1)
        }
        val summary = BookingFinancials.calculate(
            gapBooking().copy(checkoutDate = null),
            roomRate = 100.0,
            payments = emptyList(),
            nights = ledger,
            nowMillis = HotelTimeEngine.atHotelTime(2027, 1, 2, 15, 0)
        )
        assertTrue(
            summary.nightCountResult is
                HotelTimeEngine.NightCountResult.OverCap
        )
        assertEquals(36_600.0, summary.totalAmount, 0.0)
        assertEquals(366, summary.actualNights)
    }

    @Test
    fun directCreationCompletedOrCancelledIsStamped() {
        val now = HotelTimeEngine.atHotelTime(2026, 1, 6, 15, 0)
        val completed = BookingCreationStamp.stampDirectCreation(
            gapBooking().copy(
                status = "مكتمل",
                checkoutDate = "2026-01-03T12:00:00",
                actualCheckout = null
            ),
            now
        )
        // إقامة تاريخية تنتهي عند مغادرتها المخططة لا لحظة الإدخال.
        assertEquals("2026-01-03T12:00:00", completed.actualCheckout)

        val cancelled = BookingCreationStamp.stampDirectCreation(
            gapBooking().copy(
                status = "ملغي",
                checkoutDate = "2026-01-10T14:01:00",
                actualCheckout = null
            ),
            now
        )
        assertEquals(
            HotelTimeEngine.formatIso(now), cancelled.actualCheckout
        )

        val active = BookingCreationStamp.stampDirectCreation(
            gapBooking(), now
        )
        assertEquals(null, active.actualCheckout)
    }
}
