package com.marina.marina.data.local

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.entity.AppUserEntity
import com.marina.marina.data.local.entity.CashTransactionEntity
import com.marina.marina.data.local.entity.EmployeeEntity
import com.marina.marina.data.local.entity.ExpenseEntity
import com.marina.marina.data.local.entity.InventoryItemEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.remote.WorkerPushResult
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.repository.SyncIngestorRegistry
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import java.lang.reflect.Proxy
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * اختبارات نواة المزامنة — فجوات #6/#7/#9/#10/#14/#17/#19/#26/#27
 * وبند store() else وتطبيع blacklist: حل الروابط الرقمية من رفقاء
 * UUID حصراً، تجميع/مطالبة ذرّيان، استرداد processing بمهلة،
 * تعادل last_modified، تعديل-ضد-tombstone، وcustom_list_items.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncCoreGapsTest {

    private lateinit var db: AppDatabase
    private lateinit var registry: SyncIngestorRegistry
    private lateinit var preferences: SyncPreferences

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        registry = SyncIngestorRegistry(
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
        preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        preferences.saveDeviceId("device-a")
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private fun outboxRepository(
        pushFailure: Throwable? = null,
        pushEntered: CountDownLatch? = null,
        pushRelease: CountDownLatch? = null
    ): OutboxRepository {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val workerApi = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            if (method.name == "push" && pushEntered != null) {
                pushEntered.countDown()
                pushRelease?.await(10, TimeUnit.SECONDS)
            }
            if (method.name == "push" && pushFailure != null) throw pushFailure
            throw AssertionError("Unexpected network call in local test: ${method.name}")
        } as CloudflareWorkerApi
        return OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(
                api = workerApi,
                config = CloudflareConfig(context),
                preferences = preferences
            ),
            preferences = preferences,
            syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    // ─── #17 تجميع + مطالبة ذرّيان، #19 حفظ bump ───

    @Test
    fun enqueueCoalescesUnsentRowsMergesPayloadAndPersistsVectorClock() = runBlocking {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "101", type = "single", price = 100.0,
                status = "available", localUuid = "room-coalesce", vectorClock = "{}"
            )
        )
        val repo = outboxRepository()
        val first = repo.enqueue(
            "rooms", "insert", "room-coalesce",
            mapOf("local_uuid" to "room-coalesce", "room_number" to "101", "price" to 100.0)
        )
        val second = repo.enqueue(
            "rooms", "update", "room-coalesce",
            mapOf("local_uuid" to "room-coalesce", "price" to 120.0)
        )
        // صف واحد مجمَّع، العملية تبقى insert والحمولة مدموجة لا مستبدلة.
        assertEquals(first, second)
        val pending = db.outboxDao().getPendingPrimary().first()
        assertEquals(1, pending.size)
        assertEquals("insert", pending.single().op)
        assertTrue(pending.single().payload.contains("room_number"))
        assertTrue(pending.single().payload.contains("120"))
        // bump حُفظ في الكيان المحلي نفسه (#19).
        val room = db.roomsDao().getByLocalUuid("room-coalesce")!!
        assertTrue(room.vectorClock.contains("device-a"))

        // المطالبة الذرّية: الأولى تنجح والثانية تفشل، ولا تجميع بعدها.
        val dao = db.outboxDao()
        assertEquals(1, dao.claimProcessing(first, 1_000L, "w"))
        assertEquals(0, dao.claimProcessing(first, 2_000L, "w"))
        val third = repo.enqueue(
            "rooms", "update", "room-coalesce",
            mapOf("local_uuid" to "room-coalesce", "price" to 130.0)
        )
        assertNotEquals(first, third)
    }

    @Test
    fun attemptedRowIsNotCoalesced() = runBlocking {
        val dao = db.outboxDao()
        val id = dao.insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "room-attempted",
                payload = "{}", clientTs = 1L
            )
        )
        dao.recordPushDispatch(id)
        val repo = outboxRepository()
        val next = repo.enqueue(
            "rooms", "update", "room-attempted",
            mapOf("local_uuid" to "room-attempted", "price" to 5.0)
        )
        // أُطلق المفتاح (primary_attempts>0) فقد يكون وصل الخادم وضاع الرد فلا تجميع تحته.
        assertNotEquals(id, next)
    }

    // ─── #27 استرداد processing بمهلة + dead-letter ينجو من التنظيف ───

    @Test
    fun staleProcessingRecoveredByTimeoutFreshClaimUntouched() = runBlocking {
        val dao = db.outboxDao()
        val now = 1_700_000_000_000L
        val stale = dao.insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "stale",
                payload = "{}", clientTs = now - 600_000L,
                processingStatus = "processing", processingStartedAt = now - 600_000L
            )
        )
        val fresh = dao.insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "fresh",
                payload = "{}", clientTs = now,
                processingStatus = "processing", processingStartedAt = now - 1_000L
            )
        )
        val repo = outboxRepository()
        assertEquals(1, repo.recoverTimedOutProcessing(now))
        assertEquals("pending", dao.getById(stale)!!.processingStatus)
        assertEquals("processing", dao.getById(fresh)!!.processingStatus)
    }

    // قطع الدورة بعد الحجز (إلغاء أو فشل غير متوقع) يعيد الصف
    // pending فوراً فلا يبقى processing عالقاً تستبعده الدورة التالية.
    @Test
    fun cancelledPushReturnsClaimedRowToPending() = runBlocking {
        assertPushFailureReturnsClaimedRowToPending(
            CancellationException("cycle cancelled")
        )
    }

    @Test
    fun unexpectedPushFailureReturnsClaimedRowToPending() = runBlocking {
        assertPushFailureReturnsClaimedRowToPending(
            AssertionError("unexpected reconciliation failure")
        )
    }

    private suspend fun assertPushFailureReturnsClaimedRowToPending(
        failure: Throwable
    ) {
        preferences.saveAuthToken("test-worker-token")
        val dao = db.outboxDao()
        val id = dao.insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "room-cut-cycle",
                payload = """{"local_uuid":"room-cut-cycle","price":120}""",
                clientTs = 1L, idempotencyKey = "cut-cycle-key"
            )
        )
        try {
            outboxRepository(pushFailure = failure).processPendingDetailed()
            fail("push failure must propagate")
        } catch (thrown: Throwable) {
            // لا هوية مرجعية: اختبارات الوحدة تعمل بالتأكيدات مفعّلة،
            // فينسخ stacktrace recovery في kotlinx-coroutines الاستثناء
            // عند عبوره حدّ withContext(IO) في خدمة الدفع ويجعل الأصلي
            // سبباً للنسخة. العقد هو انتشار الفشل نفسه نوعاً ورسالةً
            // وأصلاً، لا بقاء الكائن ذاته.
            assertEquals(failure.javaClass, thrown.javaClass)
            assertEquals(failure.message, thrown.message)
            assertTrue(thrown === failure || thrown.cause === failure)
        }
        val row = dao.getById(id)!!
        assertEquals("pending", row.processingStatus)
        assertNull(row.processingStartedAt)
        assertNull(row.processingWorker)
        assertFalse(row.deliveredToPrimary)
    }

    // استرداد الإقلاع الشامل/بمهلة لا يفك حجز دورة تصريف حية:
    // القفل تفرضه دالة الاسترداد نفسها لا مستدعيها.
    @Test
    fun recoverySkipsWhileDrainIsLive() = runBlocking {
        preferences.saveAuthToken("test-worker-token")
        val dao = db.outboxDao()
        val id = dao.insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "room-live-drain",
                payload = """{"local_uuid":"room-live-drain","price":120}""",
                clientTs = 1L, idempotencyKey = "live-drain-key"
            )
        )
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val repo = outboxRepository(
            pushFailure = RuntimeException("network down"),
            pushEntered = entered, pushRelease = release
        )
        val drain = async(Dispatchers.IO) {
            runCatching { repo.processPendingDetailed() }
        }
        try {
            assertTrue(withContext(Dispatchers.IO) { entered.await(10, TimeUnit.SECONDS) })
            assertEquals("processing", dao.getById(id)!!.processingStatus)
            assertEquals(0, repo.recoverStaleProcessing())
            assertEquals(0, repo.recoverTimedOutProcessing(Long.MAX_VALUE / 2))
            assertEquals("processing", dao.getById(id)!!.processingStatus)
        } finally {
            release.countDown()
        }
        drain.await()
        // بعد انتهاء الدورة عاد الصف pending بمسار الفشل العابر نفسه.
        assertEquals("pending", dao.getById(id)!!.processingStatus)
    }

    @Test
    fun deadLetterSurvivesCleanupAndStaysVisible() = runBlocking {
        val dao = db.outboxDao()
        val id = dao.insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "buried",
                payload = "{}", clientTs = 1L
            )
        )
        dao.markDeadLetterPrimary(id, "validation_error: bad")
        dao.markProcessing(id, "completed", 2L, "w")
        dao.cleanupDelivered()
        val dead = dao.getDeadLetterPrimary().first()
        assertEquals(listOf(id), dead.map { it.id })
    }

    @Test
    fun contractDeadLettersRecoverInCreationOrderAndConflictsDedupe() = runBlocking {
        val dao = db.outboxDao()
        val err = "validation_error: base must be an object when present"
        // ترتيب الإنشاء: إدراج الدفعة، تحديث إلغائها، payment_voids، مصروف.
        val specs = listOf(
            Triple("payments", "insert", "pay-1"),
            Triple("payments", "update", "pay-1"),
            Triple("payment_voids", "insert", "void-1"),
            Triple("expenses", "insert", "exp-1")
        )
        val ids = specs.mapIndexed { i, (entity, op, uuid) ->
            dao.insert(
                OutboxEntity(
                    entity = entity, op = op, localUuid = uuid,
                    payload = "{}", clientTs = 1_000L + i,
                    attempts = 150, idempotencyKey = "key-$i"
                )
            ).also { dao.markDeadLetterPrimary(it, err) }
        }
        // مدفون لسبب آخر لا يُستعاد.
        val other = dao.insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "room-x",
                payload = "{}", clientTs = 500L
            )
        )
        dao.markDeadLetterPrimary(other, "validation_error: Invalid expense_kind")

        val buried = dao.getDeadLetterContractErrors()
        assertEquals(ids, buried.map { it.id })
        buried.forEach { dao.retryDeadLetter(it.id) }
        val pending = dao.getPendingPrimary().first()
        assertEquals(ids, pending.map { it.id })
        // نفس مفاتيح idempotency (لا ازدواج) والمحاولات مصفّرة.
        assertEquals(listOf("key-0", "key-1", "key-2", "key-3"), pending.map { it.idempotencyKey })
        assertTrue(pending.all { it.attempts == 0 })

        // لا حرق محاولات على خطأ العقد.
        dao.recordHttpAttempt(ids[0])
        dao.unrecordHttpAttempt(ids[0])
        assertEquals(0, dao.getById(ids[0])!!.attempts)

        // تعارضات مكررة لنفس UUID تُنظَّف لواحد.
        val conflicts = db.syncConflictsDao()
        repeat(3) {
            conflicts.insert(
                com.marina.marina.data.local.entity.SyncConflictEntity(
                    logId = ids[0], targetTable = "payments", uuid = "pay-1",
                    resolution = "dead_letter:validation_error",
                    localPayload = "{}", remotePayload = err,
                    createdAt = "2026-12-19T01:55:06"
                )
            )
        }
        assertEquals(2, conflicts.deleteDuplicateConflicts())
        assertEquals(1, conflicts.getAllOnce().size)
        assertTrue(
            conflicts.hasConflict(
                "payments", "pay-1", "dead_letter:validation_error", "{}", err
            )
        )
    }

    @Test
    fun orphanedDeadLetterConflictsCleanedRealAndPendingKept() = runBlocking {
        val conflicts = db.syncConflictsDao()
        fun conflict(uuid: String, resolution: String) =
            com.marina.marina.data.local.entity.SyncConflictEntity(
                logId = 0, targetTable = "payments", uuid = uuid,
                resolution = resolution, localPayload = "{}",
                remotePayload = "validation_error: base must be an object when present",
                createdAt = "2026-12-19T01:55:06"
            )
        // وصل الخادم ونُظّف من الطابور: لا صف outbox مقابله — يتيم يُحذف.
        conflicts.insert(conflict("pay-arrived", "dead_letter:validation_error"))
        // تعارض حقيقي لنفس الصف لا يُمس.
        conflicts.insert(conflict("pay-arrived", "lost_race:optimistic_guard"))
        // ما زال معلّقاً للمحاولة: تعارضه يبقى حتى يحسم.
        db.outboxDao().insert(
            OutboxEntity(
                entity = "payments", op = "create", localUuid = "pay-pending",
                payload = "{}", clientTs = 1L
            )
        )
        conflicts.insert(conflict("pay-pending", "dead_letter:validation_error"))
        // ما زال مدفوناً: تعارضه يبقى ظاهراً للمراجعة.
        val buriedId = db.outboxDao().insert(
            OutboxEntity(
                entity = "payments", op = "create", localUuid = "pay-buried",
                payload = "{}", clientTs = 2L
            )
        )
        db.outboxDao().markDeadLetterPrimary(buriedId, "validation_error: x")
        conflicts.insert(conflict("pay-buried", "dead_letter:validation_error"))

        assertEquals(1, conflicts.deleteOrphanedDeadLetterConflicts())
        val remaining = conflicts.getAllOnce()
        assertEquals(
            setOf("lost_race:optimistic_guard", "dead_letter:validation_error"),
            remaining.map { it.resolution }.toSet()
        )
        assertEquals(
            setOf("pay-arrived", "pay-pending", "pay-buried"),
            remaining.map { it.uuid }.toSet()
        )

        // نجاح رفع/سحب صف بعينه ينظّف دفنه وحده دون تعارضه الحقيقي.
        assertEquals(
            1,
            conflicts.deleteResolvedDeadLetterConflicts("payments", "pay-pending")
        )
        assertTrue(conflicts.getAllOnce().none { it.uuid == "pay-pending" })
        assertTrue(conflicts.getAllOnce().any { it.resolution.startsWith("lost_race") })
    }

    // ─── #14 روابط رقمية تُحلّ من رفقاء UUID حصراً ───

    @Test
    fun salaryWithdrawalExpenseIdResolvedFromExpenseUuidNotRawNumber() = runBlocking {
        val expenseId = db.expensesDao().insert(
            ExpenseEntity(
                expenseType = "صيانة", description = "x", amount = 10.0,
                date = "2026-12-01", localUuid = "expense-uuid-1"
            )
        )
        val employeeId = db.employeesDao().insert(
            EmployeeEntity(
                name = "موظف", basicSalary = 100.0, status = "active",
                localUuid = "employee-uuid-1"
            )
        )
        assertTrue(employeeId > 0)
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "salary_withdrawals",
                    "local_uuid" to "withdrawal-1",
                    // رقمي فضاء مرسل يطابق صدفةً صفاً محلياً آخر — لا يُكتب.
                    "expense_id" to 999_999,
                    "expense_uuid" to "expense-uuid-1",
                    "employee_id" to 888_888,
                    "employee_uuid" to "employee-uuid-1",
                    "employee_name" to "موظف",
                    "amount" to 50.0,
                    "withdraw_date" to "2026-12-01",
                    "withdrawal_type" to "سحب راتب",
                    "last_modified" to 1_000L
                )
            )
        )
        assertEquals(1, report.applied)
        val withdrawal = db.salaryWithdrawalsDao().getByLocalUuid("withdrawal-1")!!
        assertEquals(expenseId, withdrawal.expenseId)
        assertEquals(employeeId, withdrawal.employeeId)
    }

    @Test
    fun paymentCashAndReceivedByResolvedFromUuidCompanions() = runBlocking {
        val cashId = db.cashTransactionsDao().insert(
            CashTransactionEntity(
                transactionType = "in", amount = 10.0,
                transactionTime = "2026-12-01", localUuid = "cash-uuid-1"
            )
        )
        val userId = db.appUsersDao().insert(
            AppUserEntity(username = "u1", localUuid = "user-uuid-1")
        )
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "payments",
                    "local_uuid" to "payment-1",
                    "amount" to 10.0, "payment_date" to "2026-12-01",
                    "payment_method" to "cash", "revenue_type" to "room",
                    "cash_transaction_local_id" to 777_777,
                    "cash_transaction_uuid" to "cash-uuid-1",
                    "received_by_user_id" to 666_666,
                    "received_by_user_uuid" to "user-uuid-1",
                    "last_modified" to 1_000L
                )
            )
        )
        assertEquals(1, report.applied)
        val payment = db.paymentsDao().getByLocalUuid("payment-1")!!
        assertEquals(cashId, payment.cashTransactionLocalId)
        assertEquals(userId, payment.receivedByUserId)
        assertEquals("cash-uuid-1", payment.cashTransactionUuid)
        assertEquals("user-uuid-1", payment.receivedByUserUuid)
    }

    @Test
    fun expenseCashCashReferenceCreatedByAuditAndInventoryUserResolved() = runBlocking {
        val cashId = db.cashTransactionsDao().insert(
            CashTransactionEntity(
                transactionType = "out", amount = 5.0,
                transactionTime = "2026-12-01", localUuid = "cash-uuid-2"
            )
        )
        val userId = db.appUsersDao().insert(
            AppUserEntity(username = "u2", localUuid = "user-uuid-2")
        )
        val itemId = db.inventoryDao().insertItem(
            InventoryItemEntity(name = "صنف", localUuid = "item-uuid-1")
        )
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "expenses",
                    "local_uuid" to "expense-2",
                    "expense_type" to "صيانة", "description" to "y",
                    "amount" to 5.0, "date" to "2026-12-01",
                    "cash_transaction_id" to 555_555,
                    "cash_transaction_uuid" to "cash-uuid-2",
                    "related_id" to 444_444,
                    "last_modified" to 1_000L
                ),
                mapOf(
                    "_entity" to "cash_transactions",
                    "local_uuid" to "cash-3",
                    "transaction_type" to "in", "amount" to 5.0,
                    "transaction_time" to "2026-12-01",
                    "reference_type" to "expenses",
                    "reference_id" to 333_333,
                    "reference_uuid" to "expense-2",
                    "register_id" to 222_222,
                    "register_uuid" to "register-uuid-1",
                    "created_by" to 111_111,
                    "created_by_uuid" to "user-uuid-2",
                    "last_modified" to 1_001L
                ),
                mapOf(
                    "_entity" to "audit_logs",
                    "local_uuid" to "audit-1",
                    "entity_type" to "expenses",
                    "entity_id" to 999_998,
                    "entity_uuid" to "expense-2",
                    "operation_type" to "update",
                    "performed_by" to "admin",
                    "hotel_day_key" to "2026-12-01",
                    "timestamp" to 1_002L,
                    "timestamp_iso" to "2026-12-01T00:00:00",
                    "last_modified" to 1_002L
                ),
                mapOf(
                    "_entity" to "inventory_transactions",
                    "local_uuid" to "inv-tx-1",
                    "item_id" to 888_887,
                    "item_local_uuid" to "item-uuid-1",
                    "movement_type" to "in",
                    "quantity" to 1.0, "balance_after" to 1.0,
                    "user_id" to 777_776,
                    "user_uuid" to "user-uuid-2",
                    "created_at" to 1_003L,
                    "last_modified" to 1_003L
                )
            )
        )
        assertEquals(4, report.applied)
        val expense = db.expensesDao().getByLocalUuid("expense-2")!!
        assertEquals(cashId, expense.cashTransactionId)
        assertNull(expense.relatedId)
        val cash = db.cashTransactionsDao().getByLocalUuid("cash-3")!!
        assertEquals(expense.id, cash.referenceId)
        assertNull(cash.registerId)
        assertEquals("register-uuid-1", cash.registerUuid)
        assertEquals(userId, cash.createdBy)
        val audit = db.auditLogsDao().getByLocalUuid("audit-1")!!
        assertEquals(expense.id, audit.entityId)
        val tx = db.inventoryDao().getTransactionByLocalUuid("inv-tx-1")!!
        assertEquals(itemId, tx.itemId)
        assertEquals(userId, tx.userId)
    }

    @Test
    fun paymentVoidOriginalPaymentResolvedFromUuidOrDeferred() = runBlocking {
        val paymentId = db.paymentsDao().insert(
            PaymentEntity(
                amount = 10.0, paymentDate = "2026-12-01",
                paymentMethod = "cash", revenueType = "room",
                localUuid = "payment-original"
            )
        )
        fun voidRecord(uuid: String, originalUuid: String) = mapOf(
            "_entity" to "payment_voids",
            "local_uuid" to uuid,
            "original_payment_id" to 999_997,
            "original_payment_uuid" to originalUuid,
            "booking_uuid" to "booking-x",
            "void_reason" to "خطأ", "voided_by" to "admin",
            "voided_amount" to 10L, "voided_at" to 1_000L,
            "voided_at_iso" to "2026-12-01T00:00:00",
            "hotel_day_key" to "2026-12-01",
            "last_modified" to 1_000L
        )
        val deferred = registry.ingestPage(listOf(voidRecord("void-missing", "no-such-payment")))
        assertEquals(0, deferred.applied)
        assertEquals(1, deferred.deferred.size)
        val applied = registry.ingestPage(listOf(voidRecord("void-ok", "payment-original")))
        assertEquals(1, applied.applied)
        assertEquals(
            paymentId,
            db.paymentVoidsDao().getByLocalUuid("void-ok")!!.originalPaymentId
        )
    }

    // ─── #6 custom_list_items + blacklist + store else ───

    @Test
    fun customListItemsIngestedAndNaturalKeyMerged() = runBlocking {
        val first = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "custom_list_items",
                    "local_uuid" to "item-uuid-a",
                    "list_key" to "expense_type", "name" to "صيانة",
                    "sort_order" to 1, "is_active" to 1, "last_modified" to 700L
                )
            )
        )
        assertEquals(1, first.applied)
        val second = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "custom_list_items",
                    "local_uuid" to "item-uuid-b",
                    "list_key" to "expense_type", "name" to "صيانة",
                    "sort_order" to 2, "is_active" to 1, "last_modified" to 701L
                )
            )
        )
        assertEquals(1, second.applied)
        assertEquals(0, second.failed)
        val merged = db.customListsDao().getByName("expense_type", "صيانة")!!
        assertEquals("item-uuid-a", merged.localUuid)
        assertEquals(2, merged.sortOrder)
        assertTrue(CloudflareConfig.SYNC_ENTITIES.contains("custom_list_items"))
    }

    @Test
    fun blacklistEntriesTagNormalizedOnIngest() = runBlocking {
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "blacklist_entries",
                    "local_uuid" to "blacklist-uuid",
                    "name" to "نزيل", "reported_by" to "police", "active" to 1,
                    "last_modified" to 800L
                )
            )
        )
        assertEquals(1, report.applied)
        assertEquals("نزيل", db.blacklistEntriesDao().getByLocalUuid("blacklist-uuid")!!.name)
    }

    @Test
    fun unknownEntityIsQuarantinedNotCountedApplied() = runBlocking {
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "no_such_entity",
                    "local_uuid" to "mystery-1",
                    "last_modified" to 900L
                )
            )
        )
        assertEquals(0, report.applied)
        assertEquals(1, report.failed)
        assertEquals(1, db.syncQuarantineDao().getAll().size)
    }

    // ─── #19 تعادل + #7 تعديل-ضد-tombstone ───

    @Test
    fun tieDecisionUsesVectorClockThenVersion() {
        assertTrue(
            SyncIngestorRegistry.remoteWinsOnTie("""{"a":1}""", """{"a":2}""", 5, 1)
        )
        assertFalse(
            SyncIngestorRegistry.remoteWinsOnTie("""{"a":2}""", """{"a":1}""", 1, 5)
        )
        assertTrue(
            SyncIngestorRegistry.remoteWinsOnTie("""{"a":1}""", """{"b":1}""", 1, 2)
        )
        assertFalse(
            SyncIngestorRegistry.remoteWinsOnTie("""{"a":1}""", """{"b":1}""", 2, 1)
        )
        // تعادل كامل: المحلي يبقى — لا ذهاب أعمى للوارد.
        assertFalse(
            SyncIngestorRegistry.remoteWinsOnTie("""{"a":1}""", """{"a":1}""", 2, 2)
        )
    }

    @Test
    fun tiedRemoteDoesNotOverwriteLocalBlindly() = runBlocking {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "303", type = "single", price = 100.0,
                status = "available", localUuid = "tie-room",
                lastModified = 900L, version = 2, vectorClock = """{"device-a":1}"""
            )
        )
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "rooms",
                    "local_uuid" to "tie-room",
                    "room_number" to "303", "type" to "single", "price" to 150.0,
                    "status" to "occupied", "cleaning_status" to "clean",
                    "last_modified" to 900L, "version" to 2,
                    "vector_clock" to """{"device-a":1}"""
                )
            )
        )
        assertEquals(0, report.applied)
        assertEquals(100.0, db.roomsDao().getByLocalUuid("tie-room")!!.price, 0.0)
    }

    @Test
    fun editVsTombstoneRecordedAsVisibleConflict() = runBlocking {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "404", type = "single", price = 100.0,
                status = "available", localUuid = "tomb-room",
                lastModified = 900L, version = 1, vectorClock = """{"device-a":2}"""
            )
        )
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "rooms",
                    "local_uuid" to "tomb-room",
                    "room_number" to "404", "type" to "single", "price" to 100.0,
                    "status" to "available", "cleaning_status" to "clean",
                    "deleted_at" to 950L, "updated_at" to 950L,
                    "last_modified" to 950L, "version" to 2,
                    "vector_clock" to """{"device-b":1}"""
                )
            )
        )
        assertEquals(1, report.applied)
        assertTrue(db.roomsDao().getByLocalUuid("tomb-room")!!.deletedAt != null)
        val conflicts = db.syncConflictsDao().getAllOnce()
        assertEquals(1, conflicts.size)
        assertEquals("edit_vs_tombstone", conflicts.single().resolution)
    }

    // ─── #9 تصنيف الحالات ───

    @Test
    fun pushStatusClassification() {
        assertTrue(OutboxRepository.isPermanentStatus("conflict"))
        assertTrue(OutboxRepository.isPermanentStatus("validation_error"))
        assertFalse(OutboxRepository.isPermanentStatus("duplicate"))
        assertTrue(OutboxRepository.isDuplicateStatus("duplicate"))
        assertFalse(OutboxRepository.isDuplicateStatus("conflict"))
        assertFalse(OutboxRepository.isPermanentStatus(null))
    }

    @Test
    fun baseContractErrorIsRecoverableNotBuried() {
        fun result(status: String, error: String) = WorkerPushResult(
            idempotencyKey = "k", success = false, entity = "payments",
            entityId = "pay-1", error = error, skipped = false, status = status
        )
        assertTrue(
            OutboxRepository.isRecoverableContractError(
                result("validation_error", "base must be an object when present")
            )
        )
        assertFalse(
            OutboxRepository.isRecoverableContractError(
                result("validation_error", "Invalid expense_kind")
            )
        )
        assertFalse(
            OutboxRepository.isRecoverableContractError(
                result("conflict", "base must be an object when present")
            )
        )
    }
}
