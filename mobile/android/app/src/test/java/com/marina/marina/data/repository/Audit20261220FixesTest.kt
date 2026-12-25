package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import androidx.work.ExistingWorkPolicy
import androidx.work.WorkInfo
import com.marina.marina.data.backup.LocalBackupService
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.sync.OutboxPushWorker
import com.marina.marina.data.sync.runCatchingCancellable
import com.marina.marina.di.DatabaseModule
import com.marina.marina.domain.model.Booking
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * رجوع تدقيق 2026-12-20: 9 سباق تجميع outbox، 10 هوية حجز فارغة،
 * 11 بصمة/تنقية اسم النسخة، 15 سياسة WorkManager، 19 إلغاء لا يُبتلع.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Audit20261220FixesTest {

    private lateinit var db: AppDatabase
    private lateinit var outbox: OutboxRepository

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        outbox = outboxRepository(context)
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private fun outboxRepository(context: Context): OutboxRepository {
        val syncPreferences = com.marina.marina.data.remote.SyncPreferences(
            com.marina.marina.di.EncryptedSharedPreferencesManager(context)
        )
        val workerApi = java.lang.reflect.Proxy.newProxyInstance(
            com.marina.marina.data.remote.CloudflareWorkerApi::class.java.classLoader,
            arrayOf(com.marina.marina.data.remote.CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in audit test: ${method.name}")
        } as com.marina.marina.data.remote.CloudflareWorkerApi
        val syncService = com.marina.marina.data.remote.CloudflareSyncService(
            api = workerApi,
            config = com.marina.marina.data.remote.CloudflareConfig(context),
            preferences = syncPreferences
        )
        return OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = syncService,
            preferences = syncPreferences,
            syncIngestorRegistry = SyncIngestorRegistry(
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
            ),
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    private fun bookingsRepository(): BookingsRepositoryImpl {
        val derived = BookingDerivedRefreshService(
            db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(), db.bookingNightsDao(),
            EnhancedBookingCalculationService(
                db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(), db.paymentsDao(),
                db.bookingPriceAdjustmentsDao(), outbox, db
            ),
            outbox
        )
        return BookingsRepositoryImpl(db, db.bookingsDao(), outbox, derived)
    }

    // ─── 9: تجميع ذرّي ──────────────────────────────────────────

    @Test
    fun concurrentEnqueuesCoalesceWithoutLosingFields() = runBlocking {
        // عشرون enqueue متزامنة على الكيان نفسه، كلٌّ بحقل مختلف:
        // صف معلّق واحد يحمل الحقول كلها — لا طمس متبادل (بند 9).
        coroutineScope {
            (1..20).map { index ->
                async(Dispatchers.IO) {
                    outbox.enqueue(
                        "rooms", "update", "room-race-uuid",
                        mapOf("field_$index" to index, "local_uuid" to "room-race-uuid")
                    )
                }
            }.awaitAll()
        }
        val pending = db.outboxDao().getPendingPrimary().first()
            .filter { it.localUuid == "room-race-uuid" }
        assertEquals(1, pending.size)
        for (index in 1..20) {
            assertTrue(
                "field_$index lost in coalesce race: ${pending.single().payload}",
                pending.single().payload.contains("\"field_$index\"")
            )
        }
    }

    @Test
    fun coalesceOrInsertKeepsCorruptExistingRowSeparate() = runBlocking {
        val dao = db.outboxDao()
        val corruptId = dao.insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "room-corrupt",
                payload = "not-json", clientTs = 1L, idempotencyKey = "corrupt-key"
            )
        )
        val newId = dao.coalesceOrInsert(
            "rooms", "room-corrupt", "update", 2L,
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "room-corrupt",
                payload = """{"name":"new"}""", clientTs = 2L,
                idempotencyKey = "new-key"
            ),
            "__base"
        )
        assertTrue(newId != corruptId)
        assertEquals("not-json", dao.getById(corruptId)?.payload)
        assertEquals(2, dao.getPendingPrimary().first().size)
    }

    @Test
    fun coalesceKeepsOriginalActorAndAdminRowAdoptsLaterActor() = runBlocking {
        val dao = db.outboxDao()
        suspend fun coalesce(uuid: String, payload: String, ts: Long): Long =
            dao.coalesceOrInsert(
                "rooms", uuid, "update", ts,
                OutboxEntity(
                    entity = "rooms", op = "update", localUuid = uuid,
                    payload = payload, clientTs = ts,
                    idempotencyKey = "key-$uuid-$ts"
                ),
                "__base", "", "__actor"
            )
        // منشئ أصلي ثم تعديل مستخدم آخر: النسبة لا تُغسل للأحدث.
        coalesce(
            "room-actor",
            """{"name":"a","__actor":{"appUserUuid":"user-a","credentialsVersion":1}}""", 1L
        )
        val mergedId = coalesce(
            "room-actor",
            """{"name":"b","__actor":{"appUserUuid":"user-b","credentialsVersion":2}}""", 2L
        )
        val merged = dao.getById(mergedId)!!.payload
        assertTrue(merged.contains("user-a"))
        assertFalse(merged.contains("user-b"))
        assertTrue(merged.contains("\"b\""))
        // إنشاء admin بلا actor ثم تعديل بشري: يتبنى actor المعدِّل.
        coalesce("room-admin", """{"name":"a"}""", 1L)
        val adoptedId = coalesce(
            "room-admin",
            """{"name":"b","__actor":{"appUserUuid":"user-b","credentialsVersion":2}}""", 2L
        )
        assertTrue(dao.getById(adoptedId)!!.payload.contains("user-b"))
    }

    // ─── 10: هوية حجز فارغة ─────────────────────────────────────

    @Test
    fun bookingUpdateWithBlankUuidGeneratesAndEnqueuesWithIt() = runBlocking {
        val id = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "401", guestName = "ضيف", guestPhone = "",
                guestNationality = "يمني", checkinDate = "2026-12-10 12:00",
                checkoutDate = "2026-12-12 12:00", status = "completed",
                localUuid = ""
            )
        )
        bookingsRepository().update(
            Booking(
                id = id, roomNumber = "401", guestName = "ضيف محدّث",
                checkinDate = "2026-12-10 12:00",
                checkoutDate = "2026-12-12 12:00", status = "completed",
                localUuid = ""
            )
        )
        val stored = requireNotNull(db.bookingsDao().listAllIncludingDeleted().firstOrNull { it.id == id })
        assertTrue(stored.localUuid.isNotBlank())
        val rows = db.outboxDao().getPendingPrimary().first()
            .filter { it.entity == "bookings" }
        assertEquals(1, rows.size)
        assertEquals(stored.localUuid, rows.single().localUuid)
        assertTrue(rows.single().payload.contains(stored.localUuid))
    }

    @Test
    fun bookingSoftDeleteWithBlankUuidGeneratesTombstoneIdentity() = runBlocking {
        val id = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "402", guestName = "ضيف", guestPhone = "",
                guestNationality = "يمني", checkinDate = "2026-12-10 12:00",
                checkoutDate = "2026-12-12 12:00", status = "completed",
                localUuid = ""
            )
        )
        bookingsRepository().softDelete(id)
        val stored = requireNotNull(db.bookingsDao().listAllIncludingDeleted().firstOrNull { it.id == id })
        assertTrue(stored.localUuid.isNotBlank())
        assertNotNull(stored.deletedAt)
        val rows = db.outboxDao().getPendingPrimary().first()
            .filter { it.entity == "bookings" }
        assertEquals(listOf("delete"), rows.map { it.op })
        assertEquals(stored.localUuid, rows.single().localUuid)
    }

    // ─── 11: بصمة وتنقية ────────────────────────────────────────

    @Test
    fun canonicalBackupHashSurvivesJsonNumberRoundTrip() {
        val original = linkedMapOf<String, Any?>(
            "rooms" to listOf(
                linkedMapOf<String, Any?>(
                    "id" to 1L, "price" to 100.0, "name" to "غرفة",
                    "deleted_at" to null
                )
            ),
            "bookings" to emptyList<Any>()
        )
        // بعد تحليل JSON تصبح الأعداد Double كلها.
        val parsed = linkedMapOf<String, Any?>(
            "bookings" to emptyList<Any>(),
            "rooms" to listOf(
                // deleted_at غائب: Gson حذف null عند كتابة الملف.
                linkedMapOf<String, Any?>(
                    "name" to "غرفة",
                    "price" to 100.0, "id" to 1.0
                )
            )
        )
        val hash = LocalBackupService.canonicalBackupHash(original)
        assertTrue(LocalBackupService.backupHashMatches(hash, parsed))
        val tampered = linkedMapOf<String, Any?>(
            "rooms" to listOf(linkedMapOf<String, Any?>("id" to 2.0)),
            "bookings" to emptyList<Any>()
        )
        assertFalse(LocalBackupService.backupHashMatches(hash, tampered))
    }

    @Test
    fun importedFileNameSanitizationStripsTraversal() {
        assertEquals(
            "evil.json.gz",
            LocalBackupService.sanitizeImportedFileName("../../evil.json.gz")
        )
        assertEquals(
            "evil.json",
            LocalBackupService.sanitizeImportedFileName("..\\..\\evil.json")
        )
        assertEquals(
            "backup.json",
            LocalBackupService.sanitizeImportedFileName(".backup.json")
        )
        assertNull(LocalBackupService.sanitizeImportedFileName("../.."))
        assertNull(LocalBackupService.sanitizeImportedFileName(null))
        assertNull(LocalBackupService.sanitizeImportedFileName("  "))
    }

    // ─── 15: سياسة WorkManager ──────────────────────────────────

    @Test
    fun workManagerPolicyNeverReplacesRunningWork() {
        assertEquals(
            ExistingWorkPolicy.APPEND_OR_REPLACE,
            OutboxPushWorker.policyFor(listOf(WorkInfo.State.RUNNING))
        )
        assertEquals(
            ExistingWorkPolicy.KEEP,
            OutboxPushWorker.policyFor(
                listOf(WorkInfo.State.RUNNING, WorkInfo.State.ENQUEUED)
            )
        )
        assertEquals(
            ExistingWorkPolicy.REPLACE,
            OutboxPushWorker.policyFor(listOf(WorkInfo.State.ENQUEUED))
        )
        assertEquals(
            ExistingWorkPolicy.REPLACE,
            OutboxPushWorker.policyFor(emptyList())
        )
        assertEquals(
            ExistingWorkPolicy.REPLACE,
            OutboxPushWorker.policyFor(listOf(WorkInfo.State.SUCCEEDED))
        )
    }

    // ─── 19: إلغاء لا يُبتلع ────────────────────────────────────

    @Test
    fun runCatchingCancellableRethrowsCancellation() = runBlocking {
        try {
            runCatchingCancellable { throw CancellationException("cancelled") }
            fail("CancellationException must propagate")
        } catch (expected: CancellationException) {
            assertEquals("cancelled", expected.message)
        }
        val failure = runCatchingCancellable { error("boom") }
        assertTrue(failure.isFailure)
        assertEquals(7, runCatchingCancellable { 7 }.getOrNull())
    }
}
