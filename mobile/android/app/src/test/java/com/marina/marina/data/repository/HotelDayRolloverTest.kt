package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.IdGen
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * دوران اليوم الفندقي (توجيه المالك 2026-12-14): بعد انتهاء اليوم الفندقي
 * (عبور 14:01) تُولَّد ليلة جديدة تلقائياً لكل حجز نشط ويُضاف مبلغها على
 * مستحق النزيل، بنفس منطق الفرع المرجعي `refactor/performance-fixes-v2`
 * (حجز نشط يُحسب حتى لحظة الحساب، والليالي تُجسَّد في الدفتر).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class HotelDayRolloverTest {

    private lateinit var db: AppDatabase

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private fun rolloverService(): BookingDerivedRefreshService {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        val workerApi = java.lang.reflect.Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("لا شبكة في اختبار الدوران: ${method.name}")
        } as CloudflareWorkerApi
        val registry = SyncIngestorRegistry(
            db = db, roomsDao = db.roomsDao(), bookingsDao = db.bookingsDao(),
            paymentsDao = db.paymentsDao(), expensesDao = db.expensesDao(),
            employeesDao = db.employeesDao(), debtsDao = db.debtsDao(),
            bookingNotesDao = db.bookingNotesDao(), bookingNightsDao = db.bookingNightsDao(),
            bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
            guestInfosDao = db.guestInfosDao(), shiftNotesDao = db.shiftNotesDao(),
            salaryCyclesDao = db.salaryCyclesDao(), salaryPaymentsDao = db.salaryPaymentsDao(),
            salaryWithdrawalsDao = db.salaryWithdrawalsDao(),
            salaryCarryOverLogsDao = db.salaryCarryOverLogsDao(),
            appUsersDao = db.appUsersDao(), devicesDao = db.devicesDao(),
            cashTransactionsDao = db.cashTransactionsDao(), auditLogsDao = db.auditLogsDao(),
            paymentVoidsDao = db.paymentVoidsDao(), priceAdjustmentsDao = db.priceAdjustmentsDao(),
            inventoryDao = db.inventoryDao(), blacklistEntriesDao = db.blacklistEntriesDao(),
            hotelDayLedgerDao = db.hotelDayLedgerDao(),
            outboxDao = db.outboxDao(), syncConflictsDao = db.syncConflictsDao()
        )
        val outbox = OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(workerApi, CloudflareConfig(context), preferences),
            preferences = preferences,
            syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
        val enhanced = EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
            db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox
        )
        return BookingDerivedRefreshService(
            db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(),
            db.bookingNightsDao(), enhanced, outbox
        )
    }

    private fun at(iso: String): Long = HotelTimeEngine.parseDate(iso)!!

    private suspend fun seedActiveBooking(
        uuid: String = "rollover-b1",
        status: String = "نشط",
        actualCheckout: String? = null,
        checkoutDate: String? = "2026-01-03T14:01:00"
    ): Long {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "101", type = "single", price = 100.0,
                status = "محجوزة", localUuid = "room-rollover"
            )
        )
        return db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "",
                guestNationality = "يمني", checkinDate = "2026-01-01T15:00:00",
                checkoutDate = checkoutDate, actualCheckout = actualCheckout,
                status = status, localUuid = uuid, expectedNights = 2
            )
        )
    }

    private suspend fun aliveNights(bookingId: Long) =
        db.bookingNightsDao().getByBooking(bookingId)
            .filter { it.deletedAt == null }
            .sortedBy { it.hotelDayKey }

    @Test
    fun crossingBoundaryGeneratesNewNightAndAddsAmount() = runBlocking {
        val bookingId = seedActiveBooking()
        val service = rolloverService()

        // قبل الحدّ بدقيقة: ليلة اليوم الأول فقط، مستحق 100.
        assertEquals(1, service.rolloverActiveBookings(at("2026-01-02T14:00:59")))
        assertEquals(listOf("2026-01-01"), aliveNights(bookingId).map { it.hotelDayKey })
        assertEquals(100.0, db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.001)

        // عند 14:01 تماماً: ليلة جديدة تُولَّد ومبلغها يُضاف على النزيل.
        assertEquals(1, service.rolloverActiveBookings(at("2026-01-02T14:01:00")))
        val nights = aliveNights(bookingId)
        assertEquals(listOf("2026-01-01", "2026-01-02"), nights.map { it.hotelDayKey })
        assertEquals(100.0, nights[1].finalRate, 0.001)
        // هوية حتمية بالمفتاح الطبيعي وربط UUID — لا اعتماد على id.
        assertEquals(
            IdGen.bookingNightUuid("rollover-b1", "2026-01-02"),
            nights[1].localUuid
        )
        assertEquals("rollover-b1", nights[1].bookingUuidCache)
        val booking = db.bookingsDao().getById(bookingId)!!
        assertEquals(2, booking.calculatedNights)
        assertEquals(200.0, booking.totalDueCached, 0.001)
        assertEquals(200.0, booking.remainingBalanceCached, 0.001)
        // الليلة المولّدة دخلت outbox للمزامنة.
        assertTrue(db.outboxDao().pendingCount().first() >= 2)
    }

    @Test
    fun multiDayCatchUpGeneratesAllMissedNightsOnce() = runBlocking {
        val bookingId = seedActiveBooking()
        val service = rolloverService()

        // تطبيق مغلق أربعة أيام: كل الليالي الفائتة دفعة واحدة، حتى بعد
        // تاريخ المغادرة المخطط (2026-01-03) — المتأخر يستمر حتى المغادرة
        // الفعلية كما في المرجع.
        assertEquals(5, service.rolloverActiveBookings(at("2026-01-05T15:00:00")))
        assertEquals(
            listOf("2026-01-01", "2026-01-02", "2026-01-03", "2026-01-04", "2026-01-05"),
            aliveNights(bookingId).map { it.hotelDayKey }
        )
        assertEquals(500.0, db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.001)
    }

    @Test
    fun rolloverIsIdempotentAcrossRestarts() = runBlocking {
        val bookingId = seedActiveBooking()
        val moment = at("2026-01-03T15:00:00")
        assertEquals(3, rolloverService().rolloverActiveBookings(moment))
        val outboxAfterFirst = db.outboxDao().pendingCount().first()
        val dueAfterFirst = db.bookingsDao().getById(bookingId)!!.totalDueCached

        // إعادة تشغيل/فتح مراراً (خدمة جديدة): لا ليلة ولا مبلغ ولا outbox جديد.
        repeat(3) {
            assertEquals(0, rolloverService().rolloverActiveBookings(moment))
        }
        assertEquals(3, aliveNights(bookingId).size)
        assertEquals(dueAfterFirst, db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.001)
        assertEquals(outboxAfterFirst, db.outboxDao().pendingCount().first())
    }

    @Test
    fun endedAndCancelledBookingsGenerateNothing() = runBlocking {
        val departedId = seedActiveBooking(
            uuid = "rollover-departed", actualCheckout = "2026-01-02T10:00:00"
        )
        val cancelledId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ملغى", guestPhone = "",
                guestNationality = "يمني", checkinDate = "2026-01-01T15:00:00",
                status = "ملغى", localUuid = "rollover-cancelled"
            )
        )
        assertEquals(0, rolloverService().rolloverActiveBookings(at("2026-01-05T15:00:00")))
        assertTrue(aliveNights(departedId).isEmpty())
        assertTrue(aliveNights(cancelledId).isEmpty())
    }

    @Test
    fun activePriceAdjustmentAppliesToGeneratedNight() = runBlocking {
        val bookingId = seedActiveBooking()
        // زيادة سعرية سارية من ليلة 2026-01-02 (نطاق مفتوح).
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "rollover-b1", bookingUuid = "rollover-b1",
                amount = 20.0, roomNumber = "101",
                effectiveHotelDay = "2026-01-02", endHotelDay = null,
                adjustmentType = 1, adjustmentMode = "per_night",
                reason = "موسم", localUuid = "adj-rollover"
            )
        )
        assertEquals(2, rolloverService().rolloverActiveBookings(at("2026-01-02T14:01:00")))
        val nights = aliveNights(bookingId)
        assertEquals(100.0, nights[0].finalRate, 0.001)
        assertEquals(120.0, nights[1].finalRate, 0.001)
        assertEquals(220.0, db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.001)
    }
}
