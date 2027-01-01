package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.DebtEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.IdGen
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
 * خوارزمية المعالجة الليلية التلقائية كما حددها المالك: بوابة علامة
 * SharedPreferences، توليد الناقص فقط، إحياء المدفونة، علامة عند نجاح
 * الكل فقط، وإعادة تشغيل بلا تكرار. قاعدة في الذاكرة وشبكة مصطنعة.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AutoNightProcessingServiceTest {

    private lateinit var db: AppDatabase
    private lateinit var registry: SyncIngestorRegistry

    /** علامة ذاكرة للاختبار — نفس عقد SharedPreferences. */
    private class FakeMarker(var value: String? = null) : AutoNightMarkerStore {
        val processed = mutableMapOf<String, MutableSet<String>>()
        override fun lastProcessedHotelDay(): String? = value
        override fun markProcessed(hotelDayKey: String) { value = hotelDayKey }
        override fun processedBookingUuids(hotelDayKey: String): Set<String> =
            processed[hotelDayKey].orEmpty()
        override fun markBookingProcessed(hotelDayKey: String, bookingUuid: String) {
            processed.getOrPut(hotelDayKey) { mutableSetOf() } += bookingUuid
        }
    }

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        registry = SyncIngestorRegistry(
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
    }

    @After
    fun closeDatabase() = db.close()

    private fun outboxRepository(): OutboxRepository {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val prefs = SyncPreferences(EncryptedSharedPreferencesManager(context))
        val workerApi = java.lang.reflect.Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("لا شبكة في اختبار المعالجة الليلية: ${method.name}")
        } as CloudflareWorkerApi
        return OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(workerApi, CloudflareConfig(context), prefs),
            preferences = prefs,
            syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    private fun service(marker: FakeMarker, now: Long): AutoNightProcessingService {
        val outbox = outboxRepository()
        val enhanced = EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
            db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox, db
        )
        return AutoNightProcessingService(
            db, db.bookingsDao(), db.bookingNightsDao(), db.paymentsDao(),
            db.debtsDao(), enhanced, marker
        ) { now }
    }

    /** لحظة ثابتة: 2026-01-03 15:00 بتوقيت الفندق (بعد حد 14:01). */
    private val now: Long = HotelTimeEngine.parseDate("2026-01-03T15:00:00")!!
    private val todayKey: String = HotelTimeEngine.hotelDayKey(now)

    private suspend fun seedActiveBooking(uuid: String = "auto-b1"): Long {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "101", type = "single", price = 100.0,
                status = "محجوزة", localUuid = "room-auto"
            )
        )
        // دخول 2026-01-01 14:01 ⇒ عند 2026-01-03 15:00 ثلاث ليالٍ.
        return db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "",
                guestNationality = "يمني", checkinDate = "2026-01-01T14:01:00",
                checkoutDate = "2026-01-03T14:01:00", status = "محجوزة",
                expectedNights = 2, localUuid = uuid
            )
        )
    }

    private suspend fun seedNight(
        bookingId: Long, uuid: String, dayKey: String, deletedAt: Long? = null,
        origin: String = "local"
    ) {
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = dayKey,
                nightStart = "${dayKey}T14:01:00", nightEnd = "${dayKey}T23:59:00",
                nightlyRate = 100.0, baseRate = 100.0, finalRate = 100.0,
                bookingUuidCache = uuid,
                localUuid = IdGen.bookingNightUuid(uuid, dayKey),
                deletedAt = deletedAt,
                origin = origin
            )
        )
    }

    @Test
    fun sameDayMarkerSkipsWithoutWrites() = runBlocking {
        val bookingId = seedActiveBooking()
        val marker = FakeMarker(todayKey)
        marker.markBookingProcessed(todayKey, "auto-b1")
        assertEquals(AutoNightResult.SKIPPED_SAME_DAY, service(marker, now).processIfNeeded())
        assertTrue(db.bookingNightsDao().getByBooking(bookingId).isEmpty())
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
    }

    @Test
    fun bookingAppearingAfterSameDayMarkerIsProcessed() = runBlocking {
        val bookingId = seedActiveBooking()
        // علامة اليوم مكتوبة قبل ظهور هذا الحجز: لا توقفه.
        val marker = FakeMarker(todayKey)
        assertEquals(AutoNightResult.COMPLETED, service(marker, now).processIfNeeded())
        assertTrue(db.bookingNightsDao().getByBooking(bookingId).isNotEmpty())
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
        // استدعاء ثانٍ في اليوم نفسه يتخطى بعد تسجيل الحجز.
        assertEquals(
            AutoNightResult.SKIPPED_SAME_DAY,
            service(marker, now).processIfNeeded()
        )
    }

    @Test
    fun clockRegressionSkipsAndKeepsMarker() = runBlocking {
        val bookingId = seedActiveBooking()
        val future = HotelTimeEngine.hotelDayKey(now + 2 * 24 * 3600 * 1000L)
        val marker = FakeMarker(future)
        assertEquals(
            AutoNightResult.SKIPPED_CLOCK_REGRESSION,
            service(marker, now).processIfNeeded()
        )
        assertEquals(future, marker.value)
        assertTrue(db.bookingNightsDao().getByBooking(bookingId).isEmpty())
    }

    @Test
    fun newDayGeneratesOnlyMissingAndMarks() = runBlocking {
        val bookingId = seedActiveBooking()
        // ليلتان حيتان قائمتان؛ الناقصة ليلة اليوم الفندقي الحالي فقط.
        seedNight(bookingId, "auto-b1", "2026-01-01")
        seedNight(bookingId, "auto-b1", "2026-01-02")
        // دفعة ودين يحملان UUID فقط بلا ربط محلي — يُربطان في ⑥.
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = null, amount = 50.0, paymentDate = "2026-01-02",
                paymentMethod = "cash", revenueType = "room",
                localUuid = "pay-auto", bookingUuidCache = "auto-b1"
            )
        )
        db.debtsDao().insert(
            DebtEntity(
                bookingLocalId = null, guestName = "ضيف",
                checkinDate = "2026-01-01", checkoutDate = "2026-01-03",
                totalAmount = 300.0, paidAmount = 50.0, remainingAmount = 250.0,
                paymentDate = "2026-01-02", localUuid = "debt-auto",
                bookingUuidCache = "auto-b1"
            )
        )
        val marker = FakeMarker("2026-01-02")
        assertEquals(AutoNightResult.COMPLETED, service(marker, now).processIfNeeded())
        assertEquals(todayKey, marker.value)
        val nights = db.bookingNightsDao().getByBooking(bookingId)
        assertEquals(3, nights.size)
        val generated = nights.single { it.hotelDayKey == todayKey }
        assertEquals(IdGen.bookingNightUuid("auto-b1", todayKey), generated.localUuid)
        val booking = db.bookingsDao().getById(bookingId)!!
        assertEquals(300.0, booking.totalDueCached, 0.001)
        assertEquals(50.0, booking.totalPaidCached, 0.001)
        assertEquals(250.0, booking.remainingBalanceCached, 0.001)
        assertEquals(bookingId, db.paymentsDao().getByLocalUuid("pay-auto")!!.bookingLocalId)
        assertEquals(bookingId, db.debtsDao().getByLocalUuid("debt-auto")!!.bookingLocalId)
        // اشتقاق محلي بلا رفع مثل Dart (enqueueOutbox=false): لا
        // عملية outbox لليلة المولّدة ولا للحجز عند فتح التطبيق.
        val pending = db.outboxDao().getPendingPrimary().first()
        assertTrue(pending.isEmpty())
    }

    @Test
    fun buriedNightIsRevivedNotDuplicated() = runBlocking {
        val bookingId = seedActiveBooking()
        seedNight(bookingId, "auto-b1", "2026-01-01")
        seedNight(bookingId, "auto-b1", "2026-01-02")
        seedNight(bookingId, "auto-b1", todayKey, deletedAt = 123L)
        val marker = FakeMarker(null)
        assertEquals(AutoNightResult.COMPLETED, service(marker, now).processIfNeeded())
        val all = db.bookingNightsDao().getAllByBookingIncludingDeleted(bookingId)
        assertEquals(3, all.size)
        val revived = all.single { it.hotelDayKey == todayKey }
        assertNull(revived.deletedAt)
        assertEquals(IdGen.bookingNightUuid("auto-b1", todayKey), revived.localUuid)
        // الإحياء اشتقاق محلي بلا outbox مثل Dart؛ بقية الأجهزة
        // تحيي/تشتق الليلة نفسها محلياً بالمعرّف الحتمي.
        val pending = db.outboxDao().getPendingPrimary().first()
        assertTrue(pending.isEmpty())
    }

    @Test
    fun partialFailureDoesNotWriteMarker() = runBlocking {
        val goodId = seedActiveBooking("auto-good")
        val badId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف آخر", guestPhone = "",
                guestNationality = "يمني", checkinDate = "2026-01-01T14:01:00",
                checkoutDate = "2026-01-03T14:01:00", status = "محجوزة",
                expectedNights = 2, localUuid = "auto-bad"
            )
        )
        // فشل حقيقي داخل معاملة الحجز الثاني وحده: trigger يرفض إدراج لياليه.
        db.openHelper.writableDatabase.execSQL(
            "CREATE TRIGGER fail_auto_bad BEFORE INSERT ON booking_nights " +
                "WHEN NEW.booking_uuid_cache = 'auto-bad' " +
                "BEGIN SELECT RAISE(ABORT, 'forced failure'); END"
        )
        val marker = FakeMarker(null)
        assertEquals(AutoNightResult.PARTIAL_FAILURE, service(marker, now).processIfNeeded())
        assertNull(marker.value)
        // الحجز السليم عولج رغم فشل الآخر، والفاشل بلا ليالٍ (ذرّية).
        assertEquals(3, db.bookingNightsDao().getByBooking(goodId).size)
        assertTrue(db.bookingNightsDao().getByBooking(badId).isEmpty())
    }

    @Test
    fun checkoutAfterCandidateReadIsNotRevivedOver() = runBlocking {
        val bookingId = seedActiveBooking()
        seedNight(bookingId, "auto-b1", "2026-01-01")
        seedNight(bookingId, "auto-b1", "2026-01-02")
        // ليلة اليوم مدفونة: إحياؤها فوق مكتمل هو العيب.
        seedNight(bookingId, "auto-b1", todayKey, deletedAt = 123L)
        // مغادرة تقع بعد قراءة المرشّحين وقبل معاملة الحجز:
        // DAO مفوِّض يقلب الصف مكتملاً مختوماً ثم يعيد اللقطة النشطة.
        val realDao = db.bookingsDao()
        val racingDao = object :
            com.marina.marina.data.local.dao.BookingsDao by realDao {
            override suspend fun listDerivedRefreshCandidates():
                List<BookingEntity> {
                val candidates = realDao.listDerivedRefreshCandidates()
                val stored = realDao.getById(bookingId)!!
                realDao.update(
                    stored.copy(
                        status = "مكتمل",
                        actualCheckout = "2026-01-03T15:00:00"
                    )
                )
                return candidates
            }
        }
        val outbox = outboxRepository()
        val enhanced = EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
            db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox, db
        )
        val racingService = AutoNightProcessingService(
            db, racingDao, db.bookingNightsDao(), db.paymentsDao(),
            db.debtsDao(), enhanced, FakeMarker(null)
        ) { now }
        assertEquals(AutoNightResult.COMPLETED, racingService.processIfNeeded())
        val all = db.bookingNightsDao().getAllByBookingIncludingDeleted(bookingId)
        assertEquals(3, all.size)
        assertEquals(
            123L,
            all.single { it.hotelDayKey == todayKey }.deletedAt
        )
        assertEquals(2, all.count { it.deletedAt == null })
        val booking = db.bookingsDao().getById(bookingId)!!
        assertEquals("مكتمل", booking.status)
        assertEquals("2026-01-03T15:00:00", booking.actualCheckout)
    }

    @Test
    fun cancelledGapTombstoneIsNotRevivedOrBilled() = runBlocking {
        val bookingId = seedActiveBooking()
        seedNight(bookingId, "auto-b1", "2026-01-01")
        // Jan2 فترة إلغاء موسومة، وJan3 ليلة جارية ناقصة.
        seedNight(
            bookingId, "auto-b1", "2026-01-02", deletedAt = 456L,
            origin = BookingDerivedRefreshService.CANCELLED_GAP_ORIGIN
        )
        val marker = FakeMarker(null)
        assertEquals(AutoNightResult.COMPLETED, service(marker, now).processIfNeeded())
        val all = db.bookingNightsDao().getAllByBookingIncludingDeleted(bookingId)
        assertEquals(
            listOf("2026-01-01", todayKey),
            all.filter { it.deletedAt == null }.map { it.hotelDayKey }.sorted()
        )
        assertEquals(
            456L,
            all.single { it.hotelDayKey == "2026-01-02" }.deletedAt
        )
        assertEquals(
            200.0,
            db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.001
        )
    }

    @Test
    fun rerunAfterSuccessAndAfterMarkerLossDoesNotDuplicate() = runBlocking {
        val bookingId = seedActiveBooking()
        val marker = FakeMarker(null)
        assertEquals(AutoNightResult.COMPLETED, service(marker, now).processIfNeeded())
        // إعادة تشغيل بالعلامة: تخطٍّ.
        assertEquals(AutoNightResult.SKIPPED_SAME_DAY, service(marker, now).processIfNeeded())
        // فقدان العلامة (قتل عملية قبل الحفظ): لا ناقص فلا تكرار ليالٍ.
        val lostMarker = FakeMarker(null)
        assertEquals(AutoNightResult.COMPLETED, service(lostMarker, now).processIfNeeded())
        val nights = db.bookingNightsDao().getAllByBookingIncludingDeleted(bookingId)
        assertEquals(3, nights.size)
        assertEquals(3, nights.map { it.localUuid }.toSet().size)
        assertNotNull(lostMarker.value)
    }
}
