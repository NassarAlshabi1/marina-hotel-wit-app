package com.marina.marina.data.local

import android.content.Context
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.repository.SyncIngestorRegistry
import com.marina.marina.di.DatabaseModule
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * تجميع outbox بلا تغيير دلالة/ترتيب، وإضافة عمود ترحيل محروسة
 * ضد إعادة التشغيل (عمود موجود لا يعلق الترقية للأبد).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OutboxCoalesceAndMigrationGuardTest {

    private val context = ApplicationProvider.getApplicationContext<Context>()

    private fun row(op: String, clientTs: Long) = OutboxEntity(
        entity = "rooms",
        op = op,
        localUuid = "room-uuid-1",
        payload = """{"name":"x"}""",
        clientTs = clientTs,
        idempotencyKey = "key-$op-$clientTs"
    )

    @Test
    fun coalesceKeepsUpdateSemanticsAndOriginalOrder() = runBlocking {
        val db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        try {
            val dao = db.outboxDao()
            val parentId = dao.insert(row("update", clientTs = 1_000L))
            // ابن أُدرج بعد الأب: تجميع الأب لاحقاً لا يعيد ترتيبه خلفه.
            dao.insert(
                row("insert", clientTs = 2_000L).copy(
                    entity = "booking_nights",
                    localUuid = "night-uuid-1"
                )
            )
            // تحديث ثم «إنشاء» يبقى تحديثاً (لا اصطدام create خادمياً).
            val coalesced = dao.coalescePending(
                entity = "rooms",
                localUuid = "room-uuid-1",
                op = "insert",
                payload = """{"name":"y"}""",
                clientTs = 3_000L
            )
            assertEquals(parentId, coalesced)
            val pending = dao.getPendingPrimary().first()
            assertEquals("rooms", pending.first().entity)
            assertEquals("update", pending.first().op)
            assertEquals(1_000L, pending.first().clientTs)
        } finally {
            db.close()
        }
    }

    @Test
    fun coalesceDeleteThenUpdateBecomesUpdate() = runBlocking {
        val db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        try {
            val dao = db.outboxDao()
            dao.insert(row("delete", clientTs = 1_000L))
            dao.coalescePending(
                entity = "rooms",
                localUuid = "room-uuid-1",
                op = "update",
                payload = """{"name":"y"}""",
                clientTs = 2_000L
            )
            assertEquals("update", dao.getPendingPrimary().first().single().op)
        } finally {
            db.close()
        }
    }

    @Test
    fun bookingNightTombstoneTravelsWithoutPriceAllowanceButLiveNightDoesNot() =
        runBlocking {
            val db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
                .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
                .allowMainThreadQueries()
                .build()
            try {
                val outbox = outboxRepository(db)
                val tombstone = BookingNightEntity(
                    bookingLocalId = 1L, hotelDayKey = "2026-01-05",
                    nightStart = "2026-01-05T14:01:00",
                    nightEnd = "2026-01-05T23:59:00",
                    nightlyRate = 100.0, baseRate = 100.0, finalRate = 100.0,
                    bookingUuidCache = "booking-uuid-1",
                    localUuid = "night-tombstone-1",
                    deletedAt = 1_700_000_000L,
                    updatedAt = 1_700_000_000L,
                    lastModified = 1_700_000_000L,
                    version = 2, origin = "remote"
                )
                // قبر تقصير بلا allowBookingNights: سماح القبور الصريح.
                val queuedId = outbox.enqueueObject(
                    "booking_nights", "delete", tombstone.localUuid, tombstone
                )
                assertTrue(queuedId > 0)
                // ليلة حية بلا سماح تعديل سعر تبقى محجوبة كما كانت.
                val liveId = outbox.enqueueObject(
                    "booking_nights", "update", "night-live-1",
                    tombstone.copy(
                        localUuid = "night-live-1", deletedAt = null
                    )
                )
                assertEquals(-1L, liveId)
                // مسح الإرثي قبل الدفع لا يخفي القبر المسموح.
                db.outboxDao().hideLegacyDevicesAndNights()
                val pending = db.outboxDao().getPendingPrimary().first()
                assertEquals(1, pending.size)
                assertEquals("night-tombstone-1", pending.single().localUuid)
                assertEquals("delete", pending.single().op)
                assertTrue(pending.single().payload.contains("deleted_at"))
            } finally {
                db.close()
            }
        }

    /** بناء OutboxRepository بلا شبكة — نفس نمط اختبارات المستودعات. */
    private fun outboxRepository(db: AppDatabase): OutboxRepository {
        val syncPreferences = com.marina.marina.data.remote.SyncPreferences(
            com.marina.marina.di.EncryptedSharedPreferencesManager(context)
        )
        val workerApi = java.lang.reflect.Proxy.newProxyInstance(
            com.marina.marina.data.remote.CloudflareWorkerApi::class.java.classLoader,
            arrayOf(com.marina.marina.data.remote.CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("لا شبكة في اختبار outbox: ${method.name}")
        } as com.marina.marina.data.remote.CloudflareWorkerApi
        return OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = com.marina.marina.data.remote.CloudflareSyncService(
                api = workerApi,
                config = com.marina.marina.data.remote.CloudflareConfig(context),
                preferences = syncPreferences
            ),
            preferences = syncPreferences,
            syncIngestorRegistry = SyncIngestorRegistry(
                db = db, roomsDao = db.roomsDao(), bookingsDao = db.bookingsDao(),
                paymentsDao = db.paymentsDao(), expensesDao = db.expensesDao(),
                employeesDao = db.employeesDao(), debtsDao = db.debtsDao(),
                bookingNotesDao = db.bookingNotesDao(),
                bookingNightsDao = db.bookingNightsDao(),
                bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
                guestInfosDao = db.guestInfosDao(),
                shiftNotesDao = db.shiftNotesDao(),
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
                outboxDao = db.outboxDao(),
                syncConflictsDao = db.syncConflictsDao()
            ),
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    @Test
    fun addColumnIfMissingIsIdempotent() {
        val name = "migration-guard-test.db"
        context.deleteDatabase(name)
        val helper = FrameworkSQLiteOpenHelperFactory().create(
            SupportSQLiteOpenHelper.Configuration.builder(context).name(name)
                .callback(object : SupportSQLiteOpenHelper.Callback(1) {
                    override fun onCreate(db: SupportSQLiteDatabase) {
                        db.execSQL("CREATE TABLE t (id INTEGER PRIMARY KEY)")
                    }

                    override fun onUpgrade(
                        db: SupportSQLiteDatabase,
                        oldVersion: Int,
                        newVersion: Int
                    ) = Unit
                }).build()
        )
        try {
            val db = helper.writableDatabase
            DatabaseModule.addColumnIfMissing(db, "t", "extra", "TEXT")
            // إعادة تشغيل الترحيل بعد فشل لاحق لا تفشل بـduplicate column.
            DatabaseModule.addColumnIfMissing(db, "t", "extra", "TEXT")
            val columns = db.query("PRAGMA table_info(t)").use { cursor ->
                val names = mutableListOf<String>()
                val index = cursor.getColumnIndex("name")
                while (cursor.moveToNext()) names += cursor.getString(index)
                names
            }
            assertEquals(listOf("id", "extra"), columns)
        } finally {
            helper.close()
            context.deleteDatabase(name)
        }
    }
}
