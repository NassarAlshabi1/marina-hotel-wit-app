package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.HotelDayLedger
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.repository.BookingNightsRepository
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.RoomsRepository
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * أول تغطية لـ[BookingPriceAdjustmentService] (تفاوض سعر الغرفة من شاشة
 * الدفع): حدود المبلغ، نافذة منع التكرار 10 ثوانٍ، سقف الزيادات المجمّعة
 * 5,000/ليلة، تطبيق الزيادة على دفتر قائم، وبناء الدفتر من الصفر عند غيابه.
 */
class BookingPriceAdjustmentServiceTest {

    private class FakeBookings(var booking: Booking?) : BookingsRepository {
        override fun getAll(): Flow<List<Booking>> = flowOf(listOfNotNull(booking))
        override suspend fun getById(id: Long): Booking? = booking?.takeIf { it.id == id }
        override suspend fun insert(booking: Booking): Long = booking.id
        override suspend fun update(booking: Booking) = Unit
        override suspend fun updateComputedFields(booking: Booking) = Unit
        override suspend fun checkout(id: Long, status: String, actualCheckout: String?) = Unit
        override suspend fun softDelete(id: Long) = Unit
        override suspend fun getActiveBookingForRoom(roomNumber: String): Booking? = booking
    }

    private class FakeRooms(var room: Room?) : RoomsRepository {
        override fun getAll(): Flow<List<Room>> = flowOf(listOfNotNull(room))
        override suspend fun getAllOnce(): List<Room> = listOfNotNull(room)
        override suspend fun insert(room: Room): Long = room.id
        override suspend fun update(room: Room) = Unit
        override suspend fun softDelete(id: Long) = Unit
        override suspend fun getByNumber(roomNumber: String): Room? =
            room?.takeIf { it.roomNumber == roomNumber }
        override suspend fun refreshAllRoomOccupancy(originIsServer: Boolean) = Unit
        override suspend fun updateStatus(id: Long, newStatus: String) = Unit
    }

    private class FakeNights : BookingNightsRepository {
        val adjustments = mutableListOf<BookingPriceAdjustment>()
        var nights: List<BookingNight> = emptyList()
        var replaceCalls = 0
        private var nextId = 100L

        override suspend fun getByBooking(bookingId: Long): List<BookingNight> = nights
        override suspend fun replaceNights(bookingId: Long, nights: List<BookingNight>) {
            replaceCalls++
            this.nights = nights
        }
        override suspend fun getActiveAdjustments(bookingUuid: String): List<BookingPriceAdjustment> =
            adjustments.filter { it.isActive && it.bookingLocalUuid == bookingUuid }
        override suspend fun upsertAdjustment(adjustment: BookingPriceAdjustment): Long {
            val stored = adjustment.copy(id = nextId++)
            adjustments += stored
            return stored.id
        }
        override suspend fun deactivateAdjustment(id: Long) = Unit
        override suspend fun updateAdjustmentAmount(localUuid: String, amount: Double) = 0L
        override suspend fun deactivateAdjustmentByUuid(localUuid: String, cancelledBy: String?) = 0L
        override suspend fun updateAdjustment(
            localUuid: String, amount: Double, effectiveHotelDay: String,
            endHotelDay: String?, adjustmentType: Int, adjustmentMode: String,
            reason: String?
        ) = 0L
        override suspend fun softDeleteAdjustmentsAndNightsForBooking(
            bookingId: Long, bookingUuid: String?
        ) = Unit
        override fun watchLedger(): Flow<List<HotelDayLedger>> = flowOf(emptyList())
        override suspend fun upsertLedger(entry: HotelDayLedger) = Unit
    }

    private fun booking(
        checkin: String = "2026-09-01 14:01",
        actualCheckout: String? = null,
        localUuid: String = "booking-uuid-1"
    ) = Booking(
        id = 7L, roomNumber = "101", checkinDate = checkin,
        actualCheckout = actualCheckout, localUuid = localUuid
    )

    private fun service(
        bookings: FakeBookings = FakeBookings(booking()),
        rooms: FakeRooms = FakeRooms(Room(roomNumber = "101", price = 5000.0)),
        nights: FakeNights = FakeNights()
    ) = Triple(BookingPriceAdjustmentService(bookings, rooms, nights), bookings, nights)

    private fun surcharge(
        amount: Double,
        appliedAt: Long,
        reason: String? = BookingPriceAdjustmentService.NEGOTIATED_RATE_REASON,
        type: Int = 1
    ) = BookingPriceAdjustment(
        id = 55L, bookingLocalUuid = "booking-uuid-1", bookingLocalId = 7L,
        bookingUuid = "booking-uuid-1", roomNumber = "101", amount = amount,
        effectiveHotelDay = "2026-09-01", isActive = true, reason = reason,
        adjustmentType = type, adjustmentMode = "per_night", appliedAt = appliedAt
    )

    @Test
    fun amountBoundsEnforcedBeforeAnyWrite() = runBlocking {
        val (service, _, nights) = service()
        for (bad in listOf(0, -100, 5001)) {
            val error = runCatching { service.applyNegotiatedRateIncrease(7L, bad, "مدير") }
                .exceptionOrNull()
            assertTrue("amount=$bad", error is IllegalArgumentException)
        }
        assertTrue(nights.adjustments.isEmpty())
        assertEquals(0, nights.replaceCalls)
    }

    @Test
    fun missingBookingOrBlankUuidRejected() = runBlocking {
        val (missingService, _, _) = service(bookings = FakeBookings(null))
        val missing = runCatching { missingService.applyNegotiatedRateIncrease(7L, 100, null) }
            .exceptionOrNull()
        assertTrue(missing is IllegalStateException)

        val (blankService, _, blankNights) = service(bookings = FakeBookings(booking(localUuid = "  ")))
        val blank = runCatching { blankService.applyNegotiatedRateIncrease(7L, 100, null) }
            .exceptionOrNull()
        assertTrue(blank is IllegalStateException)
        assertTrue(blankNights.adjustments.isEmpty())
    }

    @Test
    fun duplicateWithinTenSecondsReturnsExistingWithoutTouchingNights() = runBlocking {
        val nights = FakeNights()
        nights.adjustments += surcharge(amount = 500.0, appliedAt = System.currentTimeMillis())
        nights.nights = listOf(
            BookingNight(sequence = 1, hotelDayKey = "2026-09-01", nightlyRate = 5000.0,
                baseRate = 5000.0, finalRate = 5500.0)
        )
        val (service, _, _) = service(nights = nights)

        val result = service.applyNegotiatedRateIncrease(7L, 500, "مدير")

        assertEquals(55L, result.id)
        assertEquals(1, nights.adjustments.size)
        assertEquals(0, nights.replaceCalls)
        assertEquals(5500.0, nights.nights.single().finalRate, 0.001)
    }

    @Test
    fun duplicateWithinWindowWhenAppliedAtStoredInSeconds() = runBlocking {
        // تعديل وصل بالسحب: applied_at ثوانٍ (عقد #22) — مقارنة الميلي
        // الخام كانت تفشل فيُسجَّل التفاوض مرتين.
        val nights = FakeNights()
        nights.adjustments += surcharge(
            amount = 500.0, appliedAt = System.currentTimeMillis() / 1_000L
        )
        val (service, _, _) = service(nights = nights)

        val result = service.applyNegotiatedRateIncrease(7L, 500, "مدير")

        assertEquals(55L, result.id)
        assertEquals(1, nights.adjustments.size)
        assertEquals(0, nights.replaceCalls)
    }

    @Test
    fun duplicateAfterWindowAppliesAgain() = runBlocking {
        val nights = FakeNights()
        nights.adjustments += surcharge(
            amount = 500.0, appliedAt = System.currentTimeMillis() - 11_000L
        )
        nights.nights = listOf(
            BookingNight(sequence = 1, hotelDayKey = "2026-09-01", nightlyRate = 5000.0,
                baseRate = 5000.0, adjustment = 500.0, finalRate = 5500.0)
        )
        val (service, _, _) = service(nights = nights)

        val result = service.applyNegotiatedRateIncrease(7L, 500, "مدير")

        assertTrue(result.id != 55L)
        assertEquals(2, nights.adjustments.size)
        assertEquals(6000.0, nights.nights.single().finalRate, 0.001)
        assertEquals(1000.0, nights.nights.single().adjustment, 0.001)
    }

    @Test
    fun cumulativeSurchargeCapAtFiveThousandPerNight() = runBlocking {
        val nights = FakeNights()
        // زيادة نشطة سابقة من مسار آخر (سبب مختلف فلا منع تكرار) 4,500.
        nights.adjustments += surcharge(
            amount = 4500.0, appliedAt = System.currentTimeMillis() - 60_000L, reason = "أخرى"
        )
        nights.nights = listOf(
            BookingNight(sequence = 1, hotelDayKey = "2026-09-01", nightlyRate = 5000.0,
                baseRate = 5000.0, adjustment = 4500.0, finalRate = 9500.0)
        )
        val (service, _, _) = service(nights = nights)

        val over = runCatching { service.applyNegotiatedRateIncrease(7L, 501, null) }
            .exceptionOrNull()
        assertTrue(over is IllegalStateException)
        assertEquals(1, nights.adjustments.size)
        assertEquals(0, nights.replaceCalls)

        // الحدّ نفسه مسموح: 4,500 + 500 = 5,000.
        service.applyNegotiatedRateIncrease(7L, 500, null)
        assertEquals(10000.0, nights.nights.single().finalRate, 0.001)
    }

    @Test
    fun discountAdjustmentsDoNotCountTowardSurchargeCap() = runBlocking {
        val nights = FakeNights()
        nights.adjustments += surcharge(
            amount = 5000.0, appliedAt = System.currentTimeMillis() - 60_000L,
            reason = "خصم", type = 0
        )
        nights.nights = listOf(
            BookingNight(sequence = 1, hotelDayKey = "2026-09-01", nightlyRate = 5000.0,
                baseRate = 5000.0, finalRate = 5000.0)
        )
        val (service, _, _) = service(nights = nights)

        service.applyNegotiatedRateIncrease(7L, 5000, null)
        assertEquals(10000.0, nights.nights.single().finalRate, 0.001)
    }

    @Test
    fun surchargeAppliesToEveryExistingNightAndStampsAdjustment() = runBlocking {
        val nights = FakeNights()
        nights.nights = listOf(
            BookingNight(sequence = 1, hotelDayKey = "2026-08-31", nightlyRate = 5000.0,
                baseRate = 5000.0, finalRate = 5000.0),
            BookingNight(sequence = 2, hotelDayKey = "2026-09-01", nightlyRate = 4500.0,
                baseRate = 5000.0, adjustment = -500.0, finalRate = 4500.0)
        )
        // دخول صباحي قبل 14:01: يسري التعديل من اليوم الفندقي السابق.
        val (service, _, _) = service(
            bookings = FakeBookings(booking(checkin = "2026-09-01 10:00")), nights = nights
        )

        val result = service.applyNegotiatedRateIncrease(7L, 300, "مدير الوردية")

        assertEquals(listOf(5300.0, 4800.0), nights.nights.map { it.finalRate })
        assertEquals(listOf(300.0, -200.0), nights.nights.map { it.adjustment })
        assertEquals("2026-08-31", result.effectiveHotelDay)
        assertNull(result.endHotelDay)
        assertEquals("booking-uuid-1", result.bookingUuid)
        assertEquals("101", result.roomNumber)
        assertEquals("مدير الوردية", result.appliedBy)
        assertEquals(1, result.adjustmentType)
        assertEquals("per_night", result.adjustmentMode)
        // عقد #22: applied_at ثوانٍ epoch لا ميلي.
        assertTrue(
            "appliedAt=${result.appliedAt}",
            result.appliedAt!! in 1_000_000_000L..4_102_444_800L
        )
    }

    @Test
    fun emptyLedgerBuiltFromRoomRateWithSurcharge() = runBlocking {
        val nights = FakeNights()
        val (service, _, _) = service(
            bookings = FakeBookings(
                booking(checkin = "2026-09-01 14:01", actualCheckout = "2026-09-03 14:00")
            ),
            nights = nights
        )

        service.applyNegotiatedRateIncrease(7L, 300, null)

        assertEquals(2, nights.nights.size)
        assertEquals(listOf(1, 2), nights.nights.map { it.sequence })
        assertEquals(listOf("2026-09-01", "2026-09-02"), nights.nights.map { it.hotelDayKey })
        assertTrue(nights.nights.all {
            it.baseRate == 5000.0 && it.adjustment == 300.0 && it.finalRate == 5300.0 &&
                it.bookingUuidCache == "booking-uuid-1" && it.bookingLocalId == 7L
        })
        assertEquals("2026-09-01T14:01:00", nights.nights.first().nightStart)
        assertEquals("2026-09-02T14:01:00", nights.nights.first().nightEnd)
    }

    @Test
    fun emptyLedgerMorningCheckinStartsPreviousHotelDay() = runBlocking {
        val nights = FakeNights()
        val (service, _, _) = service(
            bookings = FakeBookings(
                booking(checkin = "2026-09-01 10:00", actualCheckout = "2026-09-02 10:00")
            ),
            nights = nights
        )

        service.applyNegotiatedRateIncrease(7L, 300, null)

        // دخول 10:00 وخروج 10:00 اليوم التالي = ليلتان فندقيتان تبدآن 08-31.
        assertEquals(listOf("2026-08-31", "2026-09-01"), nights.nights.map { it.hotelDayKey })
    }

    @Test
    fun emptyLedgerWithUnknownRoomRateDoesNotFabricateZeroBaseNights() = runBlocking {
        // غرفة محذوفة/أُعيد ترقيمها: سجل التعديل يُحفظ، لكن لا دفتر
        // بقاعدة صفر يُفوتر النزيل بالزيادة وحدها.
        val nights = FakeNights()
        val (service, _, _) = service(rooms = FakeRooms(null), nights = nights)

        val result = service.applyNegotiatedRateIncrease(7L, 300, null)

        assertEquals(300.0, result.amount, 0.001)
        assertEquals(1, nights.adjustments.size)
        assertEquals(0, nights.replaceCalls)
        assertTrue(nights.nights.isEmpty())
    }
}
