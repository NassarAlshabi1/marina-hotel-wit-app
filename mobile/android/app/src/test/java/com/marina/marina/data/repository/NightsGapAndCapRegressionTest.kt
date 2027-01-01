package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.GuestSettlementEngine
import com.marina.marina.domain.util.HotelTimeEngine
import java.lang.reflect.Proxy
import java.time.LocalDate
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * قبول جذري لعقد الليالي على قاعدة حقيقية وبسيناريو الأرقام نفسه
 * على كل طرف: دخول 2026-01-01 بسعر 100 وإلغاء 2026-01-03 وإعادة
 * تفعيل 2026-01-06 ← مستحق 400 لا 600 في المحرك التفصيلي
 * والتقارير والتسوية والمغادرة وجهاز مستقبِل لقبر الفجوة.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class NightsGapAndCapRegressionTest {

    private lateinit var db: AppDatabase
    private lateinit var registry: SyncIngestorRegistry
    private lateinit var enhanced: EnhancedBookingCalculationService
    private lateinit var derived: BookingDerivedRefreshService
    private lateinit var bookings: BookingsRepositoryImpl
    private lateinit var operations: BookingFinanceOperations

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        registry = SyncIngestorRegistry(
            db = db, roomsDao = db.roomsDao(), bookingsDao = db.bookingsDao(),
            paymentsDao = db.paymentsDao(), expensesDao = db.expensesDao(),
            employeesDao = db.employeesDao(), debtsDao = db.debtsDao(),
            bookingNotesDao = db.bookingNotesDao(),
            bookingNightsDao = db.bookingNightsDao(),
            bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
            guestInfosDao = db.guestInfosDao(), shiftNotesDao = db.shiftNotesDao(),
            salaryCyclesDao = db.salaryCyclesDao(),
            salaryPaymentsDao = db.salaryPaymentsDao(),
            salaryWithdrawalsDao = db.salaryWithdrawalsDao(),
            salaryCarryOverLogsDao = db.salaryCarryOverLogsDao(),
            appUsersDao = db.appUsersDao(), devicesDao = db.devicesDao(),
            cashTransactionsDao = db.cashTransactionsDao(),
            auditLogsDao = db.auditLogsDao(),
            paymentVoidsDao = db.paymentVoidsDao(),
            priceAdjustmentsDao = db.priceAdjustmentsDao(),
            inventoryDao = db.inventoryDao(),
            blacklistEntriesDao = db.blacklistEntriesDao(),
            hotelDayLedgerDao = db.hotelDayLedgerDao(),
            outboxDao = db.outboxDao(), syncConflictsDao = db.syncConflictsDao()
        )
        val preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        preferences.saveDeviceId("device-a")
        val workerApi = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in test: ${method.name}")
        } as CloudflareWorkerApi
        val outbox = OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(
                api = workerApi, config = CloudflareConfig(context),
                preferences = preferences
            ),
            preferences = preferences,
            syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
        enhanced = EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
            db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox, db
        )
        derived = BookingDerivedRefreshService(
            db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(),
            db.bookingNightsDao(), enhanced, outbox
        )
        bookings = BookingsRepositoryImpl(db, db.bookingsDao(), outbox, derived)
        val payments = PaymentsRepositoryImpl(
            db.paymentsDao(), db.paymentVoidsDao(), outbox, db, bookings,
            UserSessionManager()
        )
        val rooms = RoomsRepositoryImpl(db.roomsDao(), db.bookingsDao(), outbox, db)
        operations = BookingFinanceOperations(
            db, bookings, payments, rooms, null, enhanced
        )
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private suspend fun seedRoom(price: Double = 100.0) {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "101", type = "single", price = price,
                status = "محجوزة", localUuid = "room-101"
            )
        )
    }

    private suspend fun seedNight(
        bookingId: Long,
        uuid: String,
        day: String,
        sequence: Int,
        origin: String = "local",
        deletedAt: Long? = null,
        rate: Double = 100.0
    ) {
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = day,
                nightStart = "${day}T14:01:00", nightEnd = "${day}T23:59:00",
                nightlyRate = rate, sequence = sequence, baseRate = rate,
                finalRate = if (deletedAt == null) rate else 0.0,
                bookingUuidCache = uuid,
                localUuid = "night-$uuid-$day",
                origin = origin, deletedAt = deletedAt
            )
        )
    }

    /** حجز الفجوة: Jan1..Jan3 حية، Jan4..Jan5 قبور فجوة، Jan6 حية. */
    private suspend fun seedGapBooking(uuid: String = "gap-b1"): Long {
        seedRoom()
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "",
                guestNationality = "يمني",
                checkinDate = "2026-01-01T14:01:00",
                checkoutDate = "2026-01-10T14:01:00",
                status = "محجوزة", localUuid = uuid,
                calculatedNights = 4, expectedNights = 9,
                totalDueCached = 400.0
            )
        )
        seedNight(bookingId, uuid, "2026-01-01", 1)
        seedNight(bookingId, uuid, "2026-01-02", 2)
        seedNight(bookingId, uuid, "2026-01-03", 3)
        seedNight(
            bookingId, uuid, "2026-01-04", 0,
            origin = BookingNight.CANCELLED_GAP_ORIGIN, deletedAt = 456L
        )
        seedNight(
            bookingId, uuid, "2026-01-05", 0,
            origin = BookingNight.CANCELLED_GAP_ORIGIN, deletedAt = 456L
        )
        seedNight(bookingId, uuid, "2026-01-06", 6)
        return bookingId
    }

    @Test
    fun gapDue400AcrossEnginesReportsSettlementAndCheckout() = runBlocking {
        val bookingId = seedGapBooking()
        val booking = bookings.getById(bookingId)!!
        val jan6 = HotelTimeEngine.atHotelTime(2026, 1, 6, 15, 0)

        // المحرك التفصيلي: تفكيك وملخص بلا فجوة أصلاً.
        val result = enhanced.calculateForBooking(booking, jan6)
        assertEquals(
            listOf("2026-01-01", "2026-01-02", "2026-01-03", "2026-01-06"),
            result.breakdown.map { it.hotelDayKey }
        )
        assertEquals(400.0, result.financialSummary.totalDue, 0.0)
        assertEquals(
            setOf("2026-01-04", "2026-01-05"), result.excludedHotelDays
        )

        // شاشة الدفع/التقارير: مدخلات التسوية تحمل قبور الفجوة
        // وBookingFinancials يستبعدها من العقد نفسه.
        val (nights, adjustments) = enhanced.settlementInputs(booking)
        val summary = BookingFinancials.calculate(
            booking, 100.0, emptyList(), nights,
            nowMillis = jan6, adjustments = adjustments
        )
        assertEquals(400.0, summary.totalAmount, 0.0)
        assertEquals(4, summary.actualNights)

        // تقارير جماعية معاد حسابها.
        val reported = enhanced.withRecomputedBalances(listOf(booking), jan6).single()
        assertEquals(400.0, reported.totalDueCached, 0.0)
        assertEquals(4, reported.totalNightsCached)

        // التسوية على أيام التفكيك.
        val settled = GuestSettlementEngine.settle(
            nights = result.breakdown.map {
                GuestSettlementEngine.NightInput(
                    LocalDate.parse(it.hotelDayKey), "101",
                    it.baseRate.toLong()
                )
            },
            adjustments = emptyList(),
            legacy = GuestSettlementEngine.LegacyDiscount(),
            paid = 0L, futureBaseRate = 100L,
            futureStartDay = LocalDate.parse("2026-01-07")
        )
        assertEquals(400L, settled.totalDue)

        // المغادرة: مدفوع 500 ومستحق 400 ← رد 100.
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "gap-b1",
                roomNumber = "101", amount = 500.0,
                paymentDate = "2026-01-06", paymentMethod = "نقدي",
                revenueType = "room", localUuid = "pay-gap"
            )
        )
        val checkout = operations.checkout(
            updatedBooking = booking.copy(
                status = "مكتمل",
                actualCheckout = "2026-01-06T15:00:00",
                calculatedNights = 4
            ),
            refundPayment = Payment(
                bookingLocalId = bookingId, bookingUuidCache = "gap-b1",
                roomNumber = "101", amount = -100.0,
                paymentMethod = "نقدي", revenueType = "room"
            ),
            totalDueAtCheckout = 400.0
        )
        assertEquals(100.0, checkout.refundAmount, 0.0)
    }

    @Test
    fun receiverTombstoneCopiesCancelledGapOriginOnLiveRow() = runBlocking {
        seedRoom()
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "",
                guestNationality = "يمني",
                checkinDate = "2026-01-01T14:01:00",
                checkoutDate = "2026-01-10T14:01:00",
                status = "محجوزة", localUuid = "gap-remote"
            )
        )
        // صف Jan4 حي على جهاز المستقبِل قبل وصول قبر الفجوة.
        seedNight(bookingId, "gap-remote", "2026-01-04", 4)
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "booking_nights",
                    "local_uuid" to "night-gap-remote-2026-01-04",
                    "booking_uuid_cache" to "gap-remote",
                    "hotel_day_key" to "2026-01-04",
                    "final_rate" to 0.0,
                    "origin" to BookingNight.CANCELLED_GAP_ORIGIN,
                    "deleted_at" to 1_767_225_600L,
                    "updated_at" to 1_767_225_600L,
                    "version" to 2L
                )
            )
        )
        assertEquals(1, report.applied)
        val row = db.bookingNightsDao()
            .getByLocalUuid("night-gap-remote-2026-01-04")!!
        assertNotNull(row.deletedAt)
        assertEquals(BookingNight.CANCELLED_GAP_ORIGIN, row.origin)
        // والمحرك على هذا الجهاز يستبعد اليوم من العقد نفسه.
        val booking = bookings.getById(bookingId)!!
        assertEquals(
            setOf("2026-01-04"), enhanced.cancelledGapDays(booking)
        )
    }

    @Test
    fun retroCheckoutWithoutStoredExtraNightRefunds15000() = runBlocking {
        seedRoom(price = 10_000.0)
        // معروض: 3 ليالٍ × 10,000 = 30,000 ومدفوع 35,000.
        // مغادرة رجعية تقصّر ليلة بلا صف مخزن لها أصلاً:
        // مستحق صحيح 20,000 ورد صحيح 15,000 لا رفض تغيّر رصيد.
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "",
                guestNationality = "يمني",
                checkinDate = "2026-09-01T15:00:00",
                checkoutDate = "2026-09-04T12:00:00",
                status = "محجوزة", localUuid = "retro-b1",
                calculatedNights = 3, expectedNights = 3,
                totalDueCached = 30_000.0
            )
        )
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "retro-b1",
                roomNumber = "101", amount = 35_000.0,
                paymentDate = "2026-09-01", paymentMethod = "نقدي",
                revenueType = "room", localUuid = "pay-retro"
            )
        )
        val booking = bookings.getById(bookingId)!!
        val result = operations.checkout(
            updatedBooking = booking.copy(
                status = "مكتمل",
                actualCheckout = "2026-09-03T12:00:00",
                calculatedNights = 2
            ),
            refundPayment = Payment(
                bookingLocalId = bookingId, bookingUuidCache = "retro-b1",
                roomNumber = "101", amount = -5_000.0,
                paymentMethod = "نقدي", revenueType = "room"
            ),
            totalDueAtCheckout = 30_000.0
        )
        assertEquals(15_000.0, result.refundAmount, 0.0)
        val refund = db.paymentsDao().getByBookingOnce(bookingId)
            .single { it.amount < 0 }
        assertEquals(-15_000.0, refund.amount, 0.0)
    }

    @Test
    fun overCapStayFreezesLedger36600() = runBlocking {
        seedRoom()
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "",
                guestNationality = "يمني",
                checkinDate = "2026-01-01T14:01:00",
                checkoutDate = null,
                status = "محجوزة", localUuid = "cap-b1",
                calculatedNights = 366, expectedNights = 366,
                totalDueCached = 36_600.0
            )
        )
        val first = LocalDate.parse("2026-01-01")
        for (index in 0 until 366) {
            seedNight(
                bookingId, "cap-b1",
                first.plusDays(index.toLong()).toString(), index + 1
            )
        }
        val booking = bookings.getById(bookingId)!!
        val jan2NextYear = HotelTimeEngine.atHotelTime(2027, 1, 2, 15, 0)
        val result = enhanced.calculateForBooking(booking, jan2NextYear)
        assertTrue(
            result.nightCountResult is
                HotelTimeEngine.NightCountResult.OverCap
        )
        assertEquals(366, result.breakdown.size)
        assertEquals(36_600.0, result.financialSummary.totalDue, 0.0)

        // إعادة البناء لا تدفن 366 ليلة ولا تصفّر الكاش.
        assertTrue(
            derived.refreshForBookingId(bookingId, nowMillis = jan2NextYear)
        )
        assertEquals(
            366,
            db.bookingNightsDao().getByBooking(bookingId).size
        )
        assertEquals(
            36_600.0,
            db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.0
        )
    }

    @Test
    fun directCreationStampAndMapperPreservesSyncFrozenFields() = runBlocking {
        seedRoom()
        val completedId = bookings.insert(
            Booking(
                roomNumber = "101", guestName = "ضيف",
                checkinDate = "2026-01-01T14:01:00",
                checkoutDate = "2026-01-03T12:00:00",
                status = "مكتمل", localUuid = "direct-completed"
            )
        )
        assertEquals(
            "2026-01-03T12:00:00",
            db.bookingsDao().getById(completedId)!!.actualCheckout
        )
        val cancelledId = bookings.insert(
            Booking(
                roomNumber = "101", guestName = "ضيف",
                checkinDate = "2026-01-01T14:01:00",
                checkoutDate = "2099-01-10T14:01:00",
                status = "ملغي", localUuid = "direct-cancelled"
            )
        )
        assertNotNull(
            db.bookingsDao().getById(cancelledId)!!.actualCheckout
        )

        // رحلة mapper على الكيان القائم: حقول لا يحملها المجال تبقى.
        val stored = db.bookingsDao().getById(completedId)!!.copy(
            vectorClock = "{\"device-a\":3}",
            financialFrozenAt = 123_456L,
            financialHash = "hash-1",
            stayDurationIso = "2026-01-01T14:01:00/2026-01-03T12:00:00",
            syncOrigin = "remote",
            deviceId = "device-a"
        )
        db.bookingsDao().update(stored)
        val mapped = stored.toDomain()
            .copy(guestName = "اسم محدث")
            .toEntity(stored)
        assertEquals("اسم محدث", mapped.guestName)
        assertEquals("{\"device-a\":3}", mapped.vectorClock)
        assertEquals(123_456L, mapped.financialFrozenAt)
        assertEquals("hash-1", mapped.financialHash)
        assertEquals(stored.stayDurationIso, mapped.stayDurationIso)
        assertEquals("remote", mapped.syncOrigin)
        assertEquals("device-a", mapped.deviceId)

        // وتحديث المستودع نفسه لا يصفّرها: حُفظت 3 وتقدمت درجة التعديل.
        bookings.update(bookings.getById(completedId)!!.copy(guestName = "أحدث"))
        val after = db.bookingsDao().getById(completedId)!!
        assertEquals("{\"device-a\":4}", after.vectorClock)
        assertEquals(123_456L, after.financialFrozenAt)
        assertEquals("hash-1", after.financialHash)
        assertNotNull(after.stayDurationIso)
    }

    @Test
    fun derivedRefreshAfterCommittedCheckoutAddsNoNightAndCyclesRetry() =
        runBlocking {
            val bookingId = seedGapBooking("gap-derived")
            // مغادرة ملتزمة Jan6: تجديد لاحق لا يولّد Jan7 فصاعداً.
            val stored = db.bookingsDao().getById(bookingId)!!
            db.bookingsDao().update(
                stored.copy(
                    status = "مكتمل",
                    actualCheckout = "2026-01-06T15:00:00"
                )
            )
            val jan8 = HotelTimeEngine.atHotelTime(2026, 1, 8, 15, 0)
            assertTrue(derived.refreshForBookingId(bookingId, nowMillis = jan8))
            assertEquals(
                listOf(
                    "2026-01-01", "2026-01-02", "2026-01-03", "2026-01-06"
                ),
                db.bookingNightsDao().getByBooking(bookingId)
                    .map { it.hotelDayKey }.sorted()
            )
            assertEquals(
                400.0,
                db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.0
            )

            // دورتان متزامنتان: الثانية تنتظر وتعمل لا تُسقط.
            val counts = coroutineScope {
                val first = async {
                    derived.refreshAffectedBookings(setOf("gap-derived"))
                }
                val second = async {
                    derived.refreshAffectedBookings(setOf("gap-derived"))
                }
                first.await() to second.await()
            }
            assertTrue(counts.first >= 1)
            assertTrue(counts.second >= 1)
        }
}
