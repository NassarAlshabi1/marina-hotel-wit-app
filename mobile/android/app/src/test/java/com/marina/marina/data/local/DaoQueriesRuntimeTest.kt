package com.marina.marina.data.local

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.di.DatabaseModule
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * Targeted runtime coverage for the DAO surface added while making the Kotlin
 * port compile again:
 *
 *  - `fc8e30c6` removed the duplicate trailing comma in AppUserEntity/DeviceInfoEntity.
 *  - `4c910564` pointed the sync_log indices at real columns (kapt/Room failure).
 *  - `ddc8f2ba` declared 12 DAO methods the repositories were already calling.
 *
 * Compile-time Room verification only proves the SQL parses and refers to
 * existing columns. This test opens the REAL schema on SQLite and executes
 * every newly added query, which also pins the `SUM(...)`/`COALESCE` return
 * contract (`sumByType` must return 0.0 — never null — on an empty table).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class DaoQueriesRuntimeTest {

    private lateinit var db: AppDatabase

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    @Test
    fun paymentScreenQueriesAreScopedToTheBookingAndExcludeDeletedRows() = runBlocking {
        val booking = com.marina.marina.data.local.entity.BookingEntity(
            roomNumber = "101", guestName = "ضيف", guestPhone = "", guestNationality = "يمني",
            checkinDate = "2026-10-01", status = "نشط", localUuid = "booking-one"
        )
        val firstId = db.bookingsDao().insert(booking)
        db.bookingsDao().insert(booking.copy(roomNumber = "102", localUuid = "booking-two"))
        assertEquals("101", db.bookingsDao().watchById(firstId).first()!!.roomNumber)
        val debt = com.marina.marina.data.local.entity.DebtEntity(
            bookingLocalId = firstId, guestName = "ضيف", checkinDate = "2026-10-01",
            checkoutDate = "2026-10-02", totalAmount = 50.0, paidAmount = 0.0,
            remainingAmount = 50.0, paymentDate = "", localUuid = "debt-one"
        )
        db.debtsDao().insert(debt)
        db.debtsDao().insert(debt.copy(bookingLocalId = firstId + 1, localUuid = "debt-other"))
        db.debtsDao().insert(debt.copy(deletedAt = 1L, localUuid = "debt-deleted"))
        assertEquals(listOf("debt-one"), db.debtsDao().getByBooking(firstId).first().map { it.localUuid })
        db.bookingsDao().softDelete(firstId, 1L, 1L, 1L)
        assertNull(db.bookingsDao().watchById(firstId).first())
    }

    @Test
    fun userReceiptSummariesIncludeEveryUserAndExcludeVoidedPending() = runBlocking {
        // ✅ (2026-12-18) بطاقة «استلامات المستخدمين» في Dashboard تشمل
        // كل المستخدمين بمن فيهم الحالي: لا استبعاد (nulls)، والملغاة
        // والمعلقة لا تُحتسب.
        fun payment(uuid: String, userId: Long, name: String, amount: Double) =
            com.marina.marina.data.local.entity.PaymentEntity(
                amount = amount, paymentDate = "2026-12-18T10:00:00",
                paymentMethod = "cash", revenueType = "room",
                hotelDayKey = "2026-12-18",
                receivedByUserId = userId, receivedByName = name,
                localUuid = uuid
            )
        db.paymentsDao().insert(payment("p-me-1", 1L, "هادي", 100.0))
        db.paymentsDao().insert(payment("p-me-2", 1L, "هادي", 50.0))
        db.paymentsDao().insert(payment("p-other", 2L, "موظف الاستقبال", 200.0))
        db.paymentsDao().insert(payment("p-voided", 1L, "هادي", 999.0).copy(isVoided = true))
        db.paymentsDao().insert(payment("p-pending", 2L, "موظف الاستقبال", 888.0).copy(isPendingBalance = true))

        val summaries = db.paymentsDao().watchPaymentUserHotelDaySummaries(
            hotelDayKey = "2026-12-18",
            hotelDayKeyPrefix = "2026-12-18%",
            excludedUserId = null,
            excludedUserName = null,
            excludedCloudId = null
        ).first()
        assertEquals(2, summaries.size)
        assertEquals("موظف الاستقبال", summaries[0].userName)
        assertEquals(200.0, summaries[0].totalAmount!!, 0.001)
        assertEquals(1, summaries[0].paymentCount)
        assertEquals("هادي", summaries[1].userName)
        assertEquals(150.0, summaries[1].totalAmount!!, 0.001)
        assertEquals(2, summaries[1].paymentCount)
    }

    @Test
    fun undeliveredBadgeIncludesProcessingAndFailedLocalRowsOnly() = runBlocking {
        val row = com.marina.marina.data.local.entity.OutboxEntity(
            entity = "payments", op = "insert", localUuid = "payment", payload = "{}", clientTs = 1L
        )
        listOf("pending", "processing", "failed").forEachIndexed { index, status ->
            db.outboxDao().insert(row.copy(localUuid = "local-$index", processingStatus = status))
        }
        db.outboxDao().insert(row.copy(localUuid = "delivered", deliveredToPrimary = true))
        db.outboxDao().insert(row.copy(localUuid = "remote", source = "remote"))
        assertEquals(3, db.outboxDao().undeliveredCount().first())
        // طابور الرفع وعدّاده بنفس مرشح source='local' (#8):
        // الصف البعيد لا يُرفع ولا يُعدّ، وprocessing لا يدخل pending.
        assertEquals(1, db.outboxDao().pendingCount().first())
        assertEquals(
            listOf("local-0"),
            db.outboxDao().getPendingPrimary().first().map { it.localUuid }
        )
    }

    @Test
    fun deadLetterDoesNotBlockPullGateButItsRowStaysOverwriteProtected() = runBlocking {
        val row = com.marina.marina.data.local.entity.OutboxEntity(
            entity = "payments", op = "update", localUuid = "dead-letter",
            payload = "{}", clientTs = 1L, processingStatus = "completed",
            deliveredToPrimary = true, primaryProcessingStatus = "failed",
            primaryLastError = "rejected"
        )
        db.outboxDao().insert(row)
        // dead-letter مسلَّم وحمولته محفوظة للمراجعة — لا يحبس زر السحب للأبد.
        assertEquals(0, db.outboxDao().pullProtectionCount().first())
        // لكن استبدال صفّه بعينه عند السحب يُسجَّل تعارضاً مرئياً لا طمساً صامتاً.
        assertTrue(db.outboxDao().hasPendingLocalEdit("payments", "dead-letter"))

        db.outboxDao().insert(row.copy(localUuid = "pending", deliveredToPrimary = false,
            processingStatus = "pending", primaryProcessingStatus = "pending"))
        assertEquals(1, db.outboxDao().pullProtectionCount().first())
    }

    @Test
    fun outboxStateTransitionsDoNotIncrementPushAttempts() = runBlocking {
        val row = com.marina.marina.data.local.entity.OutboxEntity(
            entity = "payments", op = "insert", localUuid = "attempt-count",
            payload = "{}", clientTs = 1L, attempts = 4
        )
        val id = db.outboxDao().insert(row)

        db.outboxDao().markProcessing(id, "pending", 2L, "test-worker")
        assertEquals(4, db.outboxDao().getById(id)!!.attempts)
        db.outboxDao().markProcessing(id, "processing", 3L, "test-worker")
        assertEquals(4, db.outboxDao().getById(id)!!.attempts)

        // Only an actual HTTP response consumes retry budget (بند 3).
        db.outboxDao().recordHttpAttempt(id)
        assertEquals(5, db.outboxDao().getById(id)!!.attempts)
        db.outboxDao().markProcessing(id, "completed", 4L, "test-worker")
        assertEquals(5, db.outboxDao().getById(id)!!.attempts)
    }

    @Test
    fun retryDeadLetterRestoresPendingProcessingStatusAndQueueVisibility() = runBlocking {
        val row = com.marina.marina.data.local.entity.OutboxEntity(
            entity = "payments", op = "insert", localUuid = "retry-dead-letter",
            payload = "{}", clientTs = 1L, attempts = 5,
            processingStatus = "completed", processingStartedAt = 2L,
            processingWorker = "test-worker", deliveredToPrimary = true,
            primaryProcessingStatus = "failed", primaryAttempts = 5,
            primaryLastError = "rejected"
        )
        val id = db.outboxDao().insert(row)

        assertEquals(1, db.outboxDao().retryDeadLetter(id))

        val retried = db.outboxDao().getById(id)!!
        assertEquals("pending", retried.processingStatus)
        assertNull(retried.processingStartedAt)
        assertNull(retried.processingWorker)
        assertEquals(0, retried.attempts)
        assertEquals(false, retried.deliveredToPrimary)
        assertEquals("pending", retried.primaryProcessingStatus)
        // عدّاد الانطلاق يبقى: المفتاح أُطلق من قبل فلا تجميع تحته.
        assertEquals(5, retried.primaryAttempts)
        assertNull(retried.primaryLastError)
        assertTrue(db.outboxDao().getPendingPrimary().first().any { it.id == id })
    }

    @Test
    fun syncHealthSnapshotUsesAcknowledgementsLegacyTimesAndPrimaryFailures() = runBlocking {
        val now = 1_800_000_000_000L
        val row = com.marina.marina.data.local.entity.OutboxEntity(
            entity = "payments", op = "insert", localUuid = "pending", payload = "{}", clientTs = now - 120_000
        )
        db.outboxDao().insert(row)
        db.outboxDao().insert(row.copy(localUuid = "failed", primaryProcessingStatus = "failed"))
        db.outboxDao().insert(row.copy(localUuid = "processing", processingStatus = "processing",
            processingStartedAt = (now - 301_000) / 1000, clientTs = (now - 301_000) / 1000))
        db.outboxDao().insert(row.copy(localUuid = "delivered", deliveredToPrimary = true,
            primaryProcessingStatus = "completed"))
        db.outboxDao().insert(row.copy(localUuid = "remote", source = "remote"))
        val report = com.marina.marina.data.diagnostics.SyncHealthRepository(db).read(now)
        assertEquals(1L, report.pending)
        assertEquals(1L, report.failed)
        assertEquals(1L, report.processing)
        assertEquals(1L, report.completed)
        assertEquals(1L, report.stuck)
        assertEquals(301_000L, report.oldestAgeMs)
        assertEquals(3L, report.entities["payments"])
        assertTrue(report.tables.containsKey("bookings"))
        db.openHelper.readableDatabase.query("SELECT COUNT(*) FROM outbox").use {
            it.moveToFirst()
            assertEquals(5, it.getInt(0))
        }
    }

    /** Schema-level assertions for the two porting bugs fixed on this branch. */
    @Test
    fun schemaExposesFixedColumnsAndSyncLogIndices() {
        // 4c910564 — Room rejects @Index columns that do not exist in the entity.
        db.openHelper.writableDatabase
            .query("SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_sync_log_created'")
            .use { cursor -> assertEquals(1, cursor.count) }

        db.openHelper.writableDatabase
            .query("SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_sync_log_sync_id'")
            .use { cursor -> assertEquals(1, cursor.count) }

        db.openHelper.writableDatabase
            .query("SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_sync_log_device_id'")
            .use { cursor -> assertEquals(1, cursor.count) }

        // fc8e30c6 — the fields whose `,,` broke compilation, addressed by column.
        db.openHelper.writableDatabase.query("SELECT role FROM app_users LIMIT 0").use { }
        db.openHelper.writableDatabase.query("SELECT last_active FROM devices LIMIT 0").use { }
    }

    /** Every DAO method added in ddc8f2ba must execute against real SQLite. */
    @Test
    fun addedQueriesExecuteOnEmptyDatabase() {
        runBlocking {
            // BlacklistEntriesDao
            assertTrue(db.blacklistEntriesDao().getActive().first().isEmpty())
            assertTrue(db.blacklistEntriesDao().searchActive("%علي%").first().isEmpty())

            // BookingNightsDao
            assertTrue(db.bookingNightsDao().getByBooking(bookingId = 1L).isEmpty())
            db.bookingNightsDao().deleteByBooking(bookingId = 1L)

            // BookingPriceAdjustmentsDao
            assertTrue(
                db.bookingPriceAdjustmentsDao().getActiveByBooking(bookingUuid = "missing-uuid").isEmpty()
            )

            // CashTransactionsDao — sumByType must be non-null (COALESCE contract).
            assertTrue(db.cashTransactionsDao().getByType(type = "income").first().isEmpty())
            assertEquals(0.0, db.cashTransactionsDao().sumByType(type = "income"), 0.0001)

            // GuestInfosDao
            assertTrue(db.guestInfosDao().search(pattern = "%101%").first().isEmpty())
            assertTrue(db.guestInfosDao().getByRoom(roomNumber = "101").isEmpty())

            // PaymentVoidsDao
            assertTrue(db.paymentVoidsDao().getByBooking(bookingUuid = "missing-uuid").isEmpty())

            // SalaryCyclesDao / SalaryPaymentsDao
            assertNull(db.salaryCyclesDao().getByKey(cycleKey = "2026-09"))
            assertTrue(db.salaryPaymentsDao().getByCycle(cycleId = 1L).isEmpty())
        }
    }

    /**
     * ✅ فصل العدّادين (بند 3، 2026-12-18): الحجز/الإطلاق يزيد
     * `primary_attempts` فقط (حارس تجميع)، و`attempts` (سقف الدفن)
     * لا يزيد إلا برد HTTP فعلي عبر recordHttpAttempt — فشل الشبكة
     * لا يدفن أبداً مهما تكرر الإطلاق.
     */
    @Test
    fun dispatchAndHttpAttemptCountersAreSeparate() = runBlocking {
        val row = com.marina.marina.data.local.entity.OutboxEntity(
            entity = "payments", op = "insert", localUuid = "attempt-row", payload = "{}", clientTs = 1L
        )
        val id = db.outboxDao().insert(row)

        db.outboxDao().markProcessing(id, "pending", 1L, "worker")
        db.outboxDao().markProcessing(id, "completed", 2L, "worker")
        assertEquals(0, db.outboxDao().getById(id)!!.attempts)
        assertEquals(0, db.outboxDao().getById(id)!!.primaryAttempts)

        // إطلاق بلا رد (شبكة محجوبة): عدّاد انطلاق فقط.
        db.outboxDao().reserveForProcessing(id, 3L, "worker")
        assertEquals(0, db.outboxDao().getById(id)!!.attempts)
        assertEquals(1, db.outboxDao().getById(id)!!.primaryAttempts)
        db.outboxDao().recordPushDispatch(id)
        assertEquals(0, db.outboxDao().getById(id)!!.attempts)
        assertEquals(2, db.outboxDao().getById(id)!!.primaryAttempts)

        // رد HTTP فعلي: وحده يستهلك سقف الدفن.
        db.outboxDao().recordHttpAttempt(id)
        assertEquals(1, db.outboxDao().getById(id)!!.attempts)
        assertEquals(2, db.outboxDao().getById(id)!!.primaryAttempts)
    }

    /**
     * ✅ تدقيق المزامنة (2026-12-13): يثبّت أن دفن صف (استنفاد محاولات)
     * يجعله يظهر في `OutboxDao.getDeadLetterPrimary` — قبل
     * الإصلاح كان `markFailedPrimary` لا يضبط `delivered_to_primary` أبداً
     * فيبقى الصف غائباً عن قائمة المراجعة رغم دفنه فعلياً.
     */
    @Test
    fun deadLetterPrimaryIsSetAndVisibleAfterBurial() = runBlocking {
        val row = com.marina.marina.data.local.entity.OutboxEntity(
            entity = "payments", op = "insert", localUuid = "buried-row", payload = "{}", clientTs = 1L
        )
        val id = db.outboxDao().insert(row)
        // Exhaust attempts, then bury it exactly like OutboxRepository.processPending() does.
        repeat(5) { db.outboxDao().reserveForProcessing(id, 1L, "worker") }
        db.outboxDao().markDeadLetterPrimary(id, "max retry attempts reached (5)")
        db.outboxDao().markProcessing(id, "completed", 2L, "worker")

        assertTrue(db.outboxDao().getDeadLetterPrimary().first().any { it.id == id })
        assertTrue(db.outboxDao().getById(id)!!.deliveredToPrimary)
        // Buried rows must never come back through the normal push queue.
        assertTrue(db.outboxDao().getPendingPrimary().first().none { it.id == id })
    }

    /**
     * ✅ تدقيق المزامنة (2026-12-13): يثبّت أن زر "إعادة المحاولة" يعيد صفاً
     * مدفوناً فعلياً إلى طابور الدفع. قبل الإصلاح كان `retryDeadLetter` يضبط
     * أعمدة primary_* فقط ويترك `processing_status` على 'completed' (فلا
     * يطابقه `getPendingPrimary` أبداً) ويترك `attempts` على قيمته القديمة
     * المتجاوزة للسقف (فيُدفن الصف فوراً من جديد حتى لو عاد لحظياً) — الصف
     * كان يختفي صامتاً من كل الطوابير والشاشات بعد الضغط على الزر.
     */
    @Test
    fun retryDeadLetterReArmsRowInPendingPrimaryQueueWithAttemptsReset() = runBlocking {
        val row = com.marina.marina.data.local.entity.OutboxEntity(
            entity = "payments", op = "insert", localUuid = "retry-row", payload = "{}", clientTs = 1L
        )
        val id = db.outboxDao().insert(row)
        repeat(5) { db.outboxDao().reserveForProcessing(id, 1L, "worker") }
        db.outboxDao().markDeadLetterPrimary(id, "max retry attempts reached (5)")
        db.outboxDao().markProcessing(id, "completed", 2L, "worker")
        assertTrue(db.outboxDao().getPendingPrimary().first().none { it.id == id })

        db.outboxDao().retryDeadLetter(id)

        val retried = requireNotNull(db.outboxDao().getById(id))
        assertEquals("pending", retried.processingStatus)
        assertEquals(0, retried.attempts)
        assertTrue(!retried.deliveredToPrimary)
        assertTrue(db.outboxDao().getPendingPrimary().first().any { it.id == id })
        assertTrue(db.outboxDao().getDeadLetterPrimary().first().none { it.id == id })
    }
}
