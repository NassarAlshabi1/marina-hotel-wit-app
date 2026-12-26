package com.marina.marina.data.local

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.EmployeeEntity
import com.marina.marina.data.local.entity.HotelDayLedgerEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.PushWireContract
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.repository.ExpensesRepositoryImpl
import com.marina.marina.data.repository.SalaryWithdrawalsRepositoryImpl
import com.marina.marina.data.local.entity.ExpenseEntity
import com.marina.marina.data.local.entity.SalaryWithdrawalEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.di.DatabaseModule
import com.marina.marina.domain.model.Expense
import com.marina.marina.data.repository.BookingNightsRepositoryImpl
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.remote.WorkerPullResponse
import com.marina.marina.data.repository.SyncManager
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.data.sync.SyncOperationRunner
import retrofit2.Call
import retrofit2.Response
import com.marina.marina.data.repository.SyncIngestorRegistry
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.HotelDayLedger
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.IdGen
import java.lang.reflect.Proxy
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.test.resetMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * عقد استيعاب السحب الكامل — شبكة انحدار لعلّة «مزامنة السحب الكامل
 * cloudflare D1 لا تعمل» (2026-09-25):
 *
 * 1. **تعلم ظلّ هوية الخادم**: server_id المحلي := id الـ AUTOINCREMENT
 *    الخادمي (عمود server_id الواصل إرثي NULL — لم يكن يُتعلم إطلاقاً).
 * 2. **ترجمة FK**: booking_local_id الواصل بفضاء جهاز المصدر يُترجم
 *    عبر booking_uuid_cache — لا يُكتب خاماً (id=5 على جهاز A ≠ جهاز B).
 * 3. **الدمج بالمفتاح الطبيعي** لليالي (booking_local_id, hotel_day_key):
 *    نسخة بـ local_uuid جديد لنفس الليلة تُدمج LWW — لا صف ثانٍ.
 * 4. **التأجيل**: ابن بلا أب محلي يذهب للمؤجلين (لا فشل، لا إدراج خام).
 * 5. **payments**: مرجع الحجز UUID؛ الدفعة المستقلة تبقى اختيارية، والمرجع
 *    الثابت الذي لم يصل حجزه بعد يُؤجَّل حتى تُستعاد العلاقة.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncIngestorRegistryTest {

    private lateinit var db: AppDatabase
    private lateinit var registry: SyncIngestorRegistry

    @Suppress("UNCHECKED_CAST")
    private fun wireRecord(vararg fields: Pair<String, Any?>): Map<String, Any> =
        fields.toMap() as Map<String, Any>

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        registry = newRegistry()
    }

    private fun newRegistry() = SyncIngestorRegistry(
            db = db,
            roomsDao = db.roomsDao(),
            bookingsDao = db.bookingsDao(),
            paymentsDao = db.paymentsDao(),
            expensesDao = db.expensesDao(),
            employeesDao = db.employeesDao(),
            debtsDao = db.debtsDao(),
            bookingNotesDao = db.bookingNotesDao(),
            bookingNightsDao = db.bookingNightsDao(),
            bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
            guestInfosDao = db.guestInfosDao(),
            shiftNotesDao = db.shiftNotesDao(),
            salaryCyclesDao = db.salaryCyclesDao(),
            salaryPaymentsDao = db.salaryPaymentsDao(),
            salaryWithdrawalsDao = db.salaryWithdrawalsDao(),
            salaryCarryOverLogsDao = db.salaryCarryOverLogsDao(),
            appUsersDao = db.appUsersDao(),
            devicesDao = db.devicesDao(),
            cashTransactionsDao = db.cashTransactionsDao(),
            auditLogsDao = db.auditLogsDao(),
            paymentVoidsDao = db.paymentVoidsDao(),
            priceAdjustmentsDao = db.priceAdjustmentsDao(),
            inventoryDao = db.inventoryDao(),
            blacklistEntriesDao = db.blacklistEntriesDao(),
            hotelDayLedgerDao = db.hotelDayLedgerDao(),
            outboxDao = db.outboxDao(),
            syncConflictsDao = db.syncConflictsDao()
        )

    @After
    fun closeDatabase() {
        db.close()
    }

    private fun outboxRepository(): OutboxRepository {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val encryptedPrefs = EncryptedSharedPreferencesManager(context)
        val syncPreferences = SyncPreferences(encryptedPrefs)
        val workerApi = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in local repository test: ${method.name}")
        } as CloudflareWorkerApi
        val syncService = CloudflareSyncService(
            api = workerApi,
            config = CloudflareConfig(context),
            preferences = syncPreferences
        )
        return OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = syncService,
            preferences = syncPreferences,
            syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    private fun bookingNightsRepository(): BookingNightsRepositoryImpl {
        return BookingNightsRepositoryImpl(
            db = db,
            bookingsDao = db.bookingsDao(),
            nightsDao = db.bookingNightsDao(),
            adjustmentsDao = db.bookingPriceAdjustmentsDao(),
            ledgerDao = db.hotelDayLedgerDao(),
            outboxRepository = outboxRepository()
        )
    }

    // ─── 1) تعلم ظلّ server_id من id الخادمي ───

    private fun quarantineTestRoom(uuid: String): Map<String, Any> = mapOf(
        "_entity" to "rooms", "local_uuid" to uuid, "room_number" to uuid,
        "type" to "single", "price" to 100.0, "status" to "available", "cleaning_status" to "clean"
    )

    @Test
    fun devicesRowsAreSkippedOnPullWithoutQuarantine() = runBlocking {
        // ✅ (2026-12-18 توجيه المالك) devices لا يُسحب — حتى لو أرسله
        // Worker أقدم يُتخطى بلا إدراج محلي وبلا عزل.
        val report = registry.ingestPage(listOf(mapOf(
            "_entity" to "devices", "local_uuid" to "device-row-1",
            "device_id" to "device-B", "device_name" to "هاتف الاستقبال",
            "status" to "active"
        )))
        assertEquals(0, report.applied)
        assertEquals(1, report.skipped)
        assertEquals(0, report.failed)
        assertNull(db.devicesDao().getByLocalUuid("device-row-1"))
        assertTrue(db.syncQuarantineDao().getAll().isEmpty())
    }

    @Test
    fun nonFinitePayloadsAreQuarantinedWithoutRollingBackHealthyRows() = runBlocking {
        val bad = quarantineTestRoom("infinite-price") + ("price" to Double.POSITIVE_INFINITY)
        val anonymous = (quarantineTestRoom("anonymous") - "local_uuid") +
            ("evidence" to listOf(Double.NaN, Float.NEGATIVE_INFINITY))
        val report = registry.ingestPage(listOf(
            quarantineTestRoom("healthy-before"), bad, anonymous, quarantineTestRoom("healthy-after")
        ))
        assertEquals(2, report.applied)
        assertEquals(2, report.failed)
        assertEquals(0, report.skipped)
        assertTrue(db.roomsDao().getByLocalUuid("healthy-before") != null)
        assertTrue(db.roomsDao().getByLocalUuid("healthy-after") != null)
        assertNull(db.roomsDao().getByLocalUuid("infinite-price"))
        val rows = db.syncQuarantineDao().getAll()
        val withUuid = rows.single { it.recordKey == "uuid:infinite-price" }
        val json = com.google.gson.JsonParser.parseString(withUuid.payload).asJsonObject
        assertEquals("Infinity", json.getAsJsonObject("price")["__sync_non_finite_number"].asString)
        val withoutUuid = rows.single { it.recordKey.startsWith("sha256:") }
        val evidence = com.google.gson.JsonParser.parseString(withoutUuid.payload).asJsonObject
            .getAsJsonArray("evidence")
        assertEquals("NaN", evidence[0].asJsonObject["__sync_non_finite_number"].asString)
        assertEquals("-Infinity", evidence[1].asJsonObject["__sync_non_finite_number"].asString)
        newRegistry().ingestPage(listOf(bad, anonymous))
        val after = db.syncQuarantineDao().getAll()
        assertEquals(rows.size, after.size)
        assertEquals(rows.map { it.recordKey }.toSet(), after.map { it.recordKey }.toSet())
        assertEquals(rows.map { it.reason }.toSet(), after.map { it.reason }.toSet())
        assertTrue(after.all { it.attempts == 2 })
    }

    @Test
    fun deferredPayloadSerializationFailureAlsoReachesQuarantine() = runBlocking {
        val report = registry.ingestPage(listOf(mapOf(
            "_entity" to "salary_withdrawals", "local_uuid" to "deferred-infinite",
            "employee_uuid" to "missing-parent", "amount" to Double.NaN,
            "withdraw_date" to "2026-10-04"
        )))
        assertEquals(1, report.failed)
        assertTrue(report.deferred.isEmpty())
        assertTrue(db.pendingSyncLinksDao().getAll().isEmpty())
        assertEquals("uuid:deferred-infinite", db.syncQuarantineDao().getAll().single().recordKey)
    }

    @Test
    fun failedQuarantineStorageFailsClosedInsteadOfSkippingEvidence() = runBlocking {
        db.openHelper.writableDatabase.execSQL(
            "CREATE TRIGGER reject_quarantine BEFORE INSERT ON sync_quarantine " +
                "BEGIN SELECT RAISE(ABORT, 'Synthetic storage failure'); END"
        )
        val result = runCatching {
            registry.ingestPage(listOf(
                quarantineTestRoom("rolled-back"),
                quarantineTestRoom("bad-price") + ("price" to Double.POSITIVE_INFINITY)
            ))
        }
        assertEquals("Unable to persist pull quarantine", result.exceptionOrNull()?.message)
        assertNull(db.roomsDao().getByLocalUuid("rolled-back"))
        assertTrue(db.syncQuarantineDao().getAll().isEmpty())
    }

    @Test
    fun malformedPullRowsAreQuarantinedInsteadOfSilentlySkipped() = runBlocking {
        val rows = listOf(
            mapOf("local_uuid" to "no-entity", "amount" to 12),
            mapOf("_entity" to "future_table", "local_uuid" to "unsupported"),
            mapOf("_entity" to "rooms", "local_uuid" to "  "),
            mapOf("_entity" to "rooms", "room_number" to "404")
        )
        val report = registry.ingestPage(rows)
        assertEquals(4, report.failed)
        assertEquals(0, report.skipped)
        assertEquals(0, report.applied)
        assertTrue(report.firstError != null)
        val quarantine = db.syncQuarantineDao().getAll()
        assertEquals(4, quarantine.size)
        assertTrue(quarantine.all { it.reason.isNotBlank() && it.payload.isNotBlank() })
        // Repeated download must not create an unbounded pile of identical evidence.
        // ✅ (2026-10-06) الأدلة تبقى صفاً واحداً لكل هوية (نفس المفتاح/الحمولة/السبب)،
        // لكن العدّاد يتصاعد مع كل دورة يفشل فيها الصف (نظير عدّاد الدورات في
        // `pull_quarantine.dart`) — وهو ما يقود الشفاء الدوري وإخلاء الأقدم.
        newRegistry().ingestPage(rows)
        val again = db.syncQuarantineDao().getAll()
        assertEquals(quarantine.size, again.size)
        assertEquals(quarantine.map { it.entity to it.recordKey }.toSet(),
            again.map { it.entity to it.recordKey }.toSet())
        assertEquals(quarantine.map { it.payload to it.reason }.toSet(),
            again.map { it.payload to it.reason }.toSet())
        assertTrue(again.all { it.attempts == 2 })
        assertEquals(quarantine.map { it.firstSeen }.toSet(), again.map { it.firstSeen }.toSet())
        assertTrue(db.pendingSyncLinksDao().getAll().isEmpty())
    }

    // ─── استنتاج الكيان بلا وسم `_entity` (نظير `_detectEntity` في Dart) ───

    /**
     * جدول بصمات الأعمدة منقول حرفياً من `_detectEntity`
     * (`cloudflare_sync_manager.dart:3798`@`ac283c6c`) — كل كيان مزامَن
     * (26) له بصمة، والترتيب داخل الدالة يمنع التعارض بين البصمات.
     */
    @Test
    fun everySyncEntityHasAnInferenceSignatureIdenticalToDart() {
        val signatures: Map<String, Map<String, Any>> = mapOf(
            "rooms" to mapOf("room_number" to "1", "price" to 1.0),
            "bookings" to mapOf("guest_name" to "g", "checkin_date" to 1L),
            "payments" to mapOf("amount" to 1.0, "payment_method" to "cash"),
            "expenses" to mapOf("expense_type" to "x", "description" to "d"),
            "employees" to mapOf("basic_salary" to 1.0, "position" to "موظف"),
            "debts" to mapOf("debt_reason" to "r", "remaining_amount" to 1.0),
            "booking_nights" to mapOf("final_rate" to 1.0, "hotel_day_key" to "k"),
            "booking_price_adjustments" to mapOf("adjustment_type" to "t", "effective_hotel_day" to "k"),
            "booking_notes" to mapOf("note_text" to "n", "alert_type" to "a"),
            "guest_infos" to mapOf("guest_name" to "g", "id_number" to "1"),
            "shift_notes" to mapOf("shift_date" to "d", "is_read" to 0),
            "cash_transactions" to mapOf("transaction_type" to "t", "transaction_time" to 1L),
            "salary_cycles" to mapOf("cycle_key" to "k", "expected_amount" to 1.0),
            "salary_payments" to mapOf("payment_date_iso" to "d", "cycle_id" to 1L),
            "salary_withdrawals" to mapOf("withdrawal_type" to "w", "amount" to 1.0),
            "salary_carry_over_logs" to mapOf("previous_cycle_start" to "a", "new_cycle_start" to "b"),
            "price_adjustments" to mapOf("target_type" to "t", "target_uuid" to "u"),
            "audit_logs" to mapOf("operation_type" to "o", "entity_type" to "e"),
            "payment_voids" to mapOf("void_reason" to "r", "voided_by" to "u"),
            "inventory_items" to mapOf("minimum_quantity" to 1.0),
            "inventory_transactions" to mapOf("movement_type" to "adjustment", "balance_after" to 1.0),
            "devices" to mapOf("device_name" to "d"),
            "blacklist" to mapOf("reported_by" to "police"),
            "app_users" to mapOf("username" to "u", "credentials_version" to 1),
            "hotel_day_ledger" to mapOf("hotel_day_key" to "2026-12-13", "total_income" to 1.0),
            "custom_list_items" to mapOf("list_key" to "k", "name" to "n")
        )
        // تغطية كاملة: لا كيان مزامَن بلا بصمة (وإلا سقط سجله القديم في العزل).
        assertEquals(SyncIngestorRegistry.SYNC_ENTITY_TABLES.keys, signatures.keys)
        for ((expected, marker) in signatures) {
            assertEquals(
                "استنتاج خاطئ لبصمة $expected",
                expected, SyncIngestorRegistry.inferEntityFromRecord(marker)
            )
        }
        // سجل بلا وسم وبلا بصمة معروفة يُرجع null (لا تخمين).
        assertNull(SyncIngestorRegistry.inferEntityFromRecord(mapOf<String, Any>("future_column" to 1)))
    }

    /** الوسم الصريح يسبق البصمة دائماً — حتى لو تعارضا (نفس ترتيب Dart). */
    @Test
    fun explicitEntityTagWinsOverColumnSignature() {
        val conflicting: Map<String, Any> = mapOf(
            "_entity" to "rooms", "amount" to 5.0, "payment_method" to "cash"
        )
        assertEquals("rooms", SyncIngestorRegistry.resolveEntity(conflicting))
        assertEquals("payments", SyncIngestorRegistry.inferEntityFromRecord(conflicting))

        // وسم فارغ/مسافات = غياب → البصمة.
        val blankTag: Map<String, Any> = mapOf(
            "_entity" to "   ", "amount" to 5.0, "payment_method" to "cash"
        )
        assertEquals("payments", SyncIngestorRegistry.resolveEntity(blankTag))
    }

    /**
     * سجل بلا `_entity` (نشر Worker أقدم) لكن ببصمة سليمة يُطبَّق فعلاً —
     * قبل هذا كان يُعزل `missing_entity` فيبقى صفٌّ سليم خارج القاعدة.
     */
    @Test
    fun recordWithoutEntityTagIsRoutedByItsColumnSignature() = runBlocking {
        val untagged = mapOf<String, Any>(
            "local_uuid" to "untagged-room",
            "room_number" to "UT-1",
            "type" to "single",
            "price" to 175.0,
            "status" to "available",
            "cleaning_status" to "clean",
            "last_modified" to 400L
        )
        val report = registry.ingestPage(listOf(untagged))
        assertEquals(1, report.applied)
        assertEquals(0, report.failed)
        assertTrue(db.syncQuarantineDao().getAll().isEmpty())
        assertEquals("UT-1", db.roomsDao().getByLocalUuid("untagged-room")!!.roomNumber)
    }

    /**
     * فرق مقصود عن Dart: هو يُسقط السجل مجهول الهوية صامتاً، ونحن نُعزله
     * بحمولته (`missing_entity`) فيبقى قابلاً للاسترجاع بعد تحديث التطبيق.
     */
    @Test
    fun untaggedRecordWithUnknownSignatureStaysQuarantinedAsMissingEntity() = runBlocking {
        val orphan = mapOf<String, Any>("local_uuid" to "orphan-row", "future_column" to 1)
        val report = registry.ingestPage(listOf(orphan))
        assertEquals(1, report.failed)
        val row = db.syncQuarantineDao().getAll().single()
        assertEquals("unknown", row.entity)
        assertEquals("uuid:orphan-row", row.recordKey)
        assertEquals("missing_entity", row.reason)
        assertTrue(row.payload.contains("orphan-row"))
    }

    @Test
    fun repairedRecordLeavesQuarantineAndOlderLocalWinnerIsNotQuarantined() = runBlocking {
        val valid = mapOf<String, Any>(
            "_entity" to "rooms", "local_uuid" to "quarantined-room", "room_number" to "Q1",
            "type" to "single", "price" to 100.0, "status" to "available", "cleaning_status" to "clean",
            "last_modified" to 200L
        )
        assertEquals(1, registry.ingestPage(listOf(valid + ("price" to "not-a-number"))).failed)
        assertEquals(1, db.syncQuarantineDao().getAll().size)
        assertEquals(1, registry.ingestPage(listOf(valid)).applied)
        assertTrue(db.syncQuarantineDao().getAll().isEmpty())
        assertEquals(1, registry.ingestPage(listOf(valid + ("last_modified" to 100L))).skipped)
        assertTrue(db.syncQuarantineDao().getAll().isEmpty())
        assertEquals(100.0, db.roomsDao().getByLocalUuid("quarantined-room")!!.price, 0.0)
    }

    @Test
    fun quarantineSurvivesDatabaseCloseAndReopen() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val name = "pull-quarantine-restart.db"
        context.deleteDatabase(name)
        db.close()
        fun open() = Room.databaseBuilder(context, AppDatabase::class.java, name).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries().build()
        db = open()
        try {
            newRegistry().ingestPage(listOf(mapOf("_entity" to "unknown_table", "local_uuid" to "kept")))
            val saved = db.syncQuarantineDao().getAll().single()
            db.close()
            db = open()
            assertEquals(saved, db.syncQuarantineDao().getAll().single())
        } finally {
            db.close()
            context.deleteDatabase(name)
        }
    }

    @Test
    fun legacySalaryUuidCachesUseStoredLocalLinksNotIncomingNumericIds() = runBlocking {
        val employeeId = db.employeesDao().insert(EmployeeEntity(
            name = "cache-parent", basicSalary = 100.0, status = "active", localUuid = "cache-employee"
        ))
        val cycleId = db.salaryCyclesDao().insert(com.marina.marina.data.local.entity.SalaryCycleEntity(
            employeeId = employeeId, employeeUuid = "cache-employee", cycleKey = "cache-cycle",
            localUuid = "cache-cycle"
        ))
        db.salaryPaymentsDao().insert(com.marina.marina.data.local.entity.SalaryPaymentEntity(
            cycleId = cycleId, cycleUuid = null, paymentDateIso = "2026-10-04", localUuid = "legacy-payment"
        ))
        db.salaryCarryOverLogsDao().insert(com.marina.marina.data.local.entity.SalaryCarryOverLogEntity(
            employeeId = employeeId, employeeUuid = null, amount = 15.0,
            previousCycleStart = "old", previousCycleEnd = "old", newCycleStart = "new", newCycleEnd = "new",
            reason = "carry", carriedAt = 1L, localUuid = "legacy-carry"
        ))
        val report = registry.ingestPage(listOf(
            mapOf("_entity" to "salary_payments", "local_uuid" to "legacy-payment", "cycle_id" to 999999L,
                "amount" to 25L, "payment_date_iso" to "2026-10-04", "last_modified" to 2L),
            mapOf("_entity" to "salary_carry_over_logs", "local_uuid" to "legacy-carry", "employee_id" to 999999L,
                "amount" to 15.0, "previous_cycle_start" to "old", "previous_cycle_end" to "old",
                "new_cycle_start" to "new", "new_cycle_end" to "new", "reason" to "carry",
                "carried_at" to 1L, "last_modified" to 2L)
        ))
        assertEquals(2, report.applied)
        val payment = db.salaryPaymentsDao().getByLocalUuid("legacy-payment")!!
        assertEquals(cycleId, payment.cycleId)
        assertEquals("cache-cycle", payment.cycleUuid)
        assertEquals(25L, payment.amount)
        val carry = db.salaryCarryOverLogsDao().getByLocalUuid("legacy-carry")!!
        assertEquals(employeeId, carry.employeeId)
        assertEquals("cache-employee", carry.employeeUuid)
        assertEquals(15.0, carry.amount, 0.0)
    }

    private fun auditPage(
        cursor: String = "123", more: Boolean = false, repair: Boolean? = null,
        normalization: com.marina.marina.data.remote.WorkerNormalization? = null
    ) = WorkerPullResponse(
        changes = emptyList(), cursor = cursor, epoch = "audit", hasMore = more,
        remaining = null, errors = emptyList(), serverTime = null,
        repairPending = repair, normalization = normalization
    )

    private suspend fun assertAuditPull(
        pages: List<WorkerPullResponse>, expectedCalls: Int, expectedCursor: Long,
        success: Boolean, fullReplay: Boolean = false, normalized: Boolean = false
    ) {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val prefs = SyncPreferences(EncryptedSharedPreferencesManager(context))
        prefs.saveAuthToken("test-worker-token")
        prefs.saveLastPullCursor(123L)
        prefs.saveLastPullTs(0L)
        prefs.saveSyncEpoch("audit")
        prefs.setTombstoneSweepDone(true) // مسح الحذفيات له اختبار مخصص؛ لا يغيّر عدّ نداءات هذه الحالات.
        prefs.setFullReplayPending(fullReplay)
        prefs.setTimestampNormalizationDone(false)
        var calls = 0
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            check(method.name == "pull")
            val response = pages[minOf(calls++, pages.lastIndex)]
            check(calls <= 5) { "Unbounded repair retries" }
            Proxy.newProxyInstance(Call::class.java.classLoader, arrayOf(Call::class.java)) { _, call, _ ->
                check(call.name == "execute")
                Response.success(response)
            } as Call<*>
        } as CloudflareWorkerApi
        val service = CloudflareSyncService(api, CloudflareConfig(context), prefs)
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val manager = SyncManager(OutboxRepository(db.outboxDao(), service, prefs, registry, db.syncConflictsDao()),
                service, prefs, registry, SyncOperationRunner(scope, Dispatchers.Unconfined), derivedRefresh())
            assertEquals(if (success) 0 else -1, manager.pullOnly())
            assertEquals(expectedCalls, calls)
            assertEquals(expectedCursor, prefs.getLastPullCursor())
            assertEquals(normalized, prefs.isTimestampNormalizationDone())
            assertEquals(success, prefs.getLastPullTs() > 0L)
        } finally {
            scope.coroutineContext[kotlinx.coroutines.Job]!!.cancelAndJoin()
        }
    }

    @Test
    fun deltaRetriesAcknowledgedRepairWithoutAdvancingCheckpointPrematurely() = runBlocking {
        assertAuditPull(listOf(auditPage(more = true, repair = true), auditPage(cursor = "456")),
            expectedCalls = 2, expectedCursor = 456L, success = true)
    }

    @Test
    fun deltaStillRejectsUnacknowledgedPaginationStall() = runBlocking {
        assertAuditPull(listOf(auditPage(more = true)),
            expectedCalls = 1, expectedCursor = 123L, success = false)
    }

    @Test
    fun deltaRepairRetriesAreBoundedAndDoNotStampSuccess() = runBlocking {
        assertAuditPull(listOf(auditPage(more = true, repair = true)),
            expectedCalls = 4, expectedCursor = 123L, success = false)
    }

    @Test
    fun fullReplayDoesNotMarkUnacknowledgedNormalizationDone() = runBlocking {
        assertAuditPull(listOf(auditPage()), expectedCalls = 1, expectedCursor = 123L,
            success = true, fullReplay = true, normalized = false)
    }

    @Test
    fun fullReplayMarksExplicitlyCompletedNormalizationDone() = runBlocking {
        assertAuditPull(listOf(auditPage(normalization =
            com.marina.marina.data.remote.WorkerNormalization(complete = true, remaining = 0.0))),
            expectedCalls = 1, expectedCursor = 123L, success = true, fullReplay = true, normalized = true)
    }

    @Test
    fun fullReplayDoesNotMarkPartialNormalizationDone() = runBlocking {
        assertAuditPull(listOf(auditPage(normalization =
            com.marina.marina.data.remote.WorkerNormalization(complete = false, remaining = 10.0))),
            expectedCalls = 1, expectedCursor = 123L, success = true, fullReplay = true, normalized = false)
    }

    @Test
    fun dashboardPullUsesSavedDeltaCursorAcrossPagesAndRepeatedClicksWithoutPush() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val prefs = SyncPreferences(EncryptedSharedPreferencesManager(context))
        prefs.saveAuthToken("test-worker-token")
        prefs.saveDeviceId("delta-test-device")
        prefs.saveLastPullCursor(123L)
        prefs.saveSyncEpoch("stable-delta")
        prefs.setFullReplayPending(false)
        prefs.setTombstoneSweepDone(true) // مسح الحذفيات له اختبار مخصص؛ لا يغيّر عدّ نداءات هذه الحالات.
        val requests = mutableListOf<List<Any?>>()
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, args ->
            check(method.name == "pull") { "Dashboard must not call ${method.name}" }
            requests.add(args!!.toList())
            val index = requests.size
            check(index <= 3) { "Unexpected extra pull" }
            val response = WorkerPullResponse(
                changes = if (index <= 2) listOf(mapOf(
                    "_entity" to "rooms", "local_uuid" to "delta-room", "room_number" to "DELTA-101",
                    "type" to "single", "price" to if (index == 1) 100.0 else 150.0,
                    "status" to "available", "cleaning_status" to "clean",
                    "last_modified" to if (index == 1) 456L else 789L
                )) else emptyList(),
                cursor = if (index == 1) "456" else "789", epoch = "stable-delta",
                hasMore = index == 1, remaining = null, errors = emptyList(), serverTime = null
            )
            Proxy.newProxyInstance(Call::class.java.classLoader, arrayOf(Call::class.java)) { _, call, _ ->
                check(call.name == "execute")
                Response.success(response)
            } as Call<*>
        } as CloudflareWorkerApi
        val service = CloudflareSyncService(api, CloudflareConfig(context), prefs)
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val manager = SyncManager(OutboxRepository(db.outboxDao(), service, prefs, registry, db.syncConflictsDao()),
                service, prefs, registry, SyncOperationRunner(scope, Dispatchers.Unconfined), derivedRefresh())
            val first = com.marina.marina.presentation.dashboard.runDashboardDirectionalSync(manager, false)
            assertEquals(com.marina.marina.presentation.dashboard.DashboardEvent.SyncCompleted(0, 2), first)
            assertEquals(789L, prefs.getLastPullCursor())
            val second = com.marina.marina.presentation.dashboard.runDashboardDirectionalSync(manager, false)
            assertEquals(com.marina.marina.presentation.dashboard.DashboardEvent.SyncCompleted(0, 0), second)
            assertEquals(listOf(123L, 456L, 789L), requests.map { it[0] })
            requests.forEach { request ->
                assertEquals(CloudflareConfig.DELTA_PULL_BATCH_SIZE, request[1])
                assertEquals("delta-test-device", request[2])
                assertNull(request[3]) // no full-pull remaining scan
                assertNull(request[4]) // no timestamp normalization
            }
            assertEquals(0, manager.pullAutomaticallyIfDue())
            assertEquals(3, requests.size) // Shared manual success also suppresses an automatic pull.
            assertEquals(789L, prefs.getLastPullCursor())
            assertTrue(!prefs.isFullReplayPending())
            assertEquals(1, db.roomsDao().getAllOnce().size)
            assertEquals(150.0, db.roomsDao().getByLocalUuid("delta-room")!!.price, 0.0)
            assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
        } finally {
            scope.coroutineContext[kotlinx.coroutines.Job]!!.cancelAndJoin()
        }
    }

    /**
     * ✅ (2026-10-06) **العقد المصحَّح** (كان `quarantinedPullDoesNotAdvanceSavedCursor`):
     * الصفحة نفسها سليمة (شبكة/HTTP/JSON)، والصف غير القابل للتطبيق يُعزل
     * بحمولته — **والمؤشر يتقدم**. تجميد المؤشر كان يعطي «جهازاً متوقفاً
     * نهائياً» لخطأ صفٍّ واحد، وهو العطل المُبلَّغ («الدلتا لا تسحب الجداول ولا
     * الحقول»)؛ ونصّ `pull_quarantine.dart` (٢٠٢٦-٠٩-١٥) يصف القاعدة:
     * «المؤشر يتقدم في نفس الدورة طالما الصفحات نفسها سليمة».
     */
    @Test
    fun quarantinedPullAdvancesSavedCursorAndStaysRecoverable() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val prefs = SyncPreferences(EncryptedSharedPreferencesManager(context))
        prefs.saveAuthToken("test-worker-token")
        prefs.saveLastPullCursor(123L)
        prefs.saveSyncEpoch("stable")
        prefs.setFullReplayPending(false)
        prefs.setTombstoneSweepDone(true) // مسح الحذفيات له اختبار مخصص؛ لا يغيّر عدّ نداءات هذه الحالات.
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            check(method.name == "pull")
            Proxy.newProxyInstance(Call::class.java.classLoader, arrayOf(Call::class.java)) { _, callMethod, _ ->
                check(callMethod.name == "execute")
                Response.success(WorkerPullResponse(
                    changes = listOf(mapOf("_entity" to "unsupported", "local_uuid" to "preserved")),
                    cursor = "456", epoch = "stable", hasMore = false,
                    remaining = null, errors = emptyList(), serverTime = null
                ))
            } as Call<*>
        } as CloudflareWorkerApi
        val service = CloudflareSyncService(api, CloudflareConfig(context), prefs)
        val manager = SyncManager(OutboxRepository(db.outboxDao(), service, prefs, registry, db.syncConflictsDao()),
            service, prefs, registry,
            SyncOperationRunner(CoroutineScope(SupervisorJob() + Dispatchers.IO), Dispatchers.Unconfined), derivedRefresh())
        // لا فشل دورة: الصف عُزل وحده، والمؤشر تقدّم إلى نهاية النافذة.
        assertTrue(manager.pullOnly() >= 0)
        assertFalse(manager.syncState.value.isError)
        assertEquals(456L, prefs.getLastPullCursor())
        val row = db.syncQuarantineDao().getAll().single()
        assertEquals("unsupported", row.entity)
        assertEquals("uuid:preserved", row.recordKey)
        assertTrue(row.firstSeen > 0L && row.attempts >= 1)
    }

    @Test
    fun ingestLearnsServerIdShadowFromD1AutoincrementId() = runBlocking {
        val applied = registry.ingest(
            mapOf(
                "_entity" to "rooms",
                "id" to 55,
                "local_uuid" to "room-uuid-1",
                "room_number" to "101",
                "type" to "single",
                "price" to 100.0,
                "status" to "available",
                "cleaning_status" to "clean",
                "requires_maintenance" to false,
                "last_modified" to 100L
            )
        )
        assertTrue(applied)
        val room = db.roomsDao().getByLocalUuid("room-uuid-1")!!
        // serverId عمود Int — القيمة 55 هي جوهر العقد (ظلّ id الخادمي).
        assertEquals(55L, room.serverId?.toLong())
    }

    @Test
    fun integerBooleanColumnsFromD1AreNormalizedBeforeDeserialization() = runBlocking {
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "rooms",
                    "id" to 56,
                    "local_uuid" to "room-integer-boolean",
                    "room_number" to "102",
                    "type" to "single",
                    "price" to 100.0,
                    "status" to "available",
                    "cleaning_status" to "clean",
                    "requires_maintenance" to 1,
                    "last_modified" to 101L
                )
            )
        )

        assertEquals(1, report.applied)
        assertTrue(db.roomsDao().getByLocalUuid("room-integer-boolean")!!.requiresMaintenance)
    }

    @Test
    fun pollutedScientificVersionValuesAreSanitizedBeforeDeserialization() = runBlocking {
        fun roomRecord(id: Int, uuid: String, version: Any): Map<String, Any> = mapOf(
            "_entity" to "rooms",
            "id" to id,
            "local_uuid" to uuid,
            "room_number" to id.toString(),
            "type" to "single",
            "price" to 100.0,
            "status" to "available",
            "cleaning_status" to "clean",
            "version" to version,
            "last_modified" to id.toLong()
        )

        val report = registry.ingestPage(
            listOf(
                roomRecord(57, "room-polluted-double", 1_000_000_000_003.0),
                roomRecord(58, "room-polluted-exponent-string", "1.000000000003E12"),
                roomRecord(59, "room-valid-version", 37.0)
            )
        )

        assertEquals(3, report.applied)
        assertEquals(1, db.roomsDao().getByLocalUuid("room-polluted-double")!!.version)
        assertEquals(1, db.roomsDao().getByLocalUuid("room-polluted-exponent-string")!!.version)
        assertEquals(37, db.roomsDao().getByLocalUuid("room-valid-version")!!.version)
    }

    @Test
    fun salaryWithdrawalPullNormalizesIsoDateAndMissingEmployeeSnapshot() = runBlocking {
        val employeeUuid = "employee-withdrawal-date"
        val employeeId = db.employeesDao().insert(
            EmployeeEntity(
                name = "موظف اختبار",
                basicSalary = 300_000.0,
                status = "active",
                localUuid = employeeUuid
            )
        )

        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "salary_withdrawals",
                    "id" to 561,
                    "local_uuid" to "withdrawal-iso-date",
                    "employee_id" to employeeId,
                    "employee_uuid" to employeeUuid,
                    "amount" to 2500.0,
                    "withdraw_date" to "2026-05-04",
                    "withdrawal_type" to "سلفة",
                    "last_modified" to 200L
                )
            )
        )

        assertEquals(1, report.applied)
        val withdrawal = db.salaryWithdrawalsDao().getByLocalUuid("withdrawal-iso-date")!!
        assertEquals(HotelTimeEngine.parseDate("2026-05-04"), withdrawal.withdrawDate)
        assertEquals("موظف اختبار", withdrawal.employeeName)
    }

    @Test
    fun salaryRelationsResolveStableUuidsInsteadOfRemoteNumericIds() = runBlocking {
        val employeeUuid = "employee-parent-uuid"
        val employeeId = db.employeesDao().insert(
            EmployeeEntity(
                name = "موظف الرواتب",
                basicSalary = 300_000.0,
                status = "active",
                localUuid = employeeUuid
            )
        )
        val cycleUuid = "salary-cycle-parent-uuid"
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "salary_cycles",
                    "id" to 801,
                    "local_uuid" to cycleUuid,
                    "employee_id" to 777,
                    "employee_uuid" to employeeUuid,
                    "cycle_key" to "2026-10",
                    "expected_amount" to 300_000L,
                    "actual_paid" to 0L,
                    "remaining_amount" to 300_000L,
                    "status" to "draft",
                    "last_modified" to 801L
                ),
                mapOf(
                    "_entity" to "salary_payments",
                    "id" to 802,
                    "local_uuid" to "salary-payment-parent-uuid",
                    "cycle_id" to 999,
                    "cycle_uuid" to cycleUuid,
                    "employee_uuid" to employeeUuid,
                    "amount" to 25_000L,
                    "payment_date_iso" to "2026-10-03",
                    "hotel_day_key" to "2026-10-03",
                    "last_modified" to 802L
                ),
                mapOf(
                    "_entity" to "salary_carry_over_logs",
                    "id" to 803,
                    "local_uuid" to "salary-carry-over-parent-uuid",
                    "employee_id" to 888,
                    "employee_uuid" to employeeUuid,
                    "amount" to 12_500.0,
                    "previous_cycle_start" to "2026-09-01",
                    "previous_cycle_end" to "2026-09-30",
                    "new_cycle_start" to "2026-10-01",
                    "new_cycle_end" to "2026-10-31",
                    "reason" to "unpaid balance",
                    "carried_at" to 1_791_000_000L,
                    "last_modified" to 803L
                )
            )
        )

        assertEquals(3, report.applied)
        val cycle = db.salaryCyclesDao().getByLocalUuid(cycleUuid)!!
        assertEquals(employeeId, cycle.employeeId)
        assertEquals(employeeUuid, cycle.employeeUuid)
        val payment = db.salaryPaymentsDao().getByLocalUuid("salary-payment-parent-uuid")!!
        assertEquals(cycle.id, payment.cycleId)
        assertEquals(cycleUuid, payment.cycleUuid)
        assertEquals(employeeUuid, payment.employeeUuid)
        val carryOver = db.salaryCarryOverLogsDao().getByLocalUuid("salary-carry-over-parent-uuid")!!
        assertEquals(employeeId, carryOver.employeeId)
        assertEquals(employeeUuid, carryOver.employeeUuid)
    }

    @Test
    fun unresolvedUuidNeverFallsBackToServerIdAndAmbiguousLegacyIdsAreDeferred() = runBlocking {
        db.employeesDao().insert(
            EmployeeEntity(
                name = "موظف ظل",
                basicSalary = 100_000.0,
                status = "active",
                localUuid = "employee-server-shadow-one",
                serverId = 77
            )
        )
        db.employeesDao().insert(
            EmployeeEntity(
                name = "موظف ظل آخر",
                basicSalary = 100_000.0,
                status = "active",
                localUuid = "employee-server-shadow-two",
                serverId = 88
            )
        )
        db.employeesDao().insert(
            EmployeeEntity(
                name = "موظف ظل مكرر",
                basicSalary = 100_000.0,
                status = "active",
                localUuid = "employee-server-shadow-three",
                serverId = 88
            )
        )

        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "salary_withdrawals",
                    "id" to 811,
                    "local_uuid" to "withdrawal-unresolved-uuid",
                    "employee_id" to 77,
                    "employee_uuid" to "not-installed-employee-uuid",
                    "employee_name" to "Remote",
                    "amount" to 100.0,
                    "withdraw_date" to "2026-10-03",
                    "withdrawal_type" to "سحب راتب",
                    "last_modified" to 811L
                ),
                mapOf(
                    "_entity" to "salary_withdrawals",
                    "id" to 812,
                    "local_uuid" to "withdrawal-ambiguous-server-id",
                    "employee_id" to 88,
                    "employee_name" to "Remote",
                    "amount" to 100.0,
                    "withdraw_date" to "2026-10-03",
                    "withdrawal_type" to "سحب راتب",
                    "last_modified" to 812L
                )
            )
        )

        assertEquals(0, report.applied)
        assertEquals(2, report.deferred.size)
        assertNull(db.salaryWithdrawalsDao().getByLocalUuid("withdrawal-unresolved-uuid"))
        assertNull(db.salaryWithdrawalsDao().getByLocalUuid("withdrawal-ambiguous-server-id"))
    }

    @Test
    fun expenseNullLinkPreservesExistingRelationUnlessClearFlagIsPersisted() = runBlocking {
        val employeeUuid = "expense-linked-employee-uuid"
        val employeeId = db.employeesDao().insert(
            EmployeeEntity(
                name = "موظف المصروف",
                basicSalary = 200_000.0,
                status = "active",
                localUuid = employeeUuid
            )
        )
        val expenseUuid = "salary-expense-link-uuid"
        assertTrue(
            registry.ingest(
                mapOf(
                    "_entity" to "expenses",
                    "id" to 821,
                    "local_uuid" to expenseUuid,
                    "expense_type" to "سلفة",
                    "related_id" to 987,
                    "employee_uuid" to employeeUuid,
                    "description" to "سلفة شهرية",
                    "amount" to 5_000.0,
                    "date" to "2026-10-03",
                    "last_modified" to 821L
                )
            )
        )
        assertEquals(employeeId, db.expensesDao().getByLocalUuid(expenseUuid)!!.relatedId)

        val ordinaryNullSnapshot = registry.ingestPage(
            listOf(
                wireRecord(
                    "_entity" to "expenses",
                    "id" to 821,
                    "local_uuid" to expenseUuid,
                    "expense_type" to "سلفة",
                    "related_id" to null,
                    "employee_uuid" to null,
                    "employee_link_cleared" to 0,
                    "description" to "سلفة معدلة",
                    "amount" to 5_500.0,
                    "date" to "2026-10-03",
                    "last_modified" to 822L
                )
            )
        )
        assertEquals(1, ordinaryNullSnapshot.applied)
        val retained = db.expensesDao().getByLocalUuid(expenseUuid)!!
        assertEquals(employeeId, retained.relatedId)
        assertEquals(employeeUuid, retained.employeeUuid)

        val explicitClear = registry.ingestPage(
            listOf(
                wireRecord(
                    "_entity" to "expenses",
                    "id" to 821,
                    "local_uuid" to expenseUuid,
                    "expense_type" to "سلفة",
                    "related_id" to null,
                    "employee_uuid" to null,
                    "employee_link_cleared" to 1,
                    "description" to "رُفع الارتباط صراحة",
                    "amount" to 5_500.0,
                    "date" to "2026-10-03",
                    "last_modified" to 823L
                )
            )
        )
        assertEquals(1, explicitClear.applied)
        val unlinked = db.expensesDao().getByLocalUuid(expenseUuid)!!
        assertNull(unlinked.relatedId)
        assertNull(unlinked.employeeUuid)

        // بند 2: علم فك دائم قديم (1) مع ربط جديد وارد لا يمحو
        // الربط — إعادة الربط ترفع العلم في كل سحب لاحق.
        val relink = registry.ingestPage(
            listOf(
                wireRecord(
                    "_entity" to "expenses",
                    "id" to 821,
                    "local_uuid" to expenseUuid,
                    "expense_type" to "سلفة",
                    "related_id" to 987,
                    "employee_uuid" to employeeUuid,
                    "employee_link_cleared" to 1,
                    "description" to "أعيد الربط",
                    "amount" to 5_500.0,
                    "date" to "2026-10-03",
                    "last_modified" to 824L
                )
            )
        )
        assertEquals(1, relink.applied)
        val relinked = db.expensesDao().getByLocalUuid(expenseUuid)!!
        assertEquals(employeeId, relinked.relatedId)
        assertEquals(employeeUuid, relinked.employeeUuid)
        assertTrue(!relinked.employeeLinkCleared)
    }

    // ─── 2) ترجمة FK عبر uuid-cache — لا id خام من جهاز بعيد ───

    @Test
    fun bookingNightForeignPointerTranslatesViaUuidCache() = runBlocking {
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101",
                guestName = "ضاحر اختبار",
                guestPhone = "777",
                guestNationality = "يمني",
                checkinDate = "2026-09-25",
                status = "مؤكد",
                localUuid = "booking-uuid-101"
            )
        )
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "booking_nights",
                    "id" to 900,
                    "local_uuid" to "night-remote-1",
                    // فضاء جهاز المصدر — يجب ألا يُكتب خاماً أبداً.
                    "booking_local_id" to 999,
                    "booking_uuid_cache" to "booking-uuid-101",
                    "hotel_day_key" to "2026-09-25",
                    "night_start" to "2026-09-25 14:00",
                    "night_end" to "2026-09-26 12:00",
                    "nightly_rate" to 120.0,
                    "last_modified" to 200L
                )
            )
        )
        assertEquals(1, report.applied)
        assertTrue(report.deferred.isEmpty())
        val night = db.bookingNightsDao().getByLocalUuid("night-remote-1")!!
        assertEquals(bookingId, night.bookingLocalId)
    }

    @Test
    fun bookingNightPullNeverFallsBackToLegacyServerBookingId() = runBlocking {
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                serverBookingId = 77,
                roomNumber = "N-102",
                guestName = "ضيف قديم",
                guestPhone = "701",
                guestNationality = "يمني",
                checkinDate = "2026-10-02",
                status = "مؤكد",
                localUuid = "booking-night-legacy-parent"
            )
        )

        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "booking_nights",
                    "id" to 904,
                    "local_uuid" to "night-legacy-parent-id",
                    "booking_local_id" to 999,
                    "server_booking_id" to 77,
                    "hotel_day_key" to "2026-10-02",
                    "night_start" to "2026-10-02 14:00",
                    "night_end" to "2026-10-03 12:00",
                    "last_modified" to 150L
                )
            )
        )

        // مبدأ المالك (#14): لا fallback بـserver_id/id — بلا
        // booking_uuid_cache يُؤجَّل الصف حتى يصل الأب بـUUID، ولا
        // يُربط برقم من فضاء جهاز آخر ولو طابق ظلاًّ محلياً.
        assertTrue(bookingId > 0)
        assertEquals(0, report.applied)
        assertEquals(1, report.deferred.size)
        assertNull(db.bookingNightsDao().getByLocalUuid("night-legacy-parent-id"))
    }

    @Test
    fun bookingNightWritesIncludeParentUuidAndReplaceWithOutboxUpdatesAndTombstones() = runBlocking {
        val bookingUuid = "booking-night-parent-uuid"
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "N-101",
                guestName = "ضيف ليالي",
                guestPhone = "700",
                guestNationality = "يمني",
                checkinDate = "2026-10-01",
                status = "مؤكد",
                localUuid = bookingUuid
            )
        )
        val repository = bookingNightsRepository()

        repository.replaceNights(
            bookingId,
            listOf(
                BookingNight(
                    hotelDayKey = "2026-10-01",
                    nightStart = "2026-10-01 14:00",
                    nightEnd = "2026-10-02 12:00",
                    nightlyRate = 120.0
                ),
                BookingNight(
                    hotelDayKey = "2026-10-02",
                    nightStart = "2026-10-02 14:00",
                    nightEnd = "2026-10-03 12:00",
                    nightlyRate = 125.0
                )
            )
        )

        val initialNights = db.bookingNightsDao().getByBooking(bookingId)
        assertEquals(2, initialNights.size)
        assertTrue(initialNights.all { it.bookingUuidCache == bookingUuid })
        val stableNightUuid = initialNights.single { it.hotelDayKey == "2026-10-01" }.localUuid
        val firstPush = db.outboxDao().getPendingPrimary().first()
            .map { PushWireContract.buildOperation(it, "test-device") }
            .first { it.operation == "create" }
        assertEquals("booking_nights", firstPush.entity)
        assertEquals(bookingUuid, firstPush.data["booking_uuid_cache"])

        // Replacing a night with the same natural key updates the same UUID;
        // omitting another day emits a delete instead of removing it locally.
        repository.replaceNights(
            bookingId,
            listOf(
                BookingNight(
                    hotelDayKey = "2026-10-01",
                    nightStart = "2026-10-01 14:00",
                    nightEnd = "2026-10-02 12:00",
                    nightlyRate = 175.0
                )
            )
        )
        val activeNight = db.bookingNightsDao().getByBooking(bookingId).single()
        assertEquals(stableNightUuid, activeNight.localUuid)
        assertEquals(175.0, activeNight.nightlyRate, 0.001)
        val queuedOperations = db.outboxDao().getPendingPrimary().first()
            .map { PushWireContract.buildOperation(it, "test-device") }
        // #17: تحديث ليلة لم تُرسل إنشاؤها بعد يُجمَّع في صف الإنشاء
        // نفسه بالحمولة الأحدث — لا صف update منفصل لصف لا يعرفه الخادم.
        assertTrue(queuedOperations.any {
            it.operation == "create" && it.data["local_uuid"] == stableNightUuid &&
                (it.data["nightly_rate"] as? Number)?.toDouble() == 175.0
        })
        assertTrue(queuedOperations.any { it.operation == "delete" })

        repository.replaceNights(bookingId, emptyList())
        val deletedNight = db.bookingNightsDao().getByLocalUuid(stableNightUuid)!!
        assertTrue(deletedNight.deletedAt != null)
        val afterDelete = db.outboxDao().getPendingPrimary().first()
            .map { PushWireContract.buildOperation(it, "test-device") }
        assertTrue(afterDelete.any { it.operation == "delete" && it.data["local_uuid"] == stableNightUuid })
    }

    // ─── 3) المفتاح الطبيعي: نسخة مكررة تُدمج لا تُكرر ───

    @Test
    fun bookingNightDuplicateNaturalKeyMergesInsteadOfInserting() = runBlocking {
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "102",
                guestName = "ضاحر اختبار",
                guestPhone = "778",
                guestNationality = "يمني",
                checkinDate = "2026-09-26",
                status = "مؤكد",
                localUuid = "booking-uuid-102"
            )
        )
        val first = mapOf(
            "_entity" to "booking_nights",
            "id" to 901,
            "local_uuid" to "night-local-copy",
            "booking_local_id" to 888,
            "booking_uuid_cache" to "booking-uuid-102",
            "hotel_day_key" to "2026-09-26",
            "night_start" to "2026-09-26 14:00",
            "night_end" to "2026-09-27 12:00",
            "nightly_rate" to 120.0,
            "last_modified" to 300L
        )
        registry.ingestPage(listOf(first))

        // نفس الليلة من مصدر آخر (local_uuid مختلف، أحدث بيانات).
        val second = mapOf(
            "_entity" to "booking_nights",
            "id" to 902,
            "local_uuid" to "night-server-copy",
            "booking_local_id" to 777,
            "booking_uuid_cache" to "booking-uuid-102",
            "hotel_day_key" to "2026-09-26",
            "night_start" to "2026-09-26 14:00",
            "night_end" to "2026-09-27 12:00",
            "nightly_rate" to 150.0,
            "last_modified" to 400L
        )
        val report = registry.ingestPage(listOf(second))

        assertEquals(1, report.applied)
        val nights = db.bookingNightsDao().getByBooking(bookingId)
        assertEquals(1, nights.size)
        assertEquals(150.0, nights.first().nightlyRate, 0.001)
    }

    // ─── 4) ابن بلا أب يُؤجَّل (لا فشل ولا إدراج خام) ───

    @Test
    fun unresolvableBookingNightIsDeferred() = runBlocking {
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "booking_nights",
                    "id" to 903,
                    "local_uuid" to "night-orphan",
                    "booking_local_id" to 424242,
                    "booking_uuid_cache" to "no-such-booking",
                    "hotel_day_key" to "2026-09-27",
                    "last_modified" to 500L
                )
            )
        )
        assertEquals(0, report.applied)
        assertEquals(1, report.deferred.size)
        assertEquals("booking_nights", report.deferred.first().entity)
        // لا صف يتيم بكتابة مؤشر خام.
        assertEquals(0, db.bookingNightsDao().getByBooking(424242).size)
    }

    // ─── 5) payment بمرجع حجز ثابت تنتظر وصول الأب بدلاً من فقد الرابط ───

    @Test
    fun paymentWithUnresolvedBookingUuidWaitsUntilBookingArrives() = runBlocking {
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "payments",
                    "id" to 904,
                    "local_uuid" to "payment-remote-1",
                    "booking_local_id" to 31337,
                    "booking_uuid_cache" to "no-such-booking",
                    "amount" to 250.0,
                    "payment_date" to "2026-09-25",
                    "payment_method" to "cash",
                    "revenue_type" to "room",
                    "last_modified" to 600L
                )
            )
        )
        assertEquals(0, report.applied)
        assertEquals(1, report.deferred.size)
        assertNull(db.paymentsDao().getByLocalUuid("payment-remote-1"))

        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "PAYMENT-REMOTE-1",
                guestName = "Guest",
                guestPhone = "",
                guestNationality = "",
                checkinDate = "2026-09-25",
                status = "مؤكد",
                localUuid = "no-such-booking"
            )
        )
        val retried = registry.retryPendingLinks()
        assertEquals(1, retried.applied)
        assertEquals(bookingId, db.paymentsDao().getByLocalUuid("payment-remote-1")!!.bookingLocalId)
    }

    @Test
    fun pulledPaymentWithBookingUuidIsVisibleThroughBookingPaymentsQuery() = runBlocking {
        val bookingUuid = "payment-visible-booking"
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "PAYMENT-VISIBLE-1",
                guestName = "Guest",
                guestPhone = "",
                guestNationality = "",
                checkinDate = "2026-09-25",
                status = "مؤكد",
                localUuid = bookingUuid
            )
        )

        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "payments",
                    "id" to 906,
                    "local_uuid" to "payment-visible-1",
                    "booking_uuid_cache" to bookingUuid,
                    "amount" to 275.0,
                    "payment_date" to "2026-09-25",
                    "payment_method" to "cash",
                    "revenue_type" to "room",
                    "is_voided" to 0,
                    // Legacy server rows may encode a live row as deleted_at=0.
                    "deleted_at" to 0L,
                    "last_modified" to 602L
                )
            )
        )

        assertEquals(1, report.applied)
        val payment = db.paymentsDao().getByLocalUuid("payment-visible-1")!!
        assertEquals(bookingId, payment.bookingLocalId)
        assertEquals(bookingUuid, payment.bookingUuidCache)
        assertEquals(listOf(payment), db.paymentsDao().getByBookingOnce(bookingId))
    }

    @Test
    fun standalonePaymentWithoutBookingReferenceStillApplies() = runBlocking {
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "payments",
                    "id" to 905,
                    "local_uuid" to "standalone-payment",
                    "amount" to 50.0,
                    "payment_date" to "2026-09-25",
                    "payment_method" to "cash",
                    "revenue_type" to "other",
                    "last_modified" to 601L
                )
            )
        )
        assertEquals(1, report.applied)
        assertNull(db.paymentsDao().getByLocalUuid("standalone-payment")!!.bookingLocalId)
    }

    @Test
    fun paymentInsertPersistsAndUploadsBookingUuidCache() = runBlocking {
        val bookingId = editTestBooking("PAYMENT-INSERT-1")
        val booking = db.bookingsDao().getById(bookingId)!!
        val payments = editTestPaymentsRepository()
        val paymentId = payments.insert(
            com.marina.marina.domain.model.Payment(
                bookingLocalId = bookingId,
                roomNumber = "PAYMENT-INSERT-1",
                amount = 75.0,
                paymentMethod = "cash",
                revenueType = "room"
            )
        )
        val payment = db.paymentsDao().getById(paymentId)!!
        assertEquals(booking.localUuid, payment.bookingUuidCache)
        val pushed = db.outboxDao().getPendingPrimary().first()
            .map { PushWireContract.buildOperation(it, "test-device") }
            .single { it.entity == "payments" && it.data["local_uuid"] == payment.localUuid }
        assertEquals("create", pushed.operation)
        assertEquals(booking.localUuid, pushed.data["booking_uuid_cache"])
    }

    @Test
    fun legacyPaymentBackfillUsesLocalBookingFkAndQueuesUuidPatch() = runBlocking {
        val bookingId = editTestBooking("PAYMENT-BACKFILL-1")
        val booking = db.bookingsDao().getById(bookingId)!!
        val localUuid = "legacy-payment-without-booking-uuid"
        val paymentId = db.paymentsDao().insert(
            com.marina.marina.data.local.entity.PaymentEntity(
                bookingLocalId = bookingId,
                amount = 120.0,
                paymentDate = "2026-10-03",
                paymentMethod = "cash",
                revenueType = "room",
                localUuid = localUuid
            )
        )
        val context = ApplicationProvider.getApplicationContext<Context>()
        val service = com.marina.marina.data.sync.BookingChildUuidBackfillService(
            db,
            db.bookingNightsDao(),
            db.bookingNotesDao(),
            db.paymentsDao(),
            db.debtsDao(),
            outboxRepository(),
            EncryptedSharedPreferencesManager(context)
        )

        assertEquals(1, service.backfillPayments())
        assertEquals(booking.localUuid, db.paymentsDao().getById(paymentId)!!.bookingUuidCache)
        val pushed = db.outboxDao().getPendingPrimary().first()
            .map { PushWireContract.buildOperation(it, "test-device") }
            .single { it.entity == "payments" && it.data["local_uuid"] == localUuid }
        assertEquals("update", pushed.operation)
        assertEquals(booking.localUuid, pushed.data["booking_uuid_cache"])
        assertTrue("booking_local_id" !in pushed.data)
        assertEquals(0, service.backfillPayments())
    }

    // ─── 6) الحذف البعيد يفوز على تعديل محلي أحدث ويحفظ بيانات الصف ───

    @Test
    fun remoteTombstoneWinsWithoutReplacingNewerLocalBusinessFields() = runBlocking {
        val localId = db.roomsDao().insert(
            RoomEntity(
                roomNumber = "T-101",
                type = "single",
                price = 250.0,
                status = "occupied",
                requiresMaintenance = true,
                localUuid = "room-delete-wins",
                updatedAt = 2_000L,
                lastModified = 2_000L
            )
        )

        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "rooms",
                    "id" to 451,
                    "local_uuid" to "room-delete-wins",
                    "room_number" to "T-101",
                    "type" to "single",
                    "price" to 100.0,
                    "status" to "available",
                    "cleaning_status" to "clean",
                    "requires_maintenance" to 0,
                    "created_at" to 500L,
                    "updated_at" to 1_000L,
                    "deleted_at" to 900L,
                    "last_modified" to 1_000L,
                    "version" to 2
                )
            )
        )

        assertEquals(1, report.applied)
        val saved = db.roomsDao().getByLocalUuid("room-delete-wins")!!
        assertEquals(localId, saved.id)
        assertEquals(250.0, saved.price, 0.001)
        assertEquals("occupied", saved.status)
        assertTrue(saved.requiresMaintenance)
        assertEquals(900L, saved.deletedAt)
        assertEquals(1_000L, saved.updatedAt)
        assertEquals(1_000L, saved.lastModified)
    }

    // ─── 7) رد Worker opStatus=deleted يُختم محلياً حتى في push-only ───

    @Test
    fun serverDeleteDispositionTombstonesLocalRowIdempotently() = runBlocking {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "T-102",
                type = "double",
                price = 180.0,
                status = "available",
                localUuid = "room-local-server-delete"
            )
        )

        assertTrue(registry.tombstoneLocalRecord("rooms", "room-local-server-delete"))
        val firstStamp = db.roomsDao().getByLocalUuid("room-local-server-delete")!!.deletedAt
        assertTrue(firstStamp != null)
        assertTrue(registry.tombstoneLocalRecord("rooms", "room-local-server-delete"))
        val saved = db.roomsDao().getByLocalUuid("room-local-server-delete")!!
        assertEquals(firstStamp, saved.deletedAt)
        assertEquals(180.0, saved.price, 0.001)
    }

    private fun derivedRefresh() = com.marina.marina.data.repository.BookingDerivedRefreshService(
        db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(), db.bookingNightsDao(),
        com.marina.marina.data.repository.EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(), db.paymentsDao(),
            db.bookingPriceAdjustmentsDao(), outboxRepository()
        ),
        outboxRepository()
    )

    private fun editTestBookingsRepository() = com.marina.marina.data.repository.BookingsRepositoryImpl(
        db, db.bookingsDao(), outboxRepository(), derivedRefresh()
    )

    private fun editTestPaymentsRepository() = com.marina.marina.data.repository.PaymentsRepositoryImpl(
        db.paymentsDao(), db.paymentVoidsDao(), outboxRepository(), db, editTestBookingsRepository(),
        UserSessionManager()
    )

    private suspend fun editTestBooking(room: String = "EDIT-101"): Long {
        db.roomsDao().insert(RoomEntity(roomNumber = room, type = "single", price = 1000.0,
            status = "شاغرة", localUuid = "room-$room"))
        // تواريخ نسبية للوقت الحالي: البذرة القديمة (2026-10-02/03) صارت مع
        // دوران التاريخ إقامة منتهية فيمسك مسار الليالي المخزنة ولا يُعيد
        // تسعير الخصومات. الحجز نشط مع خروج فعلي مستقبلي قريب — ليلة واحدة
        // بسعر 1000 تبقى ثابتة في كل مسارات الاختبار.
        val checkin = HotelTimeEngine.hotelDayStart(System.currentTimeMillis())
        // خروج قبل حدّ 14:01 بيوم كامل ودقيقة — عقد nightsWithCutoff:
        // ليلة واحدة بالضبط (checkout عند 14:01+ يضيف ليلة).
        val checkout = checkin + 24 * 3600 * 1000L - 60_000L
        return editTestBookingsRepository().insert(com.marina.marina.domain.model.Booking(
            roomNumber = room, guestName = "نفس النزيل", guestPhone = "", guestNationality = "يمني",
            checkinDate = HotelTimeEngine.formatIso(checkin),
            actualCheckout = HotelTimeEngine.formatIso(checkout),
            status = "نشط", calculatedNights = 1, expectedNights = 1
        ))
    }

    private suspend fun assertEditOutbox(
        entity: String, uuid: String, updates: Int, totalsOps: Int = 0
    ) {
        val operations = db.outboxDao().getPendingPrimary().first().filter { it.entity == entity && it.localUuid == uuid }
        // #17 coalescing: الإنشاء وكل التعديلات قبل أي إرسال تندمج في
        // صف insert واحد بالحمولة الأحدث — لا صف update لكل تعديل.
        // الاستثناء الوحيد: عملية إجماليات تعديل السعر (علامة
        // __upload_booking_totals) تبقى صفًا مستقلًا حتى لا تُطمس
        // المحسوبة عند التجميع مع تحديث لاحق بلا علامة.
        assertTrue("expected $updates coalesced edits", updates > 0)
        assertEquals(1 + totalsOps, operations.size)
        assertEquals(1, operations.count { it.op == "insert" })
        assertEquals(
            totalsOps,
            operations.count { it.payload.contains("__upload_booking_totals") }
        )
        assertEquals(operations.size, operations.map { it.idempotencyKey }.toSet().size)
    }

    @Test
    fun threeIndependentEmployeeExpensesSurviveRepeatedEditsInReports() = runBlocking {
        val employeeId = db.employeesDao().insert(EmployeeEntity(name = "موظف", basicSalary = 1000.0,
            status = "active", localUuid = "three-expenses-employee"))
        assertThreeExpenseEdits("سلفة", employeeId)
    }

    @Test
    fun threeIndependentOperationalExpensesSurviveRepeatedEditsInReports() = runBlocking {
        assertThreeExpenseEdits("تشغيلية", null)
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    private suspend fun assertThreeExpenseEdits(type: String, employeeId: Long?) {
        Dispatchers.setMain(kotlinx.coroutines.test.UnconfinedTestDispatcher())
        val store = androidx.lifecycle.ViewModelStore()
        try {
            val repository = expensesRepository()
            val ids = listOf(100.0, 100.0, 200.0).map { amount ->
                repository.insert(Expense(expenseType = type, relatedId = employeeId, amount = amount,
                    description = "نفس البيان", date = HotelTimeEngine.formatIso(System.currentTimeMillis()),
                    hotelDayKey = HotelTimeEngine.currentHotelDayKey()))
            }
            val originals = ids.map { db.expensesDao().getById(it)!! }
            assertEquals(3, originals.map { it.localUuid }.toSet().size)
            val outbox = outboxRepository()
            val report = com.marina.marina.presentation.reports.ExpensesReportViewModel(
                repository, SalaryWithdrawalsRepositoryImpl(db, db.expensesDao(), db.salaryWithdrawalsDao(), db.employeesDao(), outbox),
                com.marina.marina.data.repository.EmployeesRepositoryImpl(db.employeesDao(), outbox)
            )
            store.put("expenses", report)
            suspend fun check(amount: Double) {
                // نفس سبب awaitSettledReport: سباق قراءة حالة دورة سابقة.
                val state = awaitSettledReport(report.state) { !it.isLoading && it.totalAmount == amount + 300.0 }
                val expected = listOf(amount, 100.0, 200.0).sorted()
                assertEquals(expected, state.groups.flatMap { it.rows }.map { it.amount }.sorted())
                assertEquals(amount + 300.0, state.totalAmount, 0.0)
                assertEquals(0, state.unresolvedMirrorCount)
                val pdf = com.marina.marina.presentation.reports.expensesPdfTable(state)
                assertEquals(3, pdf.rows.size)
                assertEquals(com.marina.marina.domain.util.CurrencyFormatter.formatAmount(amount + 300.0), pdf.totalRow!![1])
                assertEquals(originals[1], db.expensesDao().getById(ids[1]))
                assertEquals(originals[2], db.expensesDao().getById(ids[2]))
                assertEquals(originals[0].localUuid, db.expensesDao().getById(ids[0])!!.localUuid)
                val mirrors = db.salaryWithdrawalsDao().getAll().first()
                assertEquals(if (employeeId == null) 0 else 3, mirrors.size)
                if (employeeId != null) assertEquals(expected, mirrors.map { it.amount }.sorted())
            }
            check(100.0)
            for (amount in listOf(175.0, 150.0, 150.0)) {
                repository.update(db.expensesDao().getById(ids[0])!!.toDomain().copy(amount = amount))
                report.fetch()
                check(amount)
            }
            assertEditOutbox("expenses", originals[0].localUuid, 3)
        } finally {
            store.clear()
            Dispatchers.resetMain()
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test
    fun threeIndependentPaymentsSurviveRepeatedEditsInPaymentAndIncomeReports() = runBlocking {
        Dispatchers.setMain(kotlinx.coroutines.test.UnconfinedTestDispatcher())
        val store = androidx.lifecycle.ViewModelStore()
        try {
            val bookingId = editTestBooking()
            val repository = editTestPaymentsRepository()
            val ids = listOf(100.0, 100.0, 200.0).map { amount ->
                repository.insert(com.marina.marina.domain.model.Payment(bookingLocalId = bookingId,
                    roomNumber = "EDIT-101", amount = amount, paymentMethod = "cash", revenueType = "room"))
            }
            val originals = ids.map { db.paymentsDao().getById(it)!! }
            assertEquals(3, originals.map { it.localUuid }.toSet().size)
            val bookings = editTestBookingsRepository()
            val report = com.marina.marina.presentation.reports.PaymentsReportViewModel(
                repository, bookings,
                com.marina.marina.data.repository.RoomsRepositoryImpl(
                    db.roomsDao(), db.bookingsDao(), outboxRepository())
            )
            store.put("payments", report)
            val outbox = outboxRepository()
            val income = com.marina.marina.presentation.reports.IncomeExpenseReportViewModel(
                repository, expensesRepository(),
                com.marina.marina.data.repository.SalaryWithdrawalsRepositoryImpl(
                    db, db.expensesDao(), db.salaryWithdrawalsDao(), db.employeesDao(), outbox),
                bookings,
                com.marina.marina.data.repository.DebtsRepositoryImpl(db.debtsDao(), db, outbox),
                com.marina.marina.data.repository.EmployeesRepositoryImpl(db.employeesDao(), outbox)
            )
            store.put("income", income)
            suspend fun check(amount: Double) {
                // انتظار تقارب لا «أول حالة غير حاملة»: fetch() غير متزامنة، وقد
                // تُقرأ حالة دورة سابقة قبل أن يبدأ التحديث (سباق رُصد في CI:
                // expected:<475.0> but was:<400.0>). الانتظار على القيمة
                // المتوقعة نفسها يُبقي الاختبار يفشل إن لم يُعكس التعديل أبداً.
                val state = awaitSettledReport(report.state) { !it.isLoading && it.totalAll == amount + 300.0 }
                assertEquals(listOf(amount, 100.0, 200.0).sorted(), state.rows.map { it.payment.amount }.sorted())
                assertEquals(amount + 300.0, state.totalAll, 0.0)
                assertEquals(originals.map { it.localUuid }.toSet(), state.rows.map { it.payment.localUuid }.toSet())
                val incomeState = awaitSettledReport(income.state) { !it.isLoading && it.incomeTotal == amount + 300.0 }
                assertEquals(3, incomeState.entries.size)
                assertEquals(amount + 300.0, incomeState.incomeTotal, 0.0)
                assertEquals(amount + 300.0, incomeState.net, 0.0)
                assertEquals(originals[1], db.paymentsDao().getById(ids[1]))
                assertEquals(originals[2], db.paymentsDao().getById(ids[2]))
            }
            check(100.0)
            for (amount in listOf(175.0, 150.0, 150.0)) {
                repository.update(db.paymentsDao().getById(ids[0])!!.toDomain().copy(amount = amount))
                report.fetch()
                income.fetch()
                check(amount)
            }
            assertEditOutbox("payments", originals[0].localUuid, 3)
        } finally {
            store.clear()
            Dispatchers.resetMain()
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test
    fun paymentEditRefreshesRemainingInReportWithoutReopeningBooking() = runBlocking {
        Dispatchers.setMain(kotlinx.coroutines.test.UnconfinedTestDispatcher())
        val store = androidx.lifecycle.ViewModelStore()
        try {
            val bookingId = editTestBooking()
            val bookings = editTestBookingsRepository()
            val payments = editTestPaymentsRepository()
            val first = payments.insert(com.marina.marina.domain.model.Payment(bookingLocalId = bookingId,
                roomNumber = "EDIT-101", amount = 100.0, paymentMethod = "cash", revenueType = "room"))
            payments.insert(com.marina.marina.domain.model.Payment(bookingLocalId = bookingId,
                roomNumber = "EDIT-101", amount = 200.0, paymentMethod = "cash", revenueType = "room"))
            // Establish a correct initial cache, then edit only the payment.
            bookings.update(bookings.getById(bookingId)!!)
            val report = com.marina.marina.presentation.reports.PaymentsReportViewModel(
                payments, bookings,
                com.marina.marina.data.repository.RoomsRepositoryImpl(
                    db.roomsDao(), db.bookingsDao(), outboxRepository())
            )
            store.put("payments", report)
            val before = awaitSettledReport(report.state) { !it.isLoading && it.totalDue == 1000.0 }
            assertEquals(1000.0, before.totalDue, 0.0)
            assertEquals(300.0, before.totalAll, 0.0)
            assertEquals(700.0, before.totalRemaining, 0.0)
            payments.update(db.paymentsDao().getById(first)!!.toDomain().copy(amount = 150.0))
            report.fetch()
            val after = awaitSettledReport(report.state) { !it.isLoading && it.totalAll == 350.0 }
            assertEquals(2, after.rows.size)
            assertEquals(350.0, after.totalAll, 0.0)
            assertEquals("Remaining must reflect the edited payment, not stale booking cache", 650.0, after.totalRemaining, 0.0)
        } finally {
            store.clear()
            Dispatchers.resetMain()
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test
    fun bookingEditsKeepIndependentBookingsAndLatestTotalsInGuestReport() = runBlocking {
        Dispatchers.setMain(kotlinx.coroutines.test.UnconfinedTestDispatcher())
        val store = androidx.lifecycle.ViewModelStore()
        try {
            val first = editTestBooking("EDIT-101")
            val second = editTestBooking("EDIT-102")
            val bookings = editTestBookingsRepository()
            val original = bookings.getById(first)!!
            val independent = bookings.getById(second)!!
            val report = com.marina.marina.presentation.reports.GuestDetailReportViewModel(
                bookings, editTestPaymentsRepository(), com.marina.marina.data.repository.RoomsRepositoryImpl(
                    db.roomsDao(), db.bookingsDao(), outboxRepository()),
                com.marina.marina.data.repository.EnhancedBookingCalculationService(
                    db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(), db.paymentsDao(),
                    db.bookingPriceAdjustmentsDao(), outboxRepository())
            )
            store.put("guests", report)
            report.setShowOnlyActive(false)
            withTimeout(10_000) { report.state.first { !it.isLoading && it.rows.size == 2 } }
            // الخصم الإرثي للعرض والحساب فقط: تغييره من مسار التعديل
            // العادي يُرفض، وتعديل الاسم/الملاحظات يبقى مستقلاً لكل حجز.
            try {
                bookings.update(bookings.getById(first)!!.copy(discount = 100.0, discountType = "total"))
                org.junit.Assert.fail("كان يجب رفض تغيير الخصم الإرثي")
            } catch (expected: IllegalStateException) {
            }
            for (name in listOf("اسم معدل", "اسم معدل ثانٍ", "اسم معدل ثانٍ")) {
                bookings.update(bookings.getById(first)!!.copy(guestName = name, notes = "تعديل"))
                val state = withTimeout(10_000) { report.state.first {
                    !it.isLoading && it.rows.any { row -> row.booking.id == first && row.booking.guestName == name }
                } }
                assertEquals(2, state.rows.size)
                assertEquals(original.localUuid, state.rows.single { it.booking.id == first }.booking.localUuid)
                assertEquals(independent, state.rows.single { it.booking.id == second }.booking)
                report.recalcTotals(state.rows)
                assertEquals(2000.0, report.state.value.totalDue, 0.0)
                assertEquals(2000.0, report.state.value.totalRemaining, 0.0)
            }
            assertEditOutbox("bookings", original.localUuid, 3, totalsOps = 0)
        } finally {
            store.clear()
            Dispatchers.resetMain()
        }
    }

    @Test
    fun bookingDateEditRecomputesDueOnFirstSaveWithoutDuplicateBooking() = runBlocking {
        // ✅ عقد Dart (bookings_repository.dart l.180-203): الخروج الفعلي
        // يُسجَّل مرة واحدة — «الخروج الأول» (actualCheckout من فراغ) يجبر
        // إعادة البناء الكاملة (forceRebuild) كي تُسعَّر الإقامة للّيالي
        // الفعلية. والخروج الفعلي المستقبلي يُقصّ إلى لحظة الحساب في
        // `_resolveDateRange` — فالليلتان الحتميتان بخروج في الماضي.
        db.roomsDao().insert(RoomEntity(roomNumber = "EDIT-DATE", type = "single",
            price = 1000.0, status = "شاغرة", localUuid = "room-EDIT-DATE"))
        val bookings = editTestBookingsRepository()
        val daysAgo = HotelTimeEngine.hotelDayStart(System.currentTimeMillis()) - 2 * 24 * 3600 * 1000L
        val id = bookings.insert(com.marina.marina.domain.model.Booking(
            roomNumber = "EDIT-DATE", guestName = "نفس النزيل", guestPhone = "",
            guestNationality = "يمني", checkinDate = HotelTimeEngine.formatIso(daysAgo),
            actualCheckout = null, status = "نشط", calculatedNights = 3, expectedNights = 3
        ))
        val original = bookings.getById(id)!!
        assertEquals("إقامة سارية منذ يومين تُحسب 3 ليالٍ حتى الآن", 3000.0, original.totalDueCached, 0.0)
        bookings.update(original.copy(
            // الخروج الأول: اليوم 14:00:59 — ليلتان بالضبط (عقد 14:01).
            actualCheckout = HotelTimeEngine.formatIso(
                HotelTimeEngine.hotelDayStart(System.currentTimeMillis()) - 60_000L
            ),
            expectedNights = 2
        ))
        val updated = bookings.getById(id)!!
        assertEquals(1, bookings.getAll().first().size)
        assertEquals(original.localUuid, updated.localUuid)
        assertEquals(2, updated.calculatedNights)
        assertEquals("Two nights must be reflected on the first checkout, not only a later save", 2000.0, updated.totalDueCached, 0.0)
        assertEquals(2000.0, updated.remainingBalanceCached, 0.0)
    }

    @Test
    fun paymentEditRollsBackPaymentCacheAndOutboxWhenCacheWriteFails() = runBlocking {
        val bookingId = editTestBooking()
        val payments = editTestPaymentsRepository()
        val id = payments.insert(com.marina.marina.domain.model.Payment(bookingLocalId = bookingId,
            amount = 100.0, paymentMethod = "cash", revenueType = "room"))
        val bookings = editTestBookingsRepository()
        bookings.update(bookings.getById(bookingId)!!)
        val beforePayment = db.paymentsDao().getById(id)!!
        val beforeBooking = db.bookingsDao().getById(bookingId)!!
        val beforeOutbox = db.outboxDao().getPendingPrimary().first()
        db.openHelper.writableDatabase.execSQL(
            "CREATE TRIGGER reject_cache BEFORE UPDATE OF total_paid_cached ON bookings " +
                "BEGIN SELECT RAISE(ABORT, 'cache write failure'); END"
        )
        try {
            val result = runCatching { payments.update(beforePayment.toDomain().copy(amount = 150.0)) }
            assertTrue(result.isFailure)
            assertEquals(beforePayment, db.paymentsDao().getById(id))
            assertEquals(beforeBooking, db.bookingsDao().getById(bookingId))
            assertEquals(beforeOutbox, db.outboxDao().getPendingPrimary().first())
        } finally {
            db.openHelper.writableDatabase.execSQL("DROP TRIGGER reject_cache")
        }
    }

    @Test
    fun movedPaymentRefreshesBothBookingsPreservingIdentityAndSyncMetadata() = runBlocking {
        val firstBooking = editTestBooking("MOVE-101")
        val secondBooking = editTestBooking("MOVE-102")
        val payments = editTestPaymentsRepository()
        val id = payments.insert(com.marina.marina.domain.model.Payment(bookingLocalId = firstBooking,
            roomNumber = "MOVE-101", amount = 100.0, paymentMethod = "cash", revenueType = "room"))
        payments.insert(com.marina.marina.domain.model.Payment(bookingLocalId = secondBooking,
            roomNumber = "MOVE-102", amount = 200.0, paymentMethod = "cash", revenueType = "room"))
        val bookings = editTestBookingsRepository()
        for (bookingId in listOf(firstBooking, secondBooking)) bookings.update(bookings.getById(bookingId)!!)
        val beforeFirst = db.bookingsDao().getById(firstBooking)!!
        val beforeSecond = db.bookingsDao().getById(secondBooking)!!
        val before = db.paymentsDao().getById(id)!!.copy(
            bookingUuidCache = beforeFirst.localUuid, serverPaymentId = 123,
            vectorClock = "{\"device-a\":7}", origin = "remote", deviceId = "device-a",
            linkedDebtUuid = "retained-debt-reference", syncTimestamp = 1234L
        )
        db.paymentsDao().update(before)
        SyncPreferences(EncryptedSharedPreferencesManager(
            ApplicationProvider.getApplicationContext<Context>())).saveDeviceId("device-b")
        val bookingOutbox = db.outboxDao().getPendingPrimary().first().filter { it.entity == "bookings" }
        payments.update(before.toDomain().copy(bookingLocalId = secondBooking, roomNumber = "MOVE-102",
            amount = 150.0, localUuid = "must-not-create-new-identity"))
        val after = db.paymentsDao().getById(id)!!
        assertEquals(before.localUuid, after.localUuid)
        assertEquals(beforeSecond.localUuid, after.bookingUuidCache)
        assertEquals(before.serverPaymentId, after.serverPaymentId)
        // ✅ فجوة #19: النقل تعديل محلي يرفع عدّاد هذا الجهاز في
        // الساعة ويُحفظ في الصف؛ هوية الجهاز مزروعة أدناه قبل النقل.
        assertEquals("{\"device-a\":7,\"device-b\":1}", after.vectorClock)
        assertEquals(before.deviceId, after.deviceId)
        assertEquals(before.origin, after.origin)
        assertEquals(before.linkedDebtUuid, after.linkedDebtUuid)
        assertEquals(before.syncTimestamp, after.syncTimestamp)
        val paymentPush = db.outboxDao().getPendingPrimary().first()
            .map { PushWireContract.buildOperation(it, "test-device") }
            // #17: تعديل دفعة لم يُرسل إنشاؤها بعد يُجمَّع في create واحد.
            .single { it.entity == "payments" && it.data["local_uuid"] == before.localUuid && it.operation == "create" }
        assertEquals(beforeSecond.localUuid, paymentPush.data["booking_uuid_cache"])
        assertEquals(2, db.paymentsDao().getAllOnce().size)
        // Derived stay fields (stayDurationIso/lastNightEpoch/…) are
        // recomputed from the wall clock during the payment update, so a
        // whole-entity equality flakes when a second ticks over. Assert the
        // financial refresh and identity this test actually covers.
        val afterFirst = db.bookingsDao().getById(firstBooking)!!
        assertEquals(beforeFirst.localUuid, afterFirst.localUuid)
        assertEquals(0.0, afterFirst.totalPaidCached, 0.0)
        assertEquals(1000.0, afterFirst.remainingBalanceCached, 0.0)
        val afterSecond = db.bookingsDao().getById(secondBooking)!!
        assertEquals(beforeSecond.localUuid, afterSecond.localUuid)
        assertEquals(350.0, afterSecond.totalPaidCached, 0.0)
        assertEquals(650.0, afterSecond.remainingBalanceCached, 0.0)
        assertEquals(bookingOutbox, db.outboxDao().getPendingPrimary().first().filter { it.entity == "bookings" })
        assertEditOutbox("payments", before.localUuid, 1)
    }

    @Test
    fun installmentDescriptionEditPreservesKindTotalsMirrorAndWirePayload() = runBlocking {
        val employeeId = db.employeesDao().insert(EmployeeEntity(
            name = "Fixture", basicSalary = 1000.0, status = "active", localUuid = "kind-employee"))
        val repository = expensesRepository()
        val id = repository.insert(Expense(expenseType = "خصم من الراتب", relatedId = employeeId,
            amount = 100.0, description = "قسط سلفة أكتوبر", isAutoGenerated = true))
        val before = db.expensesDao().getById(id)!!.toDomain()
        assertEquals("salary_installment", before.expenseKind)
        repository.update(before.copy(description = "تصحيح الوصف بلا كلمات مالية"))
        val after = db.expensesDao().getById(id)!!.toDomain()
        assertEquals("salary_installment", after.expenseKind)
        val employee = db.employeesDao().getByIdIncludingDeleted(employeeId)!!.toDomain()
        val totals = com.marina.marina.domain.util.SalaryEntitlementCalculator.calculateEmployeeEntitlement(employee, listOf(after))
        assertEquals(100.0, totals.installmentsPaid, 0.0)
        assertEquals(0.0, totals.totalDeductions, 0.0)
        assertEquals(1, db.salaryWithdrawalsDao().getByExpenseUuid(after.localUuid).size)
        val rows = db.outboxDao().getPendingPrimary().first().filter { it.entity == "expenses" }
        assertTrue(rows.isNotEmpty())
        // Domain-object payloads retain Gson's camelCase keys until the wire adapter.
        val fullExpenseWrites = rows.filter { it.payload.contains("\"expenseType\"") }
        assertTrue(fullExpenseWrites.isNotEmpty())
        fullExpenseWrites.forEach {
            assertEquals("salary_installment", PushWireContract.buildOperation(it, "device-A").data["expense_kind"])
        }
    }

    @Test
    fun pullPreservesKindAcrossDevicesAndRejectsUnknownKinds() = runBlocking {
        val localId = db.employeesDao().insert(EmployeeEntity(id = 81,
            name = "Local", basicSalary = 1000.0, status = "active", localUuid = "same-employee"))
        val record = mapOf<String, Any>("_entity" to "expenses", "local_uuid" to "remote-kind",
            "employee_uuid" to "same-employee", "related_id" to 7,
            "expense_type" to "خصم من الراتب", "expense_kind" to "salary_installment",
            "description" to "edited remote note", "is_auto_generated" to 1,
            "amount" to 50.0, "date" to "2026-10-01", "last_modified" to 100L)
        assertEquals(1, registry.ingestPage(listOf(record)).applied)
        val row = db.expensesDao().getByLocalUuid("remote-kind")!!
        assertEquals(localId, row.relatedId)
        assertEquals("salary_installment", row.expenseKind)
        assertTrue(row.isAutoGenerated)
        val report = registry.ingestPage(listOf(record + mapOf("local_uuid" to "invalid-kind", "expense_kind" to "arbitrary")))
        assertTrue(report.hasFailures)
        assertNull(db.expensesDao().getByLocalUuid("invalid-kind"))
        assertTrue(db.syncQuarantineDao().getAll().any { it.entity == "expenses" && it.recordKey == "uuid:invalid-kind" })
    }

    @Test
    fun oldWorkerPayloadCannotEraseAnAlreadyStoredKind() = runBlocking {
        db.expensesDao().insert(ExpenseEntity(expenseType = "خصم من الراتب", expenseKind = "salary_installment",
            description = "original", amount = 50.0, date = "2026-10-01", localUuid = "known-kind"))
        val report = registry.ingestPage(listOf(mapOf("_entity" to "expenses", "local_uuid" to "known-kind",
            "expense_type" to "خصم من الراتب", "description" to "edited", "amount" to 50.0,
            "date" to "2026-10-01", "last_modified" to 200L)))
        assertEquals(1, report.applied)
        assertEquals("salary_installment", db.expensesDao().getByLocalUuid("known-kind")!!.expenseKind)
    }

    @Test
    fun invalidKindLocalInsertDoesNotWriteExpenseMirrorOrOutbox() = runBlocking {
        try { expensesRepository().insert(Expense(expenseType = "مشتريات", expenseKind = "invalid")); error("must reject") }
        catch (_: IllegalArgumentException) { }
        assertTrue(db.expensesDao().getAllOnce().isEmpty())
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
    }

    private fun expensesRepository(): ExpensesRepositoryImpl {
        val outbox = outboxRepository()
        val withdrawals = SalaryWithdrawalsRepositoryImpl(
            db, db.expensesDao(), db.salaryWithdrawalsDao(), db.employeesDao(), outbox
        )
        return ExpensesRepositoryImpl(db, withdrawals, db.expensesDao(), db.employeesDao(), outbox)
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test
    fun editingEmployeeExpenseRepeatedlyCountsUpdatedAmountOnceInReportAndPdf() = runBlocking {
        kotlinx.coroutines.Dispatchers.setMain(kotlinx.coroutines.test.UnconfinedTestDispatcher())
        val store = androidx.lifecycle.ViewModelStore()
        try {
            val employeeId = db.employeesDao().insert(EmployeeEntity(
                name = "موظف الاختبار", basicSalary = 1000.0, status = "active", localUuid = "report-employee"
            ))
            val repository = expensesRepository()
            val id = repository.insert(Expense(expenseType = "سلفة", relatedId = employeeId, amount = 100.0))
            val original = db.expensesDao().getById(id)!!.toDomain()
            val mirrorUuid = db.salaryWithdrawalsDao().getByExpenseUuid(original.localUuid).single().localUuid
            val outbox = outboxRepository()
            val withdrawals = SalaryWithdrawalsRepositoryImpl(
                db, db.expensesDao(), db.salaryWithdrawalsDao(), db.employeesDao(), outbox
            )
            val report = com.marina.marina.presentation.reports.ExpensesReportViewModel(
                repository, withdrawals,
                com.marina.marina.data.repository.EmployeesRepositoryImpl(db.employeesDao(), outbox)
            )
            store.put("report", report)
            suspend fun assertReport(amount: Double, independent: Double = 0.0) {
                // نفس سبب awaitSettledReport: سباق قراءة حالة دورة سابقة.
                val state = awaitSettledReport(report.state) { !it.isLoading && it.totalAmount == amount + independent }
                val rows = state.groups.flatMap { it.rows }
                assertEquals(if (independent == 0.0) 1 else 2, rows.size)
                assertEquals(amount, rows.single { !it.isSalaryWithdrawal }.amount, 0.0)
                assertEquals(amount + independent, state.totalAmount, 0.0)
                assertEquals(amount + independent, state.salaryTotal, 0.0)
                assertEquals(0, state.unresolvedMirrorCount)
                val pdf = com.marina.marina.presentation.reports.expensesPdfTable(state)
                assertEquals(rows.size, pdf.rows.size)
                assertEquals(com.marina.marina.domain.util.CurrencyFormatter.formatAmount(amount), pdf.rows.first { it[2] == "سلفة" }[1])
                assertEquals(com.marina.marina.domain.util.CurrencyFormatter.formatAmount(amount + independent), pdf.totalRow!![1])
            }
            assertReport(100.0)
            for (amount in listOf(175.0, 250.0, 250.0)) {
                repository.update(db.expensesDao().getById(id)!!.toDomain().copy(amount = amount, description = "تعديل $amount"))
                val mirrors = db.salaryWithdrawalsDao().getByExpenseUuid(original.localUuid)
                assertEquals(1, mirrors.size)
                assertEquals(mirrorUuid, mirrors.single().localUuid)
                assertEquals(amount, mirrors.single().amount, 0.0)
                report.fetch()
                assertReport(amount)
            }
            // Equal amount/day/employee is not proof of a duplicate: keep a real independent withdrawal.
            db.salaryWithdrawalsDao().insert(SalaryWithdrawalEntity(
                employeeId = employeeId, employeeUuid = "report-employee", amount = 250.0,
                withdrawDate = System.currentTimeMillis(), hotelDayKey = original.hotelDayKey,
                localUuid = "independent-report-withdrawal", reason = "direct_withdrawal_test"
            ))
            report.fetch()
            assertReport(250.0, 250.0)
        } finally {
            store.clear()
            kotlinx.coroutines.Dispatchers.resetMain()
        }
    }

    @Test
    fun salaryExpenseWritesAndUnlinksExactlyOneUuidMirrorAtomically() = runBlocking {
        val employeeId = db.employeesDao().insert(EmployeeEntity(name = "A", basicSalary = 1000.0, status = "active", localUuid = "employee-a"))
        val employeeB = db.employeesDao().insert(EmployeeEntity(name = "B", basicSalary = 1000.0, status = "active", localUuid = "employee-b"))
        // An unrelated remote legacy reference must never be mistaken for the new local expense.
        db.salaryWithdrawalsDao().insert(SalaryWithdrawalEntity(
            employeeId = employeeId, employeeUuid = "employee-a", amount = 999.0,
            withdrawDate = 1L, localUuid = "unrelated", reason = "exp_1"
        ))
        val repository = expensesRepository()
        val id = repository.insert(Expense(
            expenseType = "سلفة", relatedId = employeeId, amount = 100.0,
            date = "2026-10-03", hotelDayKey = "2026-10-03"
        ))
        val expense = db.expensesDao().getById(id)!!.toDomain()
        val mirror = db.salaryWithdrawalsDao().getByExpenseUuid(expense.localUuid).single()
        assertEquals("employee-a", mirror.employeeUuid)
        val pending = db.outboxDao().getPendingPrimary().first()
        // #17: رابط withdrawal_uuid العكسي يُجمَّع في صف إنشاء
        // المصروف نفسه — صفان فقط (مصروف + سحب) بحمولة مدمجة.
        assertEquals(2, pending.size)
        assertEquals(1, pending.count { it.entity == "expenses" && it.op == "insert" && it.payload.contains("\"withdrawal_uuid\"") })
        val wire = pending.map { PushWireContract.buildOperation(it, "device") }
        assertEquals(expense.localUuid, wire.single { it.entity == "salary_withdrawals" }.data["expense_uuid"])

        repository.update(expense.copy(relatedId = employeeB, employeeUuid = "employee-b", amount = 150.0))
        val updated = db.salaryWithdrawalsDao().getByExpenseUuid(expense.localUuid).single()
        assertEquals(mirror.localUuid, updated.localUuid)
        assertEquals("employee-b", updated.employeeUuid)
        assertEquals(150.0, updated.amount, 0.0)
        repository.update(db.expensesDao().getById(id)!!.toDomain().copy(expenseType = "تشغيلية"))
        assertTrue(db.salaryWithdrawalsDao().getByLocalUuid(mirror.localUuid)!!.deletedAt != null)
        assertNull(db.salaryWithdrawalsDao().getByLocalUuid("unrelated")!!.deletedAt)
        assertNull(db.expensesDao().getById(id)!!.relatedId)
        val beforeRetryCount = db.outboxDao().getPendingPrimary().first().size
        assertTrue(runCatching {
            repository.update(db.expensesDao().getById(id)!!.toDomain().copy(
                expenseType = "سلفة", relatedId = employeeB, employeeUuid = "employee-b"
            ))
        }.isFailure) // A terminal tombstone must not be resurrected via INSERT OR REPLACE.
        assertEquals("تشغيلية", db.expensesDao().getById(id)!!.expenseType)
        assertEquals(beforeRetryCount, db.outboxDao().getPendingPrimary().first().size)
        val keys = db.outboxDao().getPendingPrimary().first().map { it.idempotencyKey }
        assertEquals(keys.size, keys.toSet().size) // distinct edits must not replay the first edit's receipt
    }

    @Test
    fun legacyMirrorWithoutUuidBlocksEditAndRollsBackExpenseAndOutbox() = runBlocking {
        val employeeId = db.employeesDao().insert(EmployeeEntity(name = "A", basicSalary = 1000.0, status = "active", localUuid = "employee-a"))
        val expenseId = db.expensesDao().insert(ExpenseEntity(
            expenseType = "سلفة", relatedId = employeeId, employeeUuid = "employee-a",
            amount = 100.0, description = "old", date = "2026-10-03", localUuid = "old-expense"
        ))
        db.salaryWithdrawalsDao().insert(SalaryWithdrawalEntity(
            employeeId = employeeId, amount = 100.0, withdrawDate = 1L,
            reason = "exp_$expenseId", localUuid = "legacy-mirror", employeeUuid = null
        ))
        val repository = expensesRepository()
        val failure = runCatching { repository.update(db.expensesDao().getById(expenseId)!!.toDomain().copy(amount = 900.0)) }
        assertTrue(failure.isFailure)
        assertEquals(100.0, db.expensesDao().getById(expenseId)!!.amount, 0.0)
        assertEquals(1, db.salaryWithdrawalsDao().getAllOnce().size)
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
        assertTrue(runCatching { repository.softDelete(expenseId) }.isFailure)
        assertTrue(db.expensesDao().getById(expenseId) != null)
    }

    @Test
    fun failingMirrorInsertRollsBackNewExpenseAndItsOutbox() = runBlocking {
        val employeeId = db.employeesDao().insert(EmployeeEntity(name = "A", basicSalary = 1000.0, status = "active", localUuid = "employee-a"))
        db.openHelper.writableDatabase.execSQL(
            "CREATE TRIGGER fail_mirror BEFORE INSERT ON salary_withdrawals BEGIN SELECT RAISE(ABORT, 'injected failure'); END"
        )
        val result = runCatching {
            expensesRepository().insert(Expense(expenseType = "سلفة", relatedId = employeeId, amount = 100.0))
        }
        assertTrue(result.isFailure)
        assertTrue(db.expensesDao().getAllOnce().isEmpty())
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
    }

    @Test
    fun pendingEmployeeReassignmentSurvivesDatabaseReopen() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val name = "pending-links-regression.db"
        db.close()
        context.deleteDatabase(name)
        db = Room.databaseBuilder(context, AppDatabase::class.java, name).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK).allowMainThreadQueries().build()
        registry = newRegistry()
        try {
            val employeeId = db.employeesDao().insert(EmployeeEntity(name = "A", basicSalary = 1000.0, status = "active", localUuid = "employee-a"))
            db.expensesDao().insert(ExpenseEntity(
                expenseType = "سلفة", relatedId = employeeId, employeeUuid = "employee-a",
                amount = 100.0, description = "old", date = "2026-10-03", localUuid = "expense-move"
            ))
            val incoming = mapOf<String, Any>(
                "_entity" to "expenses", "local_uuid" to "expense-move", "employee_uuid" to "employee-b",
                "related_id" to 987L, "expense_type" to "سلفة", "amount" to 200.0,
                "description" to "new", "date" to "2026-10-03", "last_modified" to 500L
            )
            assertEquals(1, registry.ingestPage(listOf(incoming)).deferred.size)
            assertEquals(1, db.pendingSyncLinksDao().getAll().size)
            assertEquals(100.0, db.expensesDao().getByLocalUuid("expense-move")!!.amount, 0.0)
            db.close()
            db = Room.databaseBuilder(context, AppDatabase::class.java, name).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK).allowMainThreadQueries().build()
            registry = newRegistry()
            val newId = db.employeesDao().insert(EmployeeEntity(name = "B", basicSalary = 1000.0, status = "active", localUuid = "employee-b"))
            assertEquals(1, registry.retryPendingLinks().applied)
            val saved = db.expensesDao().getByLocalUuid("expense-move")!!
            assertEquals("employee-b", saved.employeeUuid)
            assertEquals(newId, saved.relatedId)
            assertEquals(200.0, saved.amount, 0.0)
            assertTrue(db.pendingSyncLinksDao().getAll().isEmpty())
        } finally {
            db.close()
            context.deleteDatabase(name)
        }
    }

    @Test
    fun foregroundStartRejectionReturnsFailureWithoutNetworkOrCursorReset() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val prefs = SyncPreferences(EncryptedSharedPreferencesManager(context))
        prefs.saveLastPullCursor(321L)
        var networkCalls = 0
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, _, _ -> networkCalls++; error("No network after denied foreground start") } as CloudflareWorkerApi
        val service = CloudflareSyncService(api, CloudflareConfig(context), prefs)
        val runner = SyncOperationRunner(CoroutineScope(SupervisorJob() + Dispatchers.IO), Dispatchers.Unconfined) {
            throw IllegalStateException("Synthetic Android background restriction")
        }
        val manager = SyncManager(OutboxRepository(db.outboxDao(), service, prefs, registry, db.syncConflictsDao()),
            service, prefs, registry, runner, derivedRefresh())
        assertEquals(-1, manager.pullOnly())
        assertEquals(-1, manager.pushOnly())
        assertEquals(-1, manager.fullPull())
        assertTrue(manager.syncNow().isError)
        assertTrue(!manager.syncState.value.isSyncing)
        assertEquals(321L, prefs.getLastPullCursor())
        assertEquals(0, networkCalls)
    }

    @Test
    fun silentBackgroundSyncNeverPublishesUiState() = runBlocking {
        // الرفع/السحب التلقائي صامت: لا isSyncing ولا رسالة تصل الواجهة
        // أثناء الدورة ولا بعدها (كان ظهورها يهز الشاشة)، بينما النتيجة
        // تعود للمستدعي كما هي. اليدوي وحده ينشر.
        val context = ApplicationProvider.getApplicationContext<Context>()
        val prefs = SyncPreferences(EncryptedSharedPreferencesManager(context))
        prefs.saveAuthToken("test-worker-token")
        prefs.saveLastPullCursor(0L)
        prefs.saveSyncEpoch("stable")
        prefs.setFullReplayPending(false)
        prefs.setTombstoneSweepDone(true)
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            check(method.name == "pull") { "Silent pull must not push: ${method.name}" }
            Proxy.newProxyInstance(Call::class.java.classLoader, arrayOf(Call::class.java)) { _, callMethod, _ ->
                check(callMethod.name == "execute")
                started.countDown()
                check(release.await(15, TimeUnit.SECONDS)) { "Test did not release pull" }
                Response.success(WorkerPullResponse(
                    changes = emptyList(), cursor = "123", epoch = "stable", hasMore = false,
                    remaining = null, errors = emptyList(), serverTime = null
                ))
            } as Call<*>
        } as CloudflareWorkerApi
        val service = CloudflareSyncService(api, CloudflareConfig(context), prefs)
        val manager = SyncManager(OutboxRepository(db.outboxDao(), service, prefs, registry, db.syncConflictsDao()),
            service, prefs, registry, SyncOperationRunner(CoroutineScope(SupervisorJob() + Dispatchers.IO), Dispatchers.Unconfined), derivedRefresh())
        val before = manager.syncState.value
        // UNDISPATCHED: حجب الخيط بالـlatch قبل بدء الطفل يجمّد الاختبار.
        val running = launch(start = CoroutineStart.UNDISPATCHED) { assertEquals(0, manager.pullOnly(silent = true)) }
        try {
            assertTrue("Pull reached network", started.await(15, TimeUnit.SECONDS))
            assertEquals(before, manager.syncState.value)
            assertFalse(manager.syncState.value.isSyncing)
        } finally {
            release.countDown()
            running.join()
        }
        assertEquals(before, manager.syncState.value)
        // رفع صامت بطابور فارغ: نتيجة صفر وحالة واجهة كما هي.
        assertEquals(0, manager.pushOnly(silent = true))
        assertEquals(before, manager.syncState.value)
        // اليدوي ينشر كالمعتاد.
        assertEquals(0, manager.pushOnly())
        assertTrue(manager.syncState.value.lastMessage.contains("لا تغييرات"))
    }

    @Test
    fun acceptedPullFinishesAfterScreenCancellationWithoutAllowingOverlap() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val prefs = SyncPreferences(EncryptedSharedPreferencesManager(context))
        prefs.saveAuthToken("test-worker-token")
        prefs.saveLastPullCursor(0L)
        prefs.saveSyncEpoch("stable")
        prefs.setFullReplayPending(false)
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            check(method.name == "pull") { "Pull-only must not push: ${method.name}" }
            Proxy.newProxyInstance(Call::class.java.classLoader, arrayOf(Call::class.java)) { _, callMethod, _ ->
                check(callMethod.name == "execute")
                started.countDown()
                check(release.await(15, TimeUnit.SECONDS)) { "Test did not release pull" }
                Response.success(WorkerPullResponse(
                    changes = emptyList(), cursor = "123", epoch = "stable", hasMore = false,
                    remaining = null, errors = emptyList(), serverTime = null
                ))
            } as Call<*>
        } as CloudflareWorkerApi
        val service = CloudflareSyncService(api, CloudflareConfig(context), prefs)
        val manager = SyncManager(OutboxRepository(db.outboxDao(), service, prefs, registry, db.syncConflictsDao()),
            service, prefs, registry, SyncOperationRunner(CoroutineScope(SupervisorJob() + Dispatchers.IO), Dispatchers.Unconfined), derivedRefresh())
        val screen = launch(start = CoroutineStart.UNDISPATCHED) { manager.pullOnly() }
        try {
            assertTrue("Pull reached network", started.await(15, TimeUnit.SECONDS))
            screen.cancelAndJoin()
            assertTrue(manager.syncState.value.isSyncing)
            assertEquals(-1, manager.pushOnly())
            assertEquals(-1, manager.fullPull())
            assertTrue(manager.syncState.value.isSyncing)
        } finally {
            release.countDown()
            screen.cancelAndJoin()
            withTimeout(15_000) { manager.syncState.first { !it.isSyncing } }
        }
        assertTrue(!manager.syncState.value.isError)
        assertEquals(123L, prefs.getLastPullCursor())
    }

    @Test
    fun epochReplayIncludesOwnRowsAcrossPageLimitAndManagerRestart() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val prefs = SyncPreferences(EncryptedSharedPreferencesManager(context))
        prefs.saveAuthToken("test-worker-token")
        prefs.saveDeviceId("device-A")
        prefs.saveLastPullCursor(999L)
        prefs.saveSyncEpoch("old")
        prefs.setFullReplayPending(false)
        prefs.setTombstoneSweepDone(true) // مسح الحذفيات له اختبار مخصص؛ لا يغيّر عدّ نداءات هذه الحالات.
        val requests = mutableListOf<Pair<Long, String?>>()
        var calls = 0
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, args ->
            check(method.name == "pull") { "Unexpected call: ${method.name}" }
            val cursor = args!![0] as Long
            val excluded = args[2] as String?
            requests.add(cursor to excluded)
            calls++
            val body = WorkerPullResponse(
                changes = emptyList(), cursor = (if (calls == 1) 999L else cursor + 1).toString(),
                epoch = "new", hasMore = calls <= 101, remaining = null, errors = emptyList(), serverTime = null
            )
            Proxy.newProxyInstance(Call::class.java.classLoader, arrayOf(Call::class.java)) { _, callMethod, _ ->
                check(callMethod.name == "execute")
                Response.success(body)
            } as Call<*>
        } as CloudflareWorkerApi
        val service = CloudflareSyncService(api, CloudflareConfig(context), prefs)
        val outbox = OutboxRepository(db.outboxDao(), service, prefs, registry, db.syncConflictsDao())
        assertEquals(0, SyncManager(outbox, service, prefs, registry, SyncOperationRunner(CoroutineScope(SupervisorJob() + Dispatchers.IO), Dispatchers.Unconfined), derivedRefresh()).pullOnly())
        assertTrue(prefs.isFullReplayPending())
        assertEquals(100L, prefs.getLastPullCursor())
        assertEquals(999L to "device-A", requests.first())
        assertTrue(requests.drop(1).all { it.second == null })
        // New manager resumes from the saved non-zero cursor WITHOUT re-enabling echo filtering.
        assertEquals(0, SyncManager(outbox, service, prefs, newRegistry(), SyncOperationRunner(CoroutineScope(SupervisorJob() + Dispatchers.IO), Dispatchers.Unconfined), derivedRefresh()).pullOnly())
        assertNull(requests.last().second)
        assertTrue(!prefs.isFullReplayPending())
        assertEquals("new", prefs.getSyncEpoch())
    }

    @Test
    fun remoteSalaryTombstoneDoesNotWaitForMissingEmployee() = runBlocking {
        db.salaryWithdrawalsDao().insert(SalaryWithdrawalEntity(
            employeeId = 777, employeeUuid = "missing-parent", amount = 100.0,
            withdrawDate = 1L, localUuid = "deleted-orphan"
        ))
        val report = registry.ingestPage(listOf(mapOf(
            "_entity" to "salary_withdrawals", "local_uuid" to "deleted-orphan",
            "employee_uuid" to "missing-parent", "deleted_at" to 500L, "updated_at" to 501L
        )))
        assertEquals(1, report.applied)
        assertEquals(500L, db.salaryWithdrawalsDao().getByLocalUuid("deleted-orphan")!!.deletedAt)
        assertTrue(db.pendingSyncLinksDao().getAll().isEmpty())
    }

    @Test
    fun staleRemoteTombstoneCannotDeleteNewerLocalUuidVersion() = runBlocking {
        db.roomsDao().insert(RoomEntity(
            roomNumber = "T-1",
            type = "single",
            price = 250.0,
            status = "available",
            localUuid = "tombstone-ordering",
            lastModified = 1_000L,
            version = 2
        ))

        val report = registry.ingestPage(listOf(mapOf(
            "_entity" to "rooms",
            "local_uuid" to "tombstone-ordering",
            "deleted_at" to 900L,
            "updated_at" to 901L,
            "last_modified" to 901L,
            "version" to 2
        )))

        assertEquals(1, report.skipped)
        val room = db.roomsDao().getByLocalUuid("tombstone-ordering")!!
        assertNull(room.deletedAt)
        assertEquals(250.0, room.price, 0.0)
    }

    @Test
    fun wrongEmployeeMirrorBlocksBothExpenseEditAndDeleteAtomically() = runBlocking {
        val employeeA = db.employeesDao().insert(EmployeeEntity(name = "A", basicSalary = 1000.0, status = "active", localUuid = "owner-a"))
        val employeeB = db.employeesDao().insert(EmployeeEntity(name = "B", basicSalary = 1000.0, status = "active", localUuid = "owner-b"))
        val id = db.expensesDao().insert(ExpenseEntity(expenseType = "سلفة", relatedId = employeeA,
            employeeUuid = "owner-a", description = "original", amount = 100.0, date = "2026-10-03", localUuid = "expense-owner"))
        db.salaryWithdrawalsDao().insert(SalaryWithdrawalEntity(employeeId = employeeB, employeeUuid = "owner-b",
            expenseUuid = "expense-owner", amount = 100.0, withdrawDate = 1L, localUuid = "wrong-owner-mirror"))
        val repository = expensesRepository()
        assertTrue(runCatching { repository.softDelete(id) }.isFailure)
        assertTrue(runCatching { repository.update(db.expensesDao().getById(id)!!.toDomain().copy(amount = 300.0)) }.isFailure)
        assertEquals(100.0, db.expensesDao().getById(id)!!.amount, 0.0)
        assertNull(db.expensesDao().getById(id)!!.deletedAt)
        assertNull(db.salaryWithdrawalsDao().getByLocalUuid("wrong-owner-mirror")!!.deletedAt)
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
    }

    @Test
    fun importedRawEmployeeIdNeverAuthorizesMirrorDeletion() = runBlocking {
        val employee = db.employeesDao().insert(EmployeeEntity(name = "A", basicSalary = 1000.0, status = "active", localUuid = "owner-a"))
        val id = db.expensesDao().insert(ExpenseEntity(expenseType = "سلفة", relatedId = employee,
            employeeUuid = null, description = "imported", amount = 100.0, date = "2026-10-03",
            localUuid = "imported-expense", origin = "cloud", serverId = 600))
        db.salaryWithdrawalsDao().insert(SalaryWithdrawalEntity(employeeId = employee, employeeUuid = "owner-a",
            expenseUuid = "imported-expense", amount = 100.0, withdrawDate = 1L, localUuid = "legacy-mirror-owner"))
        assertTrue(runCatching { expensesRepository().softDelete(id) }.isFailure)
        assertNull(db.salaryWithdrawalsDao().getByLocalUuid("legacy-mirror-owner")!!.deletedAt)
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
    }

    @Test
    fun orphanSalaryWritesRemainRetryableBeyondNormalQueueLimit() {
        // لا دفن بالمحاولات لأي كيان: internal_error عابر دائماً،
        // والرفض الدائم وحده validation_error/conflict.
        assertTrue(OutboxRepository.isTransientOpStatus("internal_error"))
        assertTrue(!OutboxRepository.isTransientOpStatus("validation_error"))
        assertTrue(!OutboxRepository.isTransientOpStatus("conflict"))
    }

    @Test
    fun localBackupManifestIncludesBothSalaryHistoryTables() {
        val keys = com.marina.marina.data.backup.LocalBackupService.BACKUP_TABLE_KEYS
        assertTrue("salary_withdrawals" in keys)
        assertTrue("salary_carry_over_logs" in keys)
        assertEquals(keys.size, keys.distinct().size)
    }

    @Test
    fun missingSalaryParentDoesNotMatchCoincidentLocalId() = runBlocking {
        val localId = db.employeesDao().insert(EmployeeEntity(name = "Unrelated", basicSalary = 1000.0,
            status = "active", localUuid = "unrelated-local-employee"))
        val result = registry.ingestPage(listOf(wireRecord("_entity" to "salary_withdrawals",
            "local_uuid" to "orphan-numeric", "employee_id" to localId, "amount" to 100,
            "withdraw_date" to "2026-10-03", "withdrawal_type" to "سلفة")))
        assertEquals(1, result.deferred.size)
        assertNull(db.salaryWithdrawalsDao().getByLocalUuid("orphan-numeric"))
        assertEquals(1, db.pendingSyncLinksDao().getAll().size)
    }


    // ─── حارس انزياح الساعة في LWW (نظير Dart M3) ───

    private fun roomSwapRecord(uuid: String, lastModified: Long, version: Int, price: Double) =
        mapOf<String, Any>(
            "_entity" to "rooms", "local_uuid" to uuid, "room_number" to "MS-1",
            "type" to "single", "price" to price, "status" to "available",
            "cleaning_status" to "clean", "last_modified" to lastModified,
            "version" to version
        )

    /**
     * جهاز ساعته متقدمة: صفّه المحلي أحدث بالطابع لكن الخادم ختم `version`
     * أعلى (دليل مستقل). Dart (M3) يمضي بالوارد في هذه الحالة بدل إسقاطه،
     * وإلا أُسقط كل وارد ضده إلى الأبد بينما مؤشر السحب يتقدم فوقه ⇒ فقد دائم.
     */
    @Test
    fun newerRemoteVersionOverridesFutureLocalStampInsteadOfStarving() = runBlocking {
        val future = SyncEpochs.nowSeconds() + 86_400L
        assertEquals(1, registry.ingestPage(listOf(
            roomSwapRecord("skew-room", lastModified = future, version = 3, price = 100.0)
        )).applied)

        val report = registry.ingestPage(listOf(
            roomSwapRecord("skew-room", lastModified = future - 3_600L, version = 4, price = 175.0)
        ))
        assertEquals("الوارد أعلى version ⇒ يُطبَّق رغم طابعه الأقدم", 1, report.applied)
        val room = requireNotNull(db.roomsDao().getByLocalUuid("skew-room"))
        assertEquals(175.0, room.price, 0.0)
        assertEquals(4, room.version)
        assertTrue("لا حجر: الوارد السليم لا يُعزل", db.syncQuarantineDao().getAll().isEmpty())
    }

    /** بلا دليل `version` أعلى: المحلي الأحدث يفوز (LWW الأساسي كما في Dart). */
    @Test
    fun futureLocalStampStillWinsWithoutHigherRemoteVersion() = runBlocking {
        val future = SyncEpochs.nowSeconds() + 86_400L
        assertEquals(1, registry.ingestPage(listOf(
            roomSwapRecord("skew-keep", lastModified = future, version = 5, price = 100.0)
        )).applied)

        val tieOrLower = registry.ingestPage(listOf(
            roomSwapRecord("skew-keep", lastModified = future - 3_600L, version = 5, price = 999.0)
        ))
        assertEquals(1, tieOrLower.skipped)
        // #19: تعادل الطابع والنسخة والساعة لا يذهب للوارد أعمى —
        // المحلي يبقى حتى يأتي دليل هيمنة/نسخة أعلى.
        val equalStamp = registry.ingestPage(listOf(
            roomSwapRecord("skew-keep", lastModified = future, version = 5, price = 250.0)
        ))
        assertEquals(1, equalStamp.skipped)
        assertEquals(100.0, requireNotNull(db.roomsDao().getByLocalUuid("skew-keep")).price, 0.0)
    }

    @Test
    fun pulledServerIdCannotReplaceDifferentLocalRoomWithSameAutoincrementId() = runBlocking {
        val now = SyncEpochs.nowSeconds()
        val localId = db.roomsDao().insert(
            RoomEntity(
                roomNumber = "LOCAL-1",
                type = "single",
                price = 100.0,
                status = "available",
                localUuid = "local-room-before-pull",
                lastModified = now,
                version = 2
            )
        )
        assertEquals(1L, localId)

        val report = registry.ingestPage(listOf(
            roomSwapRecord("server-room-with-id-one", now + 10L, 1, 250.0) + ("id" to localId)
        ))

        assertEquals(1, report.applied)
        assertEquals("local-room-before-pull", db.roomsDao().getById(localId)?.localUuid)
        val pulled = requireNotNull(db.roomsDao().getByLocalUuid("server-room-with-id-one"))
        assertTrue("Remote id must not become the local Room primary key", pulled.id != localId)
        assertEquals(localId.toInt(), pulled.serverId)
    }

    /**
     * تزامن حقيقي (عدّاد محلي 2 — لا ساعة مصفّرة أحادية=1) مع فرق جوهري
     * (السعر) يُسجَّل تعارضاً ويبقى حسم LWW كما هو.
     */
    @Test
    fun concurrentPullRecordsConflictAndKeepsExistingLwwWinnerPolicy() = runBlocking {
        val now = SyncEpochs.nowSeconds()
        val future = now + 86_400L
        assertEquals(3, registry.ingestPage(listOf(
            roomSwapRecord("concurrent-remote-wins", now, 4, 100.0) +
                ("vector_clock" to "{\"device-A\":2}"),
            roomSwapRecord("concurrent-local-wins", future, 6, 200.0) +
                ("vector_clock" to "{\"device-C\":2}"),
            roomSwapRecord("ordered-history", now, 2, 300.0) +
                ("vector_clock" to "{\"device-E\":1}")
        )).applied)

        val report = registry.ingestPage(listOf(
            roomSwapRecord("concurrent-remote-wins", now + 10L, 4, 150.0) +
                ("vector_clock" to "{\"device-B\":1}"),
            roomSwapRecord("concurrent-local-wins", future - 3_600L, 6, 999.0) +
                ("vector_clock" to "{\"device-D\":1}"),
            roomSwapRecord("ordered-history", now + 20L, 2, 350.0) +
                ("vector_clock" to "{\"device-E\":2}")
        ))

        assertEquals(2, report.applied)
        assertEquals(1, report.skipped)
        val remoteWinner = requireNotNull(db.roomsDao().getByLocalUuid("concurrent-remote-wins"))
        assertEquals(150.0, remoteWinner.price, 0.0)
        assertTrue(remoteWinner.vectorClock.contains("device-A"))
        assertTrue(remoteWinner.vectorClock.contains("device-B"))
        val localWinner = requireNotNull(db.roomsDao().getByLocalUuid("concurrent-local-wins"))
        assertEquals(200.0, localWinner.price, 0.0)
        assertEquals("{\"device-C\":2}", localWinner.vectorClock)
        assertEquals(350.0, requireNotNull(db.roomsDao().getByLocalUuid("ordered-history")).price, 0.0)

        val conflicts = db.syncConflictsDao().getAllOnce().associateBy { it.uuid }
        assertEquals(setOf("concurrent-remote-wins", "concurrent-local-wins"), conflicts.keys)
        val remoteConflict = requireNotNull(conflicts["concurrent-remote-wins"])
        assertEquals("rooms", remoteConflict.targetTable)
        assertEquals("last_write_wins", remoteConflict.resolution)
        assertEquals(0L, remoteConflict.logId)
        assertTrue(remoteConflict.localPayload.contains("device-A"))
        assertTrue(remoteConflict.remotePayload.contains("device-B"))
        assertTrue(requireNotNull(conflicts["concurrent-local-wins"]).remotePayload.contains("device-D"))

        val replay = registry.ingestPage(listOf(
            roomSwapRecord("concurrent-local-wins", future - 3_600L, 6, 999.0) +
                ("vector_clock" to "{\"device-D\":1}")
        ))
        assertEquals(1, replay.skipped)
        assertEquals(2, db.syncConflictsDao().getAllOnce().size)
    }

    /**
     * تزامن ساعتين حقيقي لكن الفروق مشتقة/وصفية فقط (حقول محسوبة وطوابع
     * ونسخة): لا يُسجَّل تعارض مرئي، ويُطبَّق الوارد الأحدث مع دمج
     * الساعتين. last_night_epoch الوارد بالميلي يُخزَّن ثوانٍ.
     */
    @Test
    fun derivedOnlyConcurrentPullDoesNotRecordConflict() = runBlocking {
        val now = SyncEpochs.nowSeconds()
        db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "777",
                guestNationality = "يمني",
                checkinDate = "2026-01-01T14:01:00",
                checkoutDate = "2026-01-03T14:01:00",
                status = "نشط", discount = 10.0, expectedNights = 2,
                calculatedNights = 2, totalNightsCached = 2,
                lastNightEpoch = 1_767_225_660, totalDueCached = 200.0,
                hotelDayCheckin = "2026-01-01", hotelDayCheckout = "2026-01-03",
                localUuid = "derived-only-booking",
                createdAt = now - 100L, updatedAt = now - 100L,
                lastModified = now - 100L, version = 2,
                origin = "local", deviceId = "devA",
                vectorClock = "{\"devA\":2}"
            )
        )

        val report = registry.ingestPage(listOf(
            mapOf<String, Any>(
                "_entity" to "bookings",
                "local_uuid" to "derived-only-booking",
                "room_number" to "101", "guest_name" to "ضيف",
                "guest_phone" to "777", "guest_nationality" to "يمني",
                "guest_id_type" to "بطاقة شخصية", "guest_id_number" to "",
                "checkin_date" to "2026-01-01T14:01:00",
                "checkout_date" to "2026-01-03T14:01:00",
                "status" to "نشط", "discount" to 10.0,
                "discount_type" to "per_night", "expected_nights" to 2,
                // فروق مشتقة فقط:
                "calculated_nights" to 5, "total_nights_cached" to 5,
                "total_due_cached" to 999.0, "total_paid_cached" to 50.0,
                "remaining_balance_cached" to 949.0, "is_fully_paid" to 0,
                "is_overdue" to 1, "needs_checkout_review" to 1,
                "stay_duration_iso" to "x/y",
                "last_night_epoch" to 1_767_225_660_000L,
                "hotel_day_checkin" to "2025-12-31",
                "hotel_day_checkout" to "2026-01-05",
                // وفروق وصفية فقط:
                "created_at" to now - 100L, "updated_at" to now,
                "last_modified" to now, "version" to 9,
                "origin" to "dart", "device_id" to "devB",
                "sync_timestamp" to now, "server_id" to 42,
                "idempotency_key" to "key-b",
                "vector_clock" to "{\"devB\":3}"
            )
        ))

        assertEquals(1, report.applied)
        assertTrue(
            "مشتق/وصفي فقط لا يُسجَّل تعارضاً",
            db.syncConflictsDao().getAllOnce().isEmpty()
        )
        val stored = requireNotNull(db.bookingsDao().getByLocalUuid("derived-only-booking"))
        assertEquals("ضيف", stored.guestName)
        assertEquals(1_767_225_660, stored.lastNightEpoch)
        assertTrue(stored.vectorClock.contains("devA"))
        assertTrue(stored.vectorClock.contains("devB"))
    }

    /**
     * ساعة محلية مصفّرة {cf_dev:1} مقابل تاريخ Dart خادمي: تاريخ مفقود
     * لا تزامن وهمي — اعتماد الخادم ودمج الساعتين دون تسجيل، حتى لو
     * الطابع/النسخة المحليان أعلى (LWW لا يحسم ضد تاريخ مفقود).
     */
    @Test
    fun zeroedLocalClockAdoptsServerWithoutRecordingConflict() = runBlocking {
        val now = SyncEpochs.nowSeconds()
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "MS-1", type = "single", price = 100.0,
                status = "available", cleaningStatus = "clean",
                localUuid = "zeroed-room",
                createdAt = now, updatedAt = now + 86_400L,
                lastModified = now + 86_400L, version = 9,
                vectorClock = "{\"cf_dev\":1}"
            )
        )

        val report = registry.ingestPage(listOf(
            roomSwapRecord("zeroed-room", lastModified = now, version = 2, price = 150.0) +
                ("vector_clock" to "{\"dart-a\":5,\"dart-b\":2}")
        ))

        assertEquals(1, report.applied)
        assertTrue(
            "ساعة مصفّرة لا تُسجَّل تعارضاً",
            db.syncConflictsDao().getAllOnce().isEmpty()
        )
        val stored = requireNotNull(db.roomsDao().getByLocalUuid("zeroed-room"))
        assertEquals(150.0, stored.price, 0.0)
        assertTrue(stored.vectorClock.contains("cf_dev"))
        assertTrue(stored.vectorClock.contains("dart-a"))
        assertTrue(stored.vectorClock.contains("dart-b"))
    }

    /**
     * الطابع المسموم بالميلي (بناء قديم، قبل إصلاح الوحدة) على السلك: يُطبَّع
     * إلى ثوانٍ قبل قرار LWW — نظير `SyncEpochs.toSeconds` في شرط المقارنة.
     */
    @Test
    fun millisInflatedRemoteStampIsNormalizedBeforeLwwDecision() = runBlocking {
        val nowSeconds = SyncEpochs.nowSeconds()
        assertEquals(1, registry.ingestPage(listOf(
            roomSwapRecord("ms-room", lastModified = nowSeconds - 60L, version = 2, price = 100.0)
        )).applied)

        // طابع بالميلي = نفس اللحظة (nowSeconds * 1000) — لا يجوز أن يفوز
        // بوصفه «أحدث» ثم يُخزَّن بالثواني كما هو بعد التطبيع.
        val report = registry.ingestPage(listOf(
            roomSwapRecord("ms-room", lastModified = (nowSeconds + 120L) * 1_000L, version = 3, price = 320.0)
        ))
        assertEquals(1, report.applied)
        val room = requireNotNull(db.roomsDao().getByLocalUuid("ms-room"))
        assertEquals(320.0, room.price, 0.0)
        assertTrue("الطابع المخزَّن يجب أن يكون ثوانٍ: ${room.lastModified}",
            room.lastModified in 1_000_000_000L..100_000_000_000L)
    }

    /**
     * انتظار **تقارب** حالة تقرير على القيمة المتوقعة بعد `fetch()`.
     *
     * السبب: `fetch()` تُحدّث الحالة على `viewModelScope` بينما الاختبار
     * يقرأ `state.first { !it.isLoading }` — وقد يقرأ حالة *دورة سابقة*
     * (isLoading=false) قبل أن يبدأ التحديث الجديد أصلاً، أو قبل أن
     * يُطبَّق نتيجته، فيسقط الاختبار عشوائياً حسب جدولة الخيوط. رُصد فعلاً
     * في CI على `threeIndependentPaymentsSurviveRepeatedEditsInPaymentAndIncomeReports`:
     * `expected:<475.0> but was:<400.0>` — أي أن تقرير الدخل قُرئ قبل
     * تطبيق تعديل الدفعة (400 = المجموع القديم).
     *
     * الانتظار هنا على القيمة نفسها لا على العلم: إن لم يُعكس التعديل
     * إطلاقاً (الانحدار الحقيقي الذي يحرسه الاختبار) ينتهي المهلة ويفشل
     * الاختبار — فلا يتحول الإصلاح إلى تخفيف للفحص.
     */
    private suspend fun <T> awaitSettledReport(
        flow: kotlinx.coroutines.flow.StateFlow<T>,
        expected: (T) -> Boolean
    ): T = withTimeout(10_000) { flow.first(expected) }

    // ─── hotel_day_ledger في نطاق المزامنة (توجيه المالك 2026-12-13 — إلغاء D8) ───

    private fun ledgerRecord(
        localUuid: String,
        dayKey: String = "2026-12-13",
        income: Double = 1000.0,
        lastModified: Long = 300L,
        serverId: Int? = 501,
        deletedAt: Long? = null
    ): Map<String, Any> {
        val base = linkedMapOf<String, Any?>(
            "_entity" to "hotel_day_ledger",
            "local_uuid" to localUuid,
            "hotel_day_key" to dayKey,
            "total_income" to income,
            "total_expenses" to 250.0,
            "pending_balances" to 120.0,
            "occupancy_rate" to 0.8,
            "status" to "draft",
            "last_modified" to lastModified,
            "deleted_at" to deletedAt
        )
        if (serverId != null) base["id"] = serverId
        return base.filterValues { it != null }.mapValues { it.value as Any }
    }

    /**
     * الرفع: upsertLedger يختم حقول المزامنة الكاملة ويسجل عملية Outbox بكيان
     * hotel_day_ledger، والهوية حتمية (UUID v5 من مفتاح اليوم)، والتحديث الثاني
     * لنفس اليوم يعيد استخدام الصف نفسه (لا صف ثانٍ ولا REPLACE يمحو server_id).
     */
    @Test
    fun ledgerUpsertStampsSyncFieldsAndEnqueuesOutboxWithDeterministicUuid() = runBlocking {
        val repository = bookingNightsRepository()

        repository.upsertLedger(
            HotelDayLedger(
                hotelDayKey = "2026-12-13",
                totalIncome = 1500.0,
                totalExpenses = 400.0,
                pendingBalances = 200.0,
                occupancyRate = 0.7
            )
        )

        val first = db.hotelDayLedgerDao().getAllOnce().single()
        val expectedUuid = IdGen.hotelDayLedgerUuid("2026-12-13")
        assertEquals(expectedUuid, first.localUuid)
        assertEquals(1500.0, first.totalIncome, 0.001)
        assertEquals("local", first.origin)
        assertEquals(1, first.version)
        assertTrue("lastModified يجب أن يكون ثوانٍ", first.lastModified in 1_000_000_000L..100_000_000_000L)
        assertEquals(first.createdAt, first.lastModified)

        val outbox = db.outboxDao().getPendingPrimary().first()
        val op = outbox.map { PushWireContract.buildOperation(it, "test-device") }
            .single { it.entity == "hotel_day_ledger" }
        assertEquals("create", op.operation)
        assertEquals(expectedUuid, op.data["local_uuid"])
        // الأرقام الصحيحة تعود Long لا Double (SyncJsonValues بلا فقدان دقة).
        assertEquals(1500.0, (op.data["total_income"] as Number).toDouble(), 0.001)
        // الحمولة الكاملة تحمل حقول الأساس (LWW على الخادم يقارن last_modified).
        assertTrue(op.data.containsKey("last_modified"))
        assertTrue(op.data.containsKey("version"))

        // تحديث ثانٍ لنفس اليوم: نفس الصف (id و server_id يبقيان)، نفس الـUUID،
        // عملية update — ولا صف ثانٍ رغم الفريد على hotel_day_key.
        repository.upsertLedger(
            HotelDayLedger(
                hotelDayKey = "2026-12-13",
                totalIncome = 1800.0,
                totalExpenses = 400.0,
                pendingBalances = 200.0,
                occupancyRate = 0.8
            )
        )
        val rows = db.hotelDayLedgerDao().getAllOnce()
        assertEquals(1, rows.size)
        val second = rows.single()
        assertEquals(first.id, second.id)
        assertEquals(expectedUuid, second.localUuid)
        assertEquals(1800.0, second.totalIncome, 0.001)
        assertEquals(2, second.version)
        val secondOp = db.outboxDao().getPendingPrimary().first()
            .map { PushWireContract.buildOperation(it, "test-device") }
            .filter { it.entity == "hotel_day_ledger" }
            .last()
        // ✅ فجوة #17: التعديل الثاني قبل أي إرسال يُجمَّع في صف
        // الإنشاء المعلّق بحمولة أحدث (1800) لا عملية update منفصلة.
        assertEquals("create", secondOp.operation)
        assertEquals(1800.0, (secondOp.data["total_income"] as Number).toDouble(), 0.001)
        assertEquals(expectedUuid, secondOp.data["local_uuid"])
    }

    /**
     * الرفع مع صفّ قديم بمعرّف عشوائي (بناء سابق قبل المزامنة): الدمج بالمفتاح
     * الطبيعي يحفظ هويته وإصداره بدل إنشاء نسخة حتمية ثانية لنفس اليوم.
     */
    @Test
    fun ledgerUpsertAdoptsLegacyRandomUuidRowForTheSameDay() = runBlocking {
        val legacy = HotelDayLedgerEntity(
            hotelDayKey = "2026-12-12",
            totalIncome = 900.0,
            localUuid = "legacy-random-uuid",
            serverId = 77,
            createdAt = 100L,
            updatedAt = 100L,
            lastModified = 100L,
            createdAtEpoch = 100L,
            lastModifiedEpoch = 100L,
            version = 3
        )
        db.hotelDayLedgerDao().insert(legacy)

        bookingNightsRepository().upsertLedger(
            HotelDayLedger(hotelDayKey = "2026-12-12", totalIncome = 1100.0)
        )

        val rows = db.hotelDayLedgerDao().getAllOnce()
        assertEquals(1, rows.size)
        val row = rows.single()
        assertEquals("legacy-random-uuid", row.localUuid)
        assertEquals(77, row.serverId)
        assertEquals(100L, row.createdAt)
        assertEquals(4, row.version)
        assertEquals(1100.0, row.totalIncome, 0.001)
    }

    /**
     * السحب: صف جديد يُطبَّق، ونسخة بـlocal_uuid مختلف لنفس اليوم تُدمج بالمفتاح
     * الطبيعي (لا صفّين)، وأقدم last_modified تُتخطى، والحذفية تُستوعب ناعمياً.
     */
    @Test
    fun ledgerPullAppliesMergesByNaturalKeyAndHonorsLwwAndTombstones() = runBlocking {
        // 1) صف جديد يُخزَّن ويُتعلم server_id الظلّي.
        assertEquals(1, registry.ingestPage(listOf(ledgerRecord("ledger-from-d1"))).applied)
        val stored = db.hotelDayLedgerDao().getByLocalUuid("ledger-from-d1")!!
        assertEquals(501, stored.serverId)
        assertEquals(1000.0, stored.totalIncome, 0.001)
        assertEquals("draft", stored.status)

        // 2) نسخة من جهاز آخر بنفس اليوم وlocal_uuid مختلف (أحدث) — تُدمج لا تُكرَّر.
        val merged = registry.ingestPage(listOf(
            ledgerRecord("ledger-other-device", income = 2000.0, lastModified = 500L, serverId = 502)
        ))
        assertEquals(1, merged.applied)
        val allAfterMerge = db.hotelDayLedgerDao().getAllOnce()
        assertEquals(1, allAfterMerge.size)
        // الهوية المحلية تُحفَظ (local_uuid الصف الأصلي)، وظلّ server_id يتتبع
        // الصف الخادمي المرجعي الأحدث — نفس عقد booking_nights.
        assertEquals("ledger-from-d1", allAfterMerge.single().localUuid)
        assertEquals(2000.0, allAfterMerge.single().totalIncome, 0.001)
        assertEquals(502, allAfterMerge.single().serverId)

        // 3) صف أقدم (last_modified أقل) — يتخطى، لا يرجع للحالة القديمة.
        assertEquals(1, registry.ingestPage(listOf(
            ledgerRecord("ledger-other-device", income = 1.0, lastModified = 100L)
        )).skipped)
        assertEquals(2000.0, db.hotelDayLedgerDao().getAllOnce().single().totalIncome, 0.001)

        // 4) حذفية من الخادم — soft delete يُطبَّق.
        assertEquals(1, registry.ingestPage(listOf(
            ledgerRecord("ledger-from-d1", lastModified = 900L, deletedAt = 900L)
        )).applied)
        assertTrue(db.hotelDayLedgerDao().getByLocalUuid("ledger-from-d1")!!.deletedAt != null)
        // getAllOnce يستثني المحذوف؛ الصف محفوظ ناعمياً فقط.
        assertTrue(db.hotelDayLedgerDao().getAllOnce().isEmpty())
    }

    /** بصمة أعمدة سجل اليوم تعمل حين يغيب وسم `_entity` (نشر Worker أقدم). */
    @Test
    fun ledgerRecordWithoutEntityTagIsRoutedByItsSignature() = runBlocking {
        val untagged = ledgerRecord("ledger-untagged").filterKeys { it != "_entity" }
        assertEquals(1, registry.ingestPage(listOf(untagged)).applied)
        assertTrue(db.hotelDayLedgerDao().getByLocalUuid("ledger-untagged") != null)
    }

    // ─── REPLACE لا يحذف أبناء ولا صفاً آخر (تدقيق REPLACE) ───

    /**
     * تحديث حجز وارد بسحب دلتا (الأبناء لم تتغير فلا تُعاد) يجب أن
     * يحدّث الصف في مكانه: id المحلي ثابت، والليالي والمدفوعات
     * المرتبطة رقمياً وصف outbox المعلّق تبقى كما هي. INSERT OR
     * REPLACE كان يحذف صف الحجز ويعيد إدراجه، وأي تعارض قيد فريد
     * كان يحذف صفاً آخر صامتاً.
     */
    @Test
    fun pulledBookingUpdatePreservesNightsPaymentsAndPendingOutbox() = runBlocking {
        val bookingUuid = "replace-guard-booking"
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "RG-101", guestName = "قبل التحديث",
                guestPhone = "700", guestNationality = "يمني",
                checkinDate = "2026-12-20T14:01:00", status = "نشط",
                localUuid = bookingUuid,
                createdAt = 1_000L, updatedAt = 1_000L,
                lastModified = 1_000L, version = 1
            )
        )
        val nightId = db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-12-20",
                nightStart = "2026-12-20 14:00", nightEnd = "2026-12-21 12:00",
                nightlyRate = 10_000.0, bookingUuidCache = bookingUuid,
                localUuid = "replace-guard-night",
                createdAt = 1_000L, updatedAt = 1_000L, lastModified = 1_000L
            )
        )
        val paymentId = db.paymentsDao().insert(
            com.marina.marina.data.local.entity.PaymentEntity(
                bookingLocalId = bookingId, amount = 10_000.0,
                paymentDate = "2026-12-20", paymentMethod = "cash",
                revenueType = "room", bookingUuidCache = bookingUuid,
                localUuid = "replace-guard-payment",
                createdAt = 1_000L, updatedAt = 1_000L, lastModified = 1_000L
            )
        )
        val outboxId = db.outboxDao().insert(
            com.marina.marina.data.local.entity.OutboxEntity(
                entity = "bookings", op = "update", localUuid = bookingUuid,
                payload = "{}", clientTs = 1_000L
            )
        )

        val report = registry.ingestPage(listOf(
            mapOf<String, Any>(
                "_entity" to "bookings", "id" to 777,
                "local_uuid" to bookingUuid,
                "room_number" to "RG-101", "guest_name" to "بعد التحديث",
                "guest_phone" to "700", "guest_nationality" to "يمني",
                "checkin_date" to "2026-12-20T14:01:00", "status" to "نشط",
                "created_at" to 1_000L, "updated_at" to 2_000L,
                "last_modified" to 2_000L, "version" to 2
            )
        ))

        assertEquals(1, report.applied)
        val booking = requireNotNull(db.bookingsDao().getByLocalUuid(bookingUuid))
        assertEquals("id المحلي لا يتغير بتحديث وارد", bookingId, booking.id)
        assertEquals("بعد التحديث", booking.guestName)
        val nights = db.bookingNightsDao().getByBooking(bookingId)
        assertEquals(1, nights.size)
        assertEquals(nightId, nights.single().id)
        assertEquals(bookingId, nights.single().bookingLocalId)
        val payments = db.paymentsDao().getByBookingOnce(bookingId)
        assertEquals(1, payments.size)
        assertEquals(paymentId, payments.single().id)
        assertEquals(bookingId, payments.single().bookingLocalId)
        assertTrue(
            "صف outbox المعلّق لا يُحذف ولا يُستبدل بتحديث وارد",
            db.outboxDao().getPendingPrimary().first().any { it.id == outboxId }
        )
    }

    /**
     * أب متزامن آخر (صنف مخزون) كان يُكتب بـREPLACE: تحديثه الوارد
     * يبقي id المحلي وحركاته المرتبطة رقمياً (item_id) كما هي.
     */
    @Test
    fun pulledInventoryItemUpdatePreservesTransactionsAndLocalId() = runBlocking {
        val itemUuid = "replace-guard-item"
        val itemId = db.inventoryDao().insertItem(
            com.marina.marina.data.local.entity.InventoryItemEntity(
                name = "منشفة", currentQuantity = 5.0,
                localUuid = itemUuid,
                createdAt = 1_000L, updatedAt = 1_000L,
                lastModified = 1_000L, version = 1
            )
        )
        val txId = db.inventoryDao().insertTransaction(
            com.marina.marina.data.local.entity.InventoryTransactionEntity(
                itemId = itemId, transactionType = "in", quantity = 5.0,
                itemLocalUuid = itemUuid, transactionTime = 1_000L,
                localUuid = "replace-guard-tx",
                createdAt = 1_000L, updatedAt = 1_000L, lastModified = 1_000L
            )
        )

        val report = registry.ingestPage(listOf(
            mapOf<String, Any>(
                "_entity" to "inventory_items", "id" to 888,
                "local_uuid" to itemUuid, "name" to "منشفة كبيرة",
                "current_quantity" to 7.0,
                "created_at" to 1_000L, "updated_at" to 2_000L,
                "last_modified" to 2_000L, "version" to 2
            )
        ))

        assertEquals(1, report.applied)
        val item = requireNotNull(db.inventoryDao().getItemByLocalUuid(itemUuid))
        assertEquals(itemId, item.id)
        assertEquals("منشفة كبيرة", item.name)
        assertEquals(1, db.inventoryDao().getMovementCount(itemId))
        val tx = requireNotNull(db.inventoryDao().getTransactionByLocalUuid("replace-guard-tx"))
        assertEquals(txId, tx.id)
        assertEquals(itemId, tx.itemId)
    }

    /**
     * تعارض قيد فريد مع صف آخر يظهر صراحة (فشل + حجر) ولا يحذف
     * الصف الآخر: تحديث عنصر قائمة مخصص لاسم يملكه عنصر آخر كان
     * بـREPLACE يحذف صاحب الاسم صامتاً. وإدراج DAO مكرر الهوية
     * يرمي بدل استبدال الأصل.
     */
    @Test
    fun uniqueConstraintConflictSurfacesExplicitlyAndDeletesNothing() = runBlocking {
        val dao = db.customListsDao()
        val ownerId = dao.insert(
            com.marina.marina.data.local.entity.CustomListItemEntity(
                listKey = "rg-list", name = "مشغول",
                localUuid = "replace-guard-owner",
                createdAt = 1_000L, updatedAt = 1_000L, lastModified = 1_000L
            )
        )
        val moverId = dao.insert(
            com.marina.marina.data.local.entity.CustomListItemEntity(
                listKey = "rg-list", name = "متحرك",
                localUuid = "replace-guard-mover",
                createdAt = 1_000L, updatedAt = 1_000L, lastModified = 1_000L
            )
        )

        val report = registry.ingestPage(listOf(
            mapOf<String, Any>(
                "_entity" to "custom_list_items",
                "local_uuid" to "replace-guard-mover",
                "list_key" to "rg-list", "name" to "مشغول",
                "created_at" to 1_000L, "updated_at" to 2_000L,
                "last_modified" to 2_000L, "version" to 2
            )
        ))

        assertEquals(0, report.applied)
        assertEquals(1, report.failed)
        assertTrue(db.syncQuarantineDao().getAll().isNotEmpty())
        val owner = requireNotNull(dao.getByLocalUuid("replace-guard-owner"))
        assertEquals(ownerId, owner.id)
        assertEquals("مشغول", owner.name)
        val mover = requireNotNull(dao.getByLocalUuid("replace-guard-mover"))
        assertEquals(moverId, mover.id)
        assertEquals("متحرك", mover.name)

        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "RG-DUP", type = "single", price = 1.0,
                status = "available", localUuid = "replace-guard-room"
            )
        )
        val duplicateRoom = runCatching {
            db.roomsDao().insert(
                RoomEntity(
                    roomNumber = "RG-DUP-2", type = "single", price = 2.0,
                    status = "available", localUuid = "replace-guard-room"
                )
            )
        }
        assertTrue(
            "إدراج مكرر local_uuid يرمي صراحة",
            duplicateRoom.exceptionOrNull() is
                android.database.sqlite.SQLiteConstraintException
        )
        assertEquals(
            "RG-DUP",
            requireNotNull(db.roomsDao().getByLocalUuid("replace-guard-room")).roomNumber
        )
    }

    /**
     * فشل قيد فريد لسجل في صفحة لا يلغي الصفحة كلها صامتاً: فشل
     * معاملة DAO المتداخلة يسمّم معاملة الصفحة (mChildFailed في
     * SQLiteSession) فكانت تتراجع بما فيها السليم والحجر بينما
     * التقرير يقول «طُبّق/حُجر» والمؤشر يتقدم فوقهما. السليم
     * يلتزم فعلاً والفاشل يُحجر وحده.
     */
    @Test
    fun uniqueConstraintFailureDoesNotRollBackHealthyPageRows() = runBlocking {
        val dao = db.customListsDao()
        dao.insert(
            com.marina.marina.data.local.entity.CustomListItemEntity(
                listKey = "rg-page-list", name = "مشغول",
                localUuid = "page-guard-owner",
                createdAt = 1_000L, updatedAt = 1_000L, lastModified = 1_000L
            )
        )
        dao.insert(
            com.marina.marina.data.local.entity.CustomListItemEntity(
                listKey = "rg-page-list", name = "متحرك",
                localUuid = "page-guard-mover",
                createdAt = 1_000L, updatedAt = 1_000L, lastModified = 1_000L
            )
        )

        val report = registry.ingestPage(listOf(
            quarantineTestRoom("page-guard-healthy"),
            mapOf<String, Any>(
                "_entity" to "custom_list_items",
                "local_uuid" to "page-guard-mover",
                "list_key" to "rg-page-list", "name" to "مشغول",
                "created_at" to 1_000L, "updated_at" to 2_000L,
                "last_modified" to 2_000L, "version" to 2
            )
        ))

        assertEquals(1, report.applied)
        assertEquals(1, report.failed)
        assertTrue(db.roomsDao().getByLocalUuid("page-guard-healthy") != null)
        assertTrue(db.syncQuarantineDao().getAll().isNotEmpty())
        assertEquals("مشغول", requireNotNull(dao.getByLocalUuid("page-guard-owner")).name)
        assertEquals("متحرك", requireNotNull(dao.getByLocalUuid("page-guard-mover")).name)
    }
}
