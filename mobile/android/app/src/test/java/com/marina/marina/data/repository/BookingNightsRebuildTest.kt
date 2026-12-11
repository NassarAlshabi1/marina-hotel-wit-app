package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.sync.IdGen
import com.marina.marina.domain.util.HotelTimeEngine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * إعادة بناء ليالي الحجز بعد السحب (P0 — انظر
 * `docs/drafts/nights-rebuild-after-pull.md`):
 *
 *  • الهوية ثابتة: الصف القائم يُحدَّث في مكانه، والجديد يأخذ UUIDv5 حتمياً.
 *  • لا `outbox` ولا `last_modified` من أي كتابة مشتقة.
 *  • إعادة التشغيل الثانية لا تكتب شيئاً.
 *  • الحجز المكتمل لا يُعاد تسعيره بسعر الغرفة الحالي.
 *  • بلا مصدر تعديل محلي لا تُصفَّر القيم المخزنة.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BookingNightsRebuildTest {

    private lateinit var db: AppDatabase
    private lateinit var engine: EnhancedBookingCalculationService
    private lateinit var rebuild: BookingNightsRebuildService

    private val bookingUuid = "rb-b1"
    private val day1 = "2026-12-01"
    private val day2 = "2026-12-02"
    private val day3 = "2026-12-03"

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        engine = EnhancedBookingCalculationService(
            bookingsDao = db.bookingsDao(),
            nightsDao = db.bookingNightsDao(),
            roomsDao = db.roomsDao(),
            paymentsDao = db.paymentsDao(),
            bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao()
        )
        rebuild = BookingNightsRebuildService(db, db.bookingsDao(), engine)
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    // ─── الهوية الحتمية ──────────────────────────────────────────

    @Test
    fun bookingNightUuidMatchesReferenceVectors() {
        // متجهات مولّدة بـuuid.uuid5(NAMESPACE_URL, ...) — نفس دالة Dart.
        assertEquals(
            "52231506-32cd-54b5-942f-2830652072d7",
            IdGen.bookingNightUuid("calc-b1", "2026-01-01")
        )
        assertEquals(
            "b9e207a3-f306-5703-ae68-01f29d05c688",
            IdGen.bookingNightUuid("A1B2C3D4-1111-2222-3333-444455556666", "2026-03-14")
        )
        assertEquals(
            "b7e34dcb-1b9d-5076-97d5-48c55f718299",
            IdGen.bookingNightUuid("book-uuid", "2099-12-31")
        )
    }

    // ─── الحجز النشط ────────────────────────────────────────────

    @Test
    fun rebuildFillsZeroRatesInPlaceWithoutOutboxOrLastModified() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        db.bookingNightsDao().insert(storedNight(bookingId, day1, base = 0.0, adjustment = 0.0, final = 0.0))
        val now = moment("2026-12-02T14:01:00")

        val written = rebuild.rebuildForBooking(bookingId, now)

        assertTrue("يجب أن تُكتب الليلة الفارغة على الأقل", written >= 1)
        val rows = db.bookingNightsDao().getByBooking(bookingId)
        assertEquals(2, rows.size)
        val kept = rows.first { it.hotelDayKey == day1 }
        // الهوية لم تتغير رغم أن القيم تغيّرت.
        assertEquals("night-${day1}", kept.localUuid)
        assertEquals(100.0, kept.baseRate, 0.001)
        assertEquals(100.0, kept.finalRate, 0.001)
        assertEquals(100.0, kept.nightlyRate, 0.001)
        // إعادة بناء مشتقة لا ترفع last_modified (وإلا قلبت LWW).
        assertEquals(111L, kept.lastModified)
        // ولا تُدرج في الـoutbox.
        assertEquals(0, db.outboxDao().pendingCount().first())
    }

    @Test
    fun secondRunWritesNothing() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        val now = moment("2026-12-02T14:01:00")

        val first = rebuild.rebuildForBooking(bookingId, now)
        val second = rebuild.rebuildForBooking(bookingId, now)

        assertTrue(first > 0)
        assertEquals(0, second)
    }

    @Test
    fun missingNightGetsDeterministicUuid() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        db.bookingNightsDao().insert(storedNight(bookingId, day1, base = 100.0, adjustment = 0.0, final = 100.0))
        val now = moment("2026-12-02T14:01:00")

        rebuild.rebuildForBooking(bookingId, now)

        val inserted = db.bookingNightsDao().getByBooking(bookingId).first { it.hotelDayKey == day2 }
        assertEquals(IdGen.bookingNightUuid(bookingUuid, day2), inserted.localUuid)
        assertEquals(2, inserted.sequence)
        assertEquals(bookingUuid, inserted.bookingUuidCache)
        assertEquals("derived", inserted.origin)
        assertEquals(0L, inserted.lastModified)
        assertEquals(0, db.outboxDao().pendingCount().first())
    }

    @Test
    fun extraNightIsSoftDeletedWithoutOutbox() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        listOf(day1, day2, day3).forEach { day ->
            db.bookingNightsDao().insert(
                storedNight(bookingId, day, base = 100.0, adjustment = 0.0, final = 100.0)
            )
        }
        // نطاق الحساب ينتهي عند 2026-12-02 → الليلة الثالثة زائدة.
        val now = moment("2026-12-02T14:01:00")

        rebuild.rebuildForBooking(bookingId, now)

        val active = db.bookingNightsDao().getByBooking(bookingId)
        assertEquals(2, active.size)
        val all = db.bookingNightsDao().getAllByBookingIncludingDeleted(bookingId)
        val removed = all.first { it.hotelDayKey == day3 }
        assertNotNull(removed.deletedAt)
        assertEquals("night-${day3}", removed.localUuid)
        assertEquals(111L, removed.lastModified)
        assertEquals(0, db.outboxDao().pendingCount().first())
    }

    // ─── الإقامة المكتملة ────────────────────────────────────────

    @Test
    fun frozenStayKeepsStoredBaseRate() = runBlocking {
        seedRoom(200.0) // سعر الغرفة اليوم 200 — يجب ألا يُستخدم
        val bookingId = seedBooking(actualCheckout = "2026-12-02T14:01:00")
        db.bookingNightsDao().insert(
            storedNight(bookingId, day1, base = 80.0, adjustment = 10.0, final = 90.0)
        )
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = bookingUuid, bookingUuid = bookingUuid, amount = 5.0,
                effectiveHotelDay = day1, endHotelDay = null,
                adjustmentMode = "per_night", localUuid = "adj-frozen"
            )
        )
        val now = moment("2026-12-05T14:01:00")

        val written = rebuild.rebuildForBooking(bookingId, now)

        assertEquals(1, written)
        val row = db.bookingNightsDao().getByBooking(bookingId).single()
        // الأساس التاريخي محفوظ، والتعديل الجديد فقط أُضيف.
        assertEquals(80.0, row.baseRate, 0.001)
        assertEquals(5.0, row.adjustment, 0.001)
        assertEquals(85.0, row.finalRate, 0.001)
        assertEquals("night-${day1}", row.localUuid)
        assertEquals(111L, row.lastModified)
        assertEquals(0, db.outboxDao().pendingCount().first())
    }

    @Test
    fun frozenStayWithoutAdjustmentSourceKeepsStoredValues() = runBlocking {
        seedRoom(200.0)
        val bookingId = seedBooking(actualCheckout = "2026-12-02T14:01:00")
        db.bookingNightsDao().insert(
            storedNight(bookingId, day1, base = 80.0, adjustment = 10.0, final = 90.0)
        )
        val now = moment("2026-12-05T14:01:00")

        val written = rebuild.rebuildForBooking(bookingId, now)

        // D8: لا مصدر تعديل محلي ⇒ لا تصفير للقيم المخزنة.
        assertEquals(0, written)
        val row = db.bookingNightsDao().getByBooking(bookingId).single()
        assertEquals(80.0, row.baseRate, 0.001)
        assertEquals(10.0, row.adjustment, 0.001)
        assertEquals(90.0, row.finalRate, 0.001)
    }

    @Test
    fun frozenStayWithoutNightsIsNotInvented() = runBlocking {
        seedRoom(200.0)
        val bookingId = seedBooking(actualCheckout = "2026-12-02T14:01:00")
        val now = moment("2026-12-05T14:01:00")

        val written = rebuild.rebuildForBooking(bookingId, now)

        assertEquals(0, written)
        assertTrue(db.bookingNightsDao().getByBooking(bookingId).isEmpty())
    }

    @Test
    fun buildNightlyBreakdownKeepsStoredLedgerUnlessForced() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        db.bookingNightsDao().insert(storedNight(bookingId, day1, base = 40.0, adjustment = 0.0, final = 40.0))
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val now = moment("2026-12-02T14:01:00")

        val stored = engine.buildNightlyBreakdown(booking, now)
        val forced = engine.buildNightlyBreakdown(booking, now, forceRecompute = true)

        assertEquals(40.0, stored.single().baseRate, 0.001)
        assertEquals(2, forced.size)
        assertEquals(100.0, forced.first { it.hotelDayKey == day1 }.baseRate, 0.001)
        // القراءة العادية لم تلمس القاعدة.
        assertEquals(40.0, db.bookingNightsDao().getByBooking(bookingId).single().baseRate, 0.001)
    }

    // ─── مساعدات ────────────────────────────────────────────────

    private fun moment(iso: String): Long =
        requireNotNull(HotelTimeEngine.parseDate(iso)) { "تاريخ اختبار غير صالح: $iso" }

    private suspend fun seedRoom(price: Double): Long = db.roomsDao().insert(
        RoomEntity(roomNumber = "101", type = "single", price = price, status = "محجوزة", localUuid = "room-rb")
    )

    private suspend fun seedBooking(
        actualCheckout: String? = null,
        status: String = "نشط"
    ): Long = db.bookingsDao().insert(
        BookingEntity(
            roomNumber = "101", guestName = "ضيف", guestPhone = "", guestNationality = "يمني",
            checkinDate = "${day1}T14:01:00", checkoutDate = "2026-12-04T14:01:00",
            actualCheckout = actualCheckout, status = status, localUuid = bookingUuid,
            discount = 0.0, discountType = "per_night",
            calculatedNights = 1, expectedNights = 1
        )
    )

    private fun storedNight(
        bookingId: Long,
        hotelDayKey: String,
        base: Double,
        adjustment: Double,
        final: Double
    ) = BookingNightEntity(
        bookingLocalId = bookingId,
        hotelDayKey = hotelDayKey,
        nightStart = "$hotelDayKey 14:01:00",
        nightEnd = "$hotelDayKey 14:00:59",
        nightlyRate = final,
        sequence = hotelDayKey.substringAfterLast('-').toInt(),
        baseRate = base,
        adjustment = adjustment,
        finalRate = final,
        bookingUuidCache = bookingUuid,
        localUuid = "night-$hotelDayKey",
        createdAt = 100L,
        updatedAt = 100L,
        lastModified = 111L
    )
}
