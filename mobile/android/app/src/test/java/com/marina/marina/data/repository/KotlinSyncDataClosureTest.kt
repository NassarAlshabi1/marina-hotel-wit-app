package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.PendingSyncLinkEntity
import com.marina.marina.data.local.entity.PriceAdjustmentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.remote.WorkerPushResponse
import com.marina.marina.data.remote.WorkerPushResult
import com.marina.marina.data.remote.WorkerPushSummary
import com.marina.marina.data.sync.SyncJsonValues
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.util.HotelTimeEngine
import java.lang.reflect.Proxy
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Call
import retrofit2.Response

/**
 * إغلاق Kotlin sync/data: بوابة outbox، مطابقة نتائج الدفع
 * بالمفتاح، ancestor، توسّع الدور المؤجل، روابط epoch،
 * sync_origin، وسجل تغيير سعر الغرفة.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class KotlinSyncDataClosureTest {

    private lateinit var context: Context
    private lateinit var db: AppDatabase
    private lateinit var registry: SyncIngestorRegistry
    private lateinit var preferences: SyncPreferences

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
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
            salaryCarryOverLogsDao = db.salaryCarryOverLogsDao(), appUsersDao = db.appUsersDao(),
            devicesDao = db.devicesDao(), cashTransactionsDao = db.cashTransactionsDao(),
            auditLogsDao = db.auditLogsDao(), paymentVoidsDao = db.paymentVoidsDao(),
            priceAdjustmentsDao = db.priceAdjustmentsDao(), inventoryDao = db.inventoryDao(),
            blacklistEntriesDao = db.blacklistEntriesDao(), hotelDayLedgerDao = db.hotelDayLedgerDao(),
            outboxDao = db.outboxDao(), syncConflictsDao = db.syncConflictsDao()
        )
        preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        preferences.saveDeviceId("device-a")
        preferences.saveAuthToken("synthetic-jwt")
    }

    @After
    fun tearDown() = db.close()

    private fun outboxWith(
        handler: (String, Array<out Any?>?) -> Response<*> = { _, _ ->
            error("unexpected network")
        }
    ): OutboxRepository {
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, args ->
            Proxy.newProxyInstance(
                Call::class.java.classLoader, arrayOf(Call::class.java)
            ) { _, call, _ ->
                check(call.name == "execute")
                handler(method.name, args)
            }
        } as CloudflareWorkerApi
        return OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(api, CloudflareConfig(context), preferences),
            preferences = preferences,
            syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    @Test
    fun outboxGateRejectsDevicesAndOrdinaryNightsAndMarksAllowedNights() = runBlocking {
        val outbox = outboxWith()
        assertEquals(
            -1L,
            outbox.enqueue(
                "devices", "update", "device-1",
                mapOf("local_uuid" to "device-1", "fcm_token" to "secret")
            )
        )
        assertEquals(
            -1L,
            outbox.enqueue(
                "booking_nights", "update", "night-1",
                mapOf("local_uuid" to "night-1", "nightly_rate" to 100)
            )
        )
        val allowedId = outbox.enqueue(
            "booking_nights", "update", "night-1",
            mapOf("local_uuid" to "night-1", "nightly_rate" to 120),
            allowBookingNights = true
        )
        assertTrue(allowedId > 0)
        val pending = db.outboxDao().getPendingPrimary().first()
        assertEquals(1, pending.size)
        assertTrue(pending.single().payload.contains("__upload_booking_totals"))
    }

    @Test
    fun legacyDevicesAndUnmarkedNightsAreHiddenNotDeleted() = runBlocking {
        suspend fun seed(entity: String, uuid: String, payload: String) {
            db.outboxDao().insert(
                OutboxEntity(
                    entity = entity, op = "update", localUuid = uuid,
                    payload = payload, clientTs = 1L,
                    idempotencyKey = "${entity}_update_${uuid}_key"
                )
            )
        }
        seed("devices", "device-1", """{"local_uuid":"device-1"}""")
        seed("booking_nights", "night-plain", """{"local_uuid":"night-plain"}""")
        seed(
            "booking_nights", "night-marked",
            """{"local_uuid":"night-marked","__upload_booking_totals":1}"""
        )
        seed("rooms", "room-1", """{"local_uuid":"room-1"}""")

        assertEquals(2, db.outboxDao().hideLegacyDevicesAndNights())
        val pending = db.outboxDao().getPendingPrimary().first().map { it.localUuid }
        assertEquals(listOf("night-marked", "room-1"), pending)
        // إخفاء لا حذف: الصفوف باقية محفوظة.
        assertEquals("hidden", db.outboxDao().getById(1L)!!.processingStatus)
        assertEquals("hidden", db.outboxDao().getById(2L)!!.processingStatus)
        assertEquals(2, db.outboxDao().undeliveredCount().first())
    }

    @Test
    fun pushResultsMatchByKeyOnlyNeverByIndex() = runBlocking {
        suspend fun seed(uuid: String) {
            db.roomsDao().insert(
                RoomEntity(
                    roomNumber = uuid, type = "single", price = 100.0,
                    status = "available", localUuid = uuid, lastModified = 100L
                )
            )
            db.outboxDao().insert(
                OutboxEntity(
                    entity = "rooms", op = "update", localUuid = uuid,
                    payload = """{"local_uuid":"$uuid","price":100}""",
                    clientTs = 1L, idempotencyKey = "key-$uuid"
                )
            )
        }
        seed("room-a")
        seed("room-b")
        // نتيجة B وحدها في الفهرس 0: A لا تأخذها بالفهرس.
        val outbox = outboxWith { method, _ ->
            check(method == "push")
            Response.success(
                WorkerPushResponse(
                    results = listOf(
                        WorkerPushResult(
                            idempotencyKey = "key-room-b", success = true,
                            entity = "rooms", entityId = "room-b", error = null,
                            skipped = false, status = null
                        )
                    ),
                    summary = WorkerPushSummary(2, 1, 0, 0)
                )
            )
        }
        val drain = outbox.processPendingDetailed()
        assertEquals(1, drain.appliedCount)
        assertTrue(drain.transientFailure)
        assertEquals(
            listOf("room-a"),
            db.outboxDao().getPendingPrimary().first().map { it.localUuid }
        )
    }

    @Test
    fun pullSavesAncestorAndEnqueueUsesItAsFallbackBase() = runBlocking {
        val report = registry.ingestPage(
            listOf(
                mapOf<String, Any>(
                    "_entity" to "rooms",
                    "local_uuid" to "room-ancestor",
                    "room_number" to "401",
                    "type" to "single",
                    "price" to 15000.0,
                    "status" to "available",
                    "cleaning_status" to "clean",
                    "last_modified" to 1_000L,
                    "updated_at" to 1_000L,
                    "version" to 2,
                    "vector_clock" to """{"device-b":2}"""
                )
            )
        )
        assertEquals(1, report.applied)
        val ancestor = registry.ancestorBase("rooms", "room-ancestor")
        assertNotNull(ancestor)
        assertEquals(15000.0, (ancestor!!["price"] as Number).toDouble(), 0.001)
        assertFalse(ancestor.containsKey("_entity"))

        val outbox = outboxWith()
        outbox.enqueue(
            "rooms", "update", "room-ancestor",
            mapOf("local_uuid" to "room-ancestor", "price" to 16000.0)
        )
        val payload = SyncJsonValues.parseObjectStrict(
            db.outboxDao().getPendingPrimary().first().single().payload
        )
        @Suppress("UNCHECKED_CAST")
        val base = payload["__base"] as Map<String, Any>
        assertEquals(15000.0, (base["price"] as Number).toDouble(), 0.001)

        // حذفيّة مطبَّقة تحذف ancestor.
        registry.ingestPage(
            listOf(
                mapOf<String, Any>(
                    "_entity" to "rooms",
                    "local_uuid" to "room-ancestor",
                    "room_number" to "401",
                    "type" to "single",
                    "price" to 15000.0,
                    "status" to "available",
                    "deleted_at" to 2_000L,
                    "last_modified" to 2_000L,
                    "updated_at" to 2_000L,
                    "version" to 3
                )
            )
        )
        assertNull(registry.ancestorBase("rooms", "room-ancestor"))
    }

    @Test
    fun roleExpansionDuringPullDefersReplayUntilCycleEnd() {
        preferences.saveLastPullCursor(999L)
        preferences.setFullReplayPending(false)
        preferences.setFullSyncComplete(true)
        assertFalse(preferences.notePullRoleScope(false))

        preferences.beginPullCycle()
        assertTrue(preferences.notePullRoleScope(true))
        // وسط الدورة: المؤشر لم يُصفَّر بعد والعلم الدائم مضبوط.
        assertEquals(999L, preferences.getLastPullCursor())
        assertTrue(preferences.isPullRoleReplayPending())
        // نهاية الدورة تثبّت مؤشرها ثم يُستهلك العلم: تصفير + replay.
        preferences.saveLastPullCursor(1_500L)
        preferences.endPullCycle()
        assertEquals(0L, preferences.getLastPullCursor())
        assertTrue(preferences.isFullReplayPending())
        assertFalse(preferences.isFullSyncComplete())
        assertFalse(preferences.isPullRoleReplayPending())

        // تضييق الدور لا يصفّر.
        preferences.saveLastPullCursor(777L)
        assertFalse(preferences.notePullRoleScope(false))
        assertEquals(777L, preferences.getLastPullCursor())
    }

    @Test
    fun epochSnapshotClearPreservesLinksCreatedDuringCycle() = runBlocking {
        db.pendingSyncLinksDao().put(
            PendingSyncLinkEntity("salary_withdrawals", "old-1", """{"local_uuid":"old-1"}""")
        )
        val snapshot = registry.snapshotPendingLinks()
        // رابط جديد من مسح/شفاء الدورة ورابط قديم حُدّثت حمولته.
        db.pendingSyncLinksDao().put(
            PendingSyncLinkEntity("salary_withdrawals", "new-1", """{"local_uuid":"new-1"}""")
        )
        registry.clearPendingLinksSnapshot(snapshot)
        assertEquals(
            listOf("new-1"),
            db.pendingSyncLinksDao().getAll().map { it.localUuid }
        )
    }

    @Test
    fun syncOriginSurvivesPullAndLaterEnqueue() = runBlocking {
        val report = registry.ingestPage(
            listOf(
                mapOf<String, Any>(
                    "_entity" to "inventory_items",
                    "local_uuid" to "item-1",
                    "name" to "منشفة",
                    "unit" to "قطعة",
                    "quantity" to 5.0,
                    "current_quantity" to 5.0,
                    "minimum_quantity" to 1.0,
                    "is_active" to 1,
                    "sync_origin" to "device-b",
                    "last_modified" to 1_000L,
                    "updated_at" to 1_000L,
                    "version" to 2
                )
            )
        )
        assertEquals(1, report.applied)
        val item = db.inventoryDao().getItemByLocalUuid("item-1")
        assertNotNull(item)
        assertEquals("device-b", item!!.syncOrigin)

        val outbox = outboxWith()
        outbox.enqueueObject("inventory_items", "update", "item-1", item)
        val payload = db.outboxDao().getPendingPrimary().first().single().payload
        assertTrue(payload, payload.contains(""""sync_origin":"device-b""""))
    }

    @Test
    fun migration82To83AddsSyncOriginToSixTables() {
        val name = "migration-82-83.db"
        context.deleteDatabase(name)
        val tables = listOf(
            "app_users", "custom_list_items", "devices",
            "hotel_day_ledger", "inventory_items", "inventory_transactions"
        )
        val helper = FrameworkSQLiteOpenHelperFactory().create(
            SupportSQLiteOpenHelper.Configuration.builder(context).name(name)
                .callback(object : SupportSQLiteOpenHelper.Callback(83) {
                    override fun onCreate(db: SupportSQLiteDatabase) {
                        tables.forEach {
                            db.execSQL("CREATE TABLE $it (id INTEGER PRIMARY KEY, local_uuid TEXT)")
                            db.execSQL(
                                "INSERT INTO $it (id, local_uuid) VALUES (1, 'row-$it')"
                            )
                        }
                    }

                    override fun onUpgrade(
                        db: SupportSQLiteDatabase,
                        oldVersion: Int,
                        newVersion: Int
                    ) {
                        DatabaseModule.MIGRATION_82_83.migrate(db)
                    }
                }).build()
        )
        try {
            val sqlite = helper.writableDatabase
            // قاعدة جديدة عند 83 بلا أعمدة: الترحيل نفسه يضيفها.
            DatabaseModule.MIGRATION_82_83.migrate(sqlite)
            tables.forEach { table ->
                sqlite.query("PRAGMA table_info($table)").use { cursor ->
                    val columns = mutableListOf<String>()
                    while (cursor.moveToNext()) columns += cursor.getString(1)
                    assertTrue("$table: $columns", "sync_origin" in columns)
                }
                sqlite.query("SELECT local_uuid, sync_origin FROM $table").use { cursor ->
                    assertTrue(cursor.moveToFirst())
                    assertEquals("row-$table", cursor.getString(0))
                    assertTrue(cursor.isNull(1))
                }
            }
        } finally {
            helper.close()
            context.deleteDatabase(name)
        }
    }

    @Test
    fun roomPriceChangeCreatesSyncedAdjustmentAndUploadsNights() = runBlocking {
        val today = HotelTimeEngine.currentHotelDayKey()
        val roomId = db.roomsDao().insert(
            RoomEntity(
                roomNumber = "401", type = "single", price = 10_000.0,
                status = "محجوزة", localUuid = "room-401",
                lastModified = 100L, updatedAt = 100L, version = 1
            )
        )
        assertTrue(roomId > 0)
        val checkinIso = HotelTimeEngine.formatIso(System.currentTimeMillis())
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "401", guestName = "ضيف", guestPhone = "777",
                guestNationality = "يمني", checkinDate = checkinIso,
                status = "محجوزة", localUuid = "booking-401",
                lastModified = 100L, updatedAt = 100L, version = 1
            )
        )
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = today,
                nightStart = checkinIso, nightEnd = checkinIso,
                nightlyRate = 10_000.0, baseRate = 10_000.0,
                finalRate = 10_000.0, sequence = 1,
                bookingUuidCache = "booking-401", localUuid = "night-401",
                lastModified = 100L, updatedAt = 100L, version = 1
            )
        )

        val outbox = outboxWith()
        val enhanced = EnhancedBookingCalculationService(
            bookingsDao = db.bookingsDao(), nightsDao = db.bookingNightsDao(),
            roomsDao = db.roomsDao(), paymentsDao = db.paymentsDao(),
            bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
            outboxRepository = outbox, db = db,
            priceAdjustmentsDao = db.priceAdjustmentsDao()
        )
        val derived = BookingDerivedRefreshService(
            db = db, bookingsDao = db.bookingsDao(), roomsDao = db.roomsDao(),
            paymentsDao = db.paymentsDao(), nightsDao = db.bookingNightsDao(),
            enhancedCalculation = enhanced, outboxRepository = outbox
        )
        val service = RoomPriceAdjustmentService(
            db = db, roomsDao = db.roomsDao(), bookingsDao = db.bookingsDao(),
            nightsDao = db.bookingNightsDao(),
            priceAdjustmentsDao = db.priceAdjustmentsDao(),
            auditLogsDao = db.auditLogsDao(), derivedRefresh = derived,
            outboxRepository = outbox
        )

        val preview = service.previewPriceChange("401", 12_000.0)
        assertEquals(1, preview.bookingsAffected)
        assertEquals(1, preview.totalNightsAffected)
        assertEquals(2_000L, preview.totalDifference)

        val result = service.applyRoomPriceChange(
            roomNumber = "401", oldPrice = 10_000.0, newPrice = 12_000.0,
            appliedBy = "مدير"
        )
        assertTrue(result.success)
        assertEquals(1, result.bookingsAffected)
        assertEquals(12_000.0, db.roomsDao().getByNumber("401")!!.price, 0.001)

        val adjustments = service.getAdjustmentsForRoom("room-401")
        assertEquals(1, adjustments.size)
        assertEquals("price_change", adjustments.single().adjustmentType)
        assertEquals(10_000.0, adjustments.single().previousValue, 0.001)
        assertEquals(12_000.0, adjustments.single().newValue, 0.001)
        assertEquals(
            1,
            service.getAdjustmentsInDateRange(today, today).size
        )

        val pending = db.outboxDao().getPendingPrimary().first()
        val entities = pending.map { it.entity }
        assertTrue(entities.toString(), "price_adjustments" in entities)
        assertTrue(entities.toString(), "rooms" in entities)
        assertTrue(entities.toString(), "booking_nights" in entities)
        assertTrue(entities.toString(), "audit_logs" in entities)
        val nightRow = pending.first { it.entity == "booking_nights" }
        assertTrue(nightRow.payload.contains("__upload_booking_totals"))
        val night = db.bookingNightsDao().getByLocalUuid("night-401")!!
        assertEquals(12_000.0, night.finalRate, 0.001)
    }

    @Test
    fun futureEffectiveRoomPriceKeepsPreviousRateUntilEffectiveDay() = runBlocking {
        val now = System.currentTimeMillis()
        val today = HotelTimeEngine.hotelDayKey(now)
        val futureDay = HotelTimeEngine.hotelDayKey(now + 3L * 24 * 60 * 60 * 1000)
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "402", type = "single", price = 12_000.0,
                status = "محجوزة", localUuid = "room-402",
                lastModified = 100L, updatedAt = 100L, version = 2
            )
        )
        db.priceAdjustmentsDao().insert(
            PriceAdjustmentEntity(
                targetType = "room", targetUuid = "room-402",
                adjustmentType = "price_change",
                previousValue = 10_000.0, newValue = 12_000.0,
                effectiveDate = HotelTimeEngine.formatIso(now + 3L * 24 * 60 * 60 * 1000),
                appliedBy = "مدير", hotelDayKey = futureDay,
                localUuid = "adj-402", createdAt = 100L, updatedAt = 100L,
                lastModified = 100L, version = 1
            )
        )
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "402", guestName = "ضيف", guestPhone = "777",
                guestNationality = "يمني",
                checkinDate = HotelTimeEngine.formatIso(now),
                checkoutDate = HotelTimeEngine.formatIso(now + 5L * 24 * 60 * 60 * 1000),
                status = "محجوزة", localUuid = "booking-402",
                lastModified = 100L, updatedAt = 100L, version = 1
            )
        )
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val enhanced = EnhancedBookingCalculationService(
            bookingsDao = db.bookingsDao(), nightsDao = db.bookingNightsDao(),
            roomsDao = db.roomsDao(), paymentsDao = db.paymentsDao(),
            bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
            outboxRepository = outboxWith(), db = db,
            priceAdjustmentsDao = db.priceAdjustmentsDao()
        )
        val breakdown = enhanced.buildNightlyBreakdown(booking, now + 4L * 24 * 60 * 60 * 1000)
        val todayNight = breakdown.firstOrNull { it.hotelDayKey == today }
        assertNotNull(breakdown.toString(), todayNight)
        assertEquals(10_000.0, todayNight!!.baseRate, 0.001)
        val futureNight = breakdown.firstOrNull { it.hotelDayKey >= futureDay }
        assertNotNull(breakdown.toString(), futureNight)
        assertEquals(12_000.0, futureNight!!.baseRate, 0.001)
    }
}
