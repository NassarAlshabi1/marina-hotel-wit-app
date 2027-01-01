package com.marina.marina.data.repository

import android.content.Context
import androidx.lifecycle.SavedStateHandle
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.EmployeeEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.sync.SyncConflictGate
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.presentation.common.PendingRecordUuid
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * مراجعة UUID والمزامنة الشاملة (2026-12-30) — طبقة outbox والمستودعات:
 *  1) إنشاء لم يُرسل ثم حذف = صف delete واحد (العقد #17؛ الخادم idempotent).
 *  2) صف أُطلق سابقاً (ضاع رده) لا يُجمَّع: الحذف صف مستقل بعده.
 *  3) localUuid فارغ لا يدخل الطابور (تعارض مرئي بدل رفع بلا هوية).
 *  4) المستودعات تحل الهوية قبل الرفع (الحمولة والصف بهوية واحدة).
 *  5) إدراج متزامن بنفس الهوية يعيد الصف نفسه لا استثناء الفهرس الفريد.
 *  6) هوية الـViewModel ثابتة عبر إعادة المحاولة وتُستهلك بعد النجاح.
 *  7) سقف رفضات العقد يُعدّ من نص الخطأ المحفوظ.
 *  8) الرقم الوطني فرق جوهري (لا يُصفّى كحقل *_id وصفي).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncUuidIdentityReviewTest {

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
        outbox = buildOutboxRepository(context)
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private fun buildOutboxRepository(context: Context): OutboxRepository {
        val preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        val workerApi = java.lang.reflect.Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in review test: ${method.name}")
        } as CloudflareWorkerApi
        return OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(
                api = workerApi, config = CloudflareConfig(context), preferences = preferences
            ),
            preferences = preferences,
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

    private suspend fun pendingRows(entity: String) =
        db.outboxDao().getPendingPrimary().first().filter { it.entity == entity }

    private fun row(entity: String, op: String, uuid: String, id: Long = 0) = OutboxEntity(
        id = id, entity = entity, op = op, localUuid = uuid,
        payload = """{"name":"x"}""", clientTs = 1_000L, idempotencyKey = "k-$op-$id"
    )

    // ─── 1) إنشاء غير مُرسل + حذف (العقد #17) ─────────────────────────────

    @Test
    fun unsentCreateThenDeleteCoalescesIntoASingleDeleteRow() = runBlocking {
        // العقد الموثّق: Worker يعامل حذف local_uuid مجهول كنجاح idempotent،
        // فيكفي صف delete واحد بالحمولة الأحدث بدل ثلاثة صفوف.
        val dao = db.outboxDao()
        val insertedId = dao.insert(row("rooms", "insert", "room-drop"))
        val result = dao.coalesceOrInsert(
            "rooms", "room-drop", "delete", 2_000L,
            row("rooms", "delete", "room-drop"), "__base"
        )
        assertEquals(insertedId, result)
        val pending = dao.getPendingPrimary().first().filter { it.localUuid == "room-drop" }
        assertEquals(listOf("delete"), pending.map { it.op })
    }

    @Test
    fun deleteIsASeparateRowWhenTheCreateMayHaveReachedTheServer() = runBlocking {
        val dao = db.outboxDao()
        // صف أُطلق سابقاً (primary_attempts > 0: الطلب صدر وضاع رده) لا
        // يُجمَّع معه، فيصير الحذف صفّاً مستقلاً بعده بترتيب الإنشاء.
        val dispatchedId = dao.insert(row("rooms", "insert", "room-sent").copy(primaryAttempts = 1))
        dao.coalesceOrInsert(
            "rooms", "room-sent", "delete", 2_000L,
            row("rooms", "delete", "room-sent"), "__base"
        )
        val pending = dao.getPendingPrimary().first().filter { it.localUuid == "room-sent" }
        assertEquals(listOf("insert", "delete"), pending.map { it.op })
        assertEquals(dispatchedId, pending.first().id)
    }

    @Test
    fun repositoryCreateThenDeleteLeavesASingleDeleteRow() = runBlocking {
        assertTrue(outbox.enqueue("rooms", "insert", "room-e2e", mapOf("local_uuid" to "room-e2e", "room_number" to "R1")) > 0)
        assertEquals("insert", pendingRows("rooms").single().op)
        assertTrue(outbox.enqueue("rooms", "delete", "room-e2e", mapOf("local_uuid" to "room-e2e")) > 0)
        assertEquals(listOf("delete"), pendingRows("rooms").map { it.op })
    }

    // ─── 3) localUuid فارغ ────────────────────────────────────────────────

    @Test
    fun blankLocalUuidIsRefusedBeforeEnteringTheQueue() = runBlocking {
        // فشل مرئي لا -1 صامت يتجاهله مستدعٍ فيعلن نجاحاً وهمياً.
        try {
            outbox.enqueueObject(
                "employees", "update", "  ",
                payloadObject = Employee(id = 7, name = "بدون هوية")
            )
            org.junit.Assert.fail("كان يجب رمي فشل هوية فارغة مرئي")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message.orEmpty().isNotBlank())
        }
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
        val conflicts = db.syncConflictsDao().getAll().first()
            .filter { it.resolution == "blank_local_uuid" }
        assertEquals(1, conflicts.size)
        assertEquals("employees", conflicts.single().targetTable)
    }

    @Test
    fun employeeUpdateOnLegacyRowCarriesTheResolvedIdentityToTheOutbox() = runBlocking {
        val id = db.employeesDao().insert(
            EmployeeEntity(name = "موظف إرثي", basicSalary = 100_000.0, status = "نشط", localUuid = "")
        )
        // الصف بلا هوية: التعديل يمنح UUID جديداً ويُرفع به.
        EmployeesRepositoryImpl(db.employeesDao(), outbox, db).update(
            Employee(id = id, name = "موظف إرثي", basicSalary = 100_000.0, status = "منتهي", localUuid = "")
        )
        val stored = requireNotNull(db.employeesDao().getById(id))
        assertTrue(stored.localUuid.isNotBlank())
        val rows = pendingRows("employees")
        assertEquals(1, rows.size)
        assertEquals(stored.localUuid, rows.single().localUuid)
        assertTrue(rows.single().payload.contains("\"local_uuid\":\"${stored.localUuid}\""))

        // والتعديل الثاني يرث هوية الصف لا UUID جديداً (هوية واحدة عبر التعديلات).
        EmployeesRepositoryImpl(db.employeesDao(), outbox, db).update(
            Employee(id = id, name = "موظف إرثي", basicSalary = 110_000.0, status = "نشط", localUuid = "")
        )
        val second = pendingRows("employees")
        assertEquals(listOf(stored.localUuid), second.map { it.localUuid })
    }

    @Test
    fun employeeInsertRetriesWithTheSameIdentityReturnTheExistingRow() = runBlocking {
        val repository = EmployeesRepositoryImpl(db.employeesDao(), outbox, db)
        val first = repository.insert(Employee(name = "أ", basicSalary = 1.0, status = "نشط", localUuid = "emp-retry"))
        val second = repository.insert(Employee(name = "أ", basicSalary = 1.0, status = "نشط", localUuid = "emp-retry"))
        assertEquals(first, second)
        assertEquals(1, db.employeesDao().getAll().first().count { it.localUuid == "emp-retry" })
        assertEquals(1, pendingRows("employees").count { it.localUuid == "emp-retry" })
    }

    // ─── 5) إدراج متزامن بنفس الهوية ──────────────────────────────────────

    @Test
    fun concurrentPaymentInsertsWithTheSameIdentityProduceOneRow() = runBlocking {
        val enhanced = EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
            db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox, db
        )
        val bookings = BookingsRepositoryImpl(
            db, db.bookingsDao(), outbox,
            BookingDerivedRefreshService(
                db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(),
                db.bookingNightsDao(), enhanced, outbox
            )
        )
        val payments = PaymentsRepositoryImpl(
            db.paymentsDao(), db.paymentVoidsDao(), outbox, db, bookings, UserSessionManager()
        )
        val ids = (1..4).map {
            async(Dispatchers.IO) {
                payments.insert(
                    Payment(
                        amount = 500.0, paymentMethod = "نقدي", revenueType = "other",
                        localUuid = "pay-race-1"
                    )
                )
            }
        }.awaitAll()
        assertEquals(1, ids.distinct().size)
        assertEquals(1, db.paymentsDao().getAll().first().count { it.localUuid == "pay-race-1" })
    }

    @Test
    fun debtAndExpenseInsertsAreIdempotentOnARepeatedIdentity() = runBlocking {
        val debts = DebtsRepositoryImpl(db.debtsDao(), db, outbox)
        val debt = Debt(guestName = "ضيف", totalAmount = 100.0, paidAmount = 0.0, remainingAmount = 100.0, localUuid = "debt-retry")
        assertEquals(debts.insert(debt), debts.insert(debt))
        assertEquals(1, db.debtsDao().getAll().first().count { it.localUuid == "debt-retry" })

        val withdrawals = SalaryWithdrawalsRepositoryImpl(
            db, db.expensesDao(), db.salaryWithdrawalsDao(), db.employeesDao(), outbox
        )
        val expenses = ExpensesRepositoryImpl(db, withdrawals, db.expensesDao(), db.employeesDao(), outbox)
        val expense = Expense(expenseType = "أخرى", description = "اختبار", amount = 50.0, date = "2026-12-30", localUuid = "exp-retry")
        assertEquals(expenses.insert(expense), expenses.insert(expense))
        assertEquals(1, db.expensesDao().getAll().first().count { it.localUuid == "exp-retry" })
    }

    // ─── 6) هوية الـViewModel ──────────────────────────────────────────────

    @Test
    fun pendingRecordUuidIsStableAcrossRetriesAndRenewedAfterSuccess() {
        val handle = SavedStateHandle()
        val uuid = PendingRecordUuid(handle, "pending")
        val first = uuid.get()
        assertEquals(first, uuid.get())
        // إعادة إنشاء الشاشة: الهوية المحفوظة هي نفسها.
        assertEquals(first, PendingRecordUuid(SavedStateHandle(mapOf("pending" to first)), "pending").get())
        uuid.consume()
        val second = uuid.get()
        assertNotEquals(first, second)
        assertEquals(second, handle.get<String>("pending"))
    }

    // ─── 7) سقف رفضات العقد ───────────────────────────────────────────────

    @Test
    fun contractErrorCounterIsCarriedInTheSavedErrorText() {
        assertEquals(0, OutboxRepository.priorContractErrorCount(null))
        assertEquals(0, OutboxRepository.priorContractErrorCount("network timeout"))
        assertEquals(2, OutboxRepository.priorContractErrorCount(OutboxRepository.contractErrorText(2, "base must be an object")))
        assertTrue(
            OutboxRepository.contractErrorText(1, "base must be an object")
                .startsWith(OutboxRepository.CONTRACT_ERROR_PREFIX)
        )
        // النص المستنفد لا يُستعاد تلقائياً (getDeadLetterContractErrors يستثنيه).
        assertTrue("contract_error_limit (5/5): x".startsWith(OutboxRepository.CONTRACT_ERROR_LIMIT_PREFIX))
    }

    @Test
    fun exhaustedContractErrorRowsAreNotRevivedAutomatically() = runBlocking {
        val dao = db.outboxDao()
        dao.markDeadLetterPrimary(
            dao.insert(row("rooms", "update", "room-limit")),
            "contract_error_limit (5/5): base must be an object"
        )
        val revivedId = dao.insert(row("rooms", "update", "room-revive"))
        dao.markDeadLetterPrimary(revivedId, "validation_error: base must be an object")
        assertTrue(dao.getDeadLetterContractErrors().none { it.localUuid == "room-limit" })
        assertEquals(listOf("room-revive"), dao.getDeadLetterContractErrors().map { it.localUuid })
    }

    // ─── 8) بوابة التعارض ──────────────────────────────────────────────────

    @Test
    fun nationalIdDifferenceIsSubstantive() {
        val base = mapOf<String, Any?>(
            "name" to "ضيف", "national_id" to "123456789", "reason" to "x",
            "version" to 1, "device_id" to "d", "local_uuid" to "u"
        )
        val sameContent = base + mapOf("version" to 2, "device_id" to "other")
        assertTrue(!SyncConflictGate.hasSubstantiveDifference(base, sameContent))
        val changedNationalId = base + mapOf("national_id" to "987654321")
        assertTrue(SyncConflictGate.hasSubstantiveDifference(base, changedNationalId))
        assertTrue(
            SyncConflictGate.hasSubstantiveDifference(
                mapOf("nationalId" to "1", "id" to 5),
                mapOf("nationalId" to "2", "id" to 9)
            )
        )
    }
}
