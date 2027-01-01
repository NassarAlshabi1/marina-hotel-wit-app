package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.DebtEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.IdGen
import com.marina.marina.presentation.debts.DebtsUiState
import java.lang.reflect.Proxy
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * انحدار الإصلاح الجذري: UUID/مزامنة/مدفوعات بسيناريوهات الأرقام
 * نفسها (300/450، 40,000-15,000=25,000، 10,000، 6,000+6,000).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncPaymentsRootFixTest {

    private lateinit var db: AppDatabase
    private lateinit var outbox: OutboxRepository
    private lateinit var payments: PaymentsRepositoryImpl
    private lateinit var debts: DebtsRepositoryImpl
    private lateinit var preferences: SyncPreferences
    private lateinit var registry: SyncIngestorRegistry
    private lateinit var cloudflare: CloudflareSyncService

    @Before
    fun open() {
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
            auditLogsDao = db.auditLogsDao(), paymentVoidsDao = db.paymentVoidsDao(),
            priceAdjustmentsDao = db.priceAdjustmentsDao(),
            inventoryDao = db.inventoryDao(),
            blacklistEntriesDao = db.blacklistEntriesDao(),
            hotelDayLedgerDao = db.hotelDayLedgerDao(),
            outboxDao = db.outboxDao(), syncConflictsDao = db.syncConflictsDao()
        )
        preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        preferences.saveDeviceId("device-a")
        val workerApi = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call: ${method.name}")
        } as CloudflareWorkerApi
        cloudflare = CloudflareSyncService(
            api = workerApi, config = CloudflareConfig(context),
            preferences = preferences
        )
        outbox = OutboxRepository(
            outboxDao = db.outboxDao(), syncService = cloudflare,
            preferences = preferences, syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
        val enhanced = EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
            db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox, db
        )
        val derived = BookingDerivedRefreshService(
            db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(),
            db.bookingNightsDao(), enhanced, outbox
        )
        val bookings = BookingsRepositoryImpl(db, db.bookingsDao(), outbox, derived)
        payments = PaymentsRepositoryImpl(
            db.paymentsDao(), db.paymentVoidsDao(), outbox, db, bookings,
            UserSessionManager()
        )
        debts = DebtsRepositoryImpl(db.debtsDao(), db, outbox)
    }

    @After
    fun close() = db.close()

    private suspend fun seedBooking(
        uuid: String,
        due: Double,
        remainingCache: Double = due
    ): Long {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "101", type = "مزدوجة", price = due,
                status = "شاغرة", localUuid = "room-$uuid-${System.nanoTime()}"
            )
        )
        val id = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "700",
                guestNationality = "يمني",
                checkinDate = "2026-09-01T14:01:00",
                checkoutDate = "2026-09-02T14:00:59",
                actualCheckout = "2026-09-02T14:00:59",
                status = "مكتمل", localUuid = uuid,
                calculatedNights = 1, expectedNights = 1,
                remainingBalanceCached = remainingCache
            )
        )
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = id, hotelDayKey = "2026-09-01",
                nightStart = "2026-09-01 14:01:00",
                nightEnd = "2026-09-02 14:00:59",
                nightlyRate = due, baseRate = due, finalRate = due,
                sequence = 1, localUuid = "night-$uuid-$id",
                bookingUuidCache = uuid.ifBlank { null }
            )
        )
        return id
    }

    private suspend fun seedDebt(
        uuid: String,
        bookingId: Long,
        bookingUuid: String,
        total: Double,
        reason: String = "دين من حجز الغرفة 101"
    ): Long = db.debtsDao().insert(
        DebtEntity(
            bookingLocalId = bookingId, guestName = "ضيف",
            guestPhone = "777123456",
            checkinDate = "2026-09-01", checkoutDate = "2026-09-02",
            dateRecorded = "2026-09-02", debtReason = reason,
            totalAmount = total, paidAmount = 0.0, remainingAmount = total,
            paymentDate = "2026-09-02", localUuid = uuid, debtUuid = uuid,
            bookingUuidCache = bookingUuid.ifBlank { null }, createdAt = 100L
        )
    )

    @Test
    fun blankUuidBookings300And450DoNotStealEachOthersNight() = runBlocking {
        try {
            IdGen.bookingNightUuid("", "2026-09-01")
            fail("UUID حجز فارغ يجب أن يُرفض")
        } catch (expected: IllegalArgumentException) {
            // متوقع
        }
        // جهازان بنفس UUID الحجز: نفس هوية الليلة الحتمية.
        assertEquals(
            IdGen.bookingNightUuid("booking-x", "2026-09-01"),
            IdGen.bookingNightUuid("booking-x", "2026-09-01")
        )
        val a = seedBooking("", 300.0)
        val b = seedBooking("", 450.0)
        val nightA = IdGen.bookingNightUuidOrRandom("", "2026-09-01")
        val nightB = IdGen.bookingNightUuidOrRandom("", "2026-09-01")
        assertNotEquals(nightA, nightB)
        assertFalse(
            IdGen.ownsDeterministicRow(
                rowBookingLocalId = a, rowBookingUuidCache = null,
                bookingLocalId = b, bookingLocalUuid = ""
            )
        )
        val rowsA = db.bookingNightsDao().getByBooking(a)
        val rowsB = db.bookingNightsDao().getByBooking(b)
        assertEquals(300.0, rowsA.single().finalRate, 0.0)
        assertEquals(450.0, rowsB.single().finalRate, 0.0)
        assertEquals(a, rowsA.single().bookingLocalId)
        assertEquals(b, rowsB.single().bookingLocalId)
    }

    @Test
    fun pullCheckpointCommitsCursorEpochAndFlagsTogether() {
        preferences.commitPullCheckpoint(
            cursor = 123L, cursorUuid = "row-uuid", epoch = "epoch-2",
            fullReplayPending = true, fullSyncComplete = false
        )
        assertEquals(123L, preferences.getLastPullCursor())
        assertEquals("row-uuid", preferences.getLastPullCursorUuid())
        assertEquals("epoch-2", preferences.getSyncEpoch())
        assertTrue(preferences.isFullReplayPending())
        assertFalse(preferences.isFullSyncComplete())
    }

    @Test
    fun adoptLocalFailureKeepsConflictAndReportsFailure() = runBlocking {
        val id = db.syncConflictsDao().insert(
            SyncConflictEntity(
                logId = 1L, targetTable = "employees", uuid = "",
                resolution = "test", localPayload = """{"name":"x"}""",
                remotePayload = "{}", createdAt = "2026-09-01"
            )
        )
        val entry = db.syncConflictsDao().getById(id)!!
        val result = ConflictResolutionRepository(
            db.syncConflictsDao(), outbox, registry, cloudflare
        ).adoptLocal(entry)
        assertTrue(result.isFailure)
        assertTrue(db.syncConflictsDao().getById(id) != null)
    }

    @Test
    fun reconcile40000After15000ReductionBecomes25000() = runBlocking {
        val bookingId = seedBooking("b-reconcile", 40_000.0)
        val debtId = seedDebt("debt-40k", bookingId, "b-reconcile", 40_000.0)
        val deficit = DebtReconciliation.reconcileBookingRemaining(
            db, outbox, bookingId, "b-reconcile", 25_000.0
        )
        assertEquals(0.0, deficit, 0.0)
        val debt = db.debtsDao().getById(debtId)!!
        assertEquals(25_000.0, debt.totalAmount, 0.0)
        assertEquals(25_000.0, debt.remainingAmount, 0.0)
    }

    @Test
    fun manualBookingDebtSettledByBookingPaymentAndNotDuplicated() =
        runBlocking {
            val bookingId = seedBooking("b-manual", 10_000.0)
            val debtId = seedDebt("debt-manual", bookingId, "b-manual", 10_000.0)
            // دين يدوي ثانٍ فوق تغطية كاملة يرفضه المستودع نفسه.
            try {
                debts.insert(
                    Debt(
                        bookingLocalId = bookingId, guestName = "ضيف",
                        debtReason = "دين من حجز الغرفة 101",
                        totalAmount = 10_000.0, remainingAmount = 10_000.0,
                        localUuid = "debt-manual-2"
                    )
                )
                fail("كان يجب منع دين متبقٍّ مكرر")
            } catch (expected: IllegalArgumentException) {
                // متوقع
            }
            val today = HotelTimeEngine.currentHotelDayKey()
            payments.insert(
                Payment(
                    bookingLocalId = bookingId, roomNumber = "101",
                    amount = 10_000.0, paymentDate = today,
                    hotelDayKey = today, paymentMethod = "نقدي",
                    localUuid = "pay-manual"
                )
            )
            val debt = db.debtsDao().getById(debtId)!!
            assertEquals(1, debt.isSettled)
            assertEquals(0.0, debt.remainingAmount, 0.0)
            // تحديث عام لا يفتح المسدد.
            try {
                debts.update(debt.toDomain().copy(isSettled = false))
                fail("كان يجب منع فتح دين مسدد بتحديث عام")
            } catch (expected: IllegalStateException) {
                // متوقع
            }
            assertEquals(1, db.debtsDao().getById(debtId)!!.isSettled)
        }

    @Test
    fun fifoVoidAfterCancelledPaymentReopens10000() = runBlocking {
        val bookingId = seedBooking("b-fifo1", 10_000.0)
        val debtId = seedDebt("debt-fifo1", bookingId, "b-fifo1", 10_000.0)
        val today = HotelTimeEngine.currentHotelDayKey()
        val p1 = payments.insert(
            Payment(
                bookingLocalId = bookingId, roomNumber = "101",
                amount = 10_000.0, paymentDate = today, hotelDayKey = today,
                paymentMethod = "نقدي", localUuid = "pay-fifo1-a"
            )
        )
        payments.void(p1, voidedBy = "مدير", voidReason = "خطأ")
        assertEquals(10_000.0, db.debtsDao().getById(debtId)!!.remainingAmount, 0.0)
        val p2 = payments.insert(
            Payment(
                bookingLocalId = bookingId, roomNumber = "101",
                amount = 10_000.0, paymentDate = today, hotelDayKey = today,
                paymentMethod = "نقدي", localUuid = "pay-fifo1-b"
            )
        )
        assertEquals(1, db.debtsDao().getById(debtId)!!.isSettled)
        payments.void(p2, voidedBy = "مدير", voidReason = "خطأ")
        val debt = db.debtsDao().getById(debtId)!!
        assertEquals(0, debt.isSettled)
        assertEquals(10_000.0, debt.remainingAmount, 0.0)
        assertEquals(0.0, debt.paidAmount, 0.0)
    }

    @Test
    fun fifoVoidSecond6000On10000Leaves4000() = runBlocking {
        val bookingId = seedBooking("b-fifo2", 10_000.0)
        val debtId = seedDebt("debt-fifo2", bookingId, "b-fifo2", 10_000.0)
        val today = HotelTimeEngine.currentHotelDayKey()
        payments.insert(
            Payment(
                bookingLocalId = bookingId, roomNumber = "101",
                amount = 6_000.0, paymentDate = today, hotelDayKey = today,
                paymentMethod = "نقدي", localUuid = "pay-fifo2-a"
            )
        )
        val p2 = payments.insert(
            Payment(
                bookingLocalId = bookingId, roomNumber = "101",
                amount = 6_000.0, paymentDate = today, hotelDayKey = today,
                paymentMethod = "نقدي", localUuid = "pay-fifo2-b"
            )
        )
        assertEquals(1, db.debtsDao().getById(debtId)!!.isSettled)
        payments.void(p2, voidedBy = "مدير", voidReason = "خطأ")
        val debt = db.debtsDao().getById(debtId)!!
        // المطبق من الثانية 4,000 فقط: المتبقي 4,000 لا 6,000.
        assertEquals(4_000.0, debt.remainingAmount, 0.0)
        assertEquals(6_000.0, debt.paidAmount, 0.0)
        assertEquals(0, debt.isSettled)
    }

    @Test
    fun debtSearchEnglishDigitsAndPassportA1234567() {
        val debt = Debt(
            id = 1, guestName = "ضيف", guestPhone = "٧٧٧١٢٣٤٥٦",
            checkinDate = "٢٠٢٦-٠٩-٠١", checkoutDate = "2026-09-02",
            dateRecorded = "2026-09-02", debtReason = "دين من حجز",
            totalAmount = 40_000.0, remainingAmount = 40_000.0,
            paymentDate = "2026-09-02"
        )
        assertEquals(
            1,
            DebtsUiState(debts = listOf(debt), searchQuery = "40000")
                .filtered.size
        )
        assertEquals(
            1,
            DebtsUiState(debts = listOf(debt), searchQuery = "٤٠٠٠٠")
                .filtered.size
        )
        assertEquals(
            1,
            DebtsUiState(debts = listOf(debt), searchQuery = "777123456")
                .filtered.size
        )
        assertEquals("A1234567", CurrencyFormatter.normalizeIdInput("A1234567"))
        assertEquals(
            "A1234567",
            CurrencyFormatter.normalizeIdInput("A١٢٣٤٥٦٧")
        )
        assertEquals(
            "2026-09-01",
            CurrencyFormatter.forceEnglishDigits("٢٠٢٦-٠٩-٠١")
        )
    }

    @Test
    fun legacyBlankDebtUpdateSavesRandomUuidBeforeEnqueue() = runBlocking {
        val bookingId = seedBooking("b-legacy", 5_000.0)
        val debtId = db.debtsDao().insert(
            DebtEntity(
                bookingLocalId = bookingId, guestName = "ضيف",
                checkinDate = "2026-09-01", checkoutDate = "2026-09-02",
                dateRecorded = "2026-09-02", debtReason = "دين يدوي",
                totalAmount = 5_000.0, paidAmount = 0.0, remainingAmount = 5_000.0,
                paymentDate = "2026-09-02", localUuid = ""
            )
        )
        val stored = db.debtsDao().getById(debtId)!!
        debts.update(stored.toDomain().copy(guestName = "ضيف محدث"))
        val after = db.debtsDao().getById(debtId)!!
        assertTrue(after.localUuid.isNotBlank())
        assertFalse(after.localUuid.startsWith("repair:"))
        val queued = db.outboxDao().getPendingPrimary().first()
            .filter { it.entity == "debts" }
        assertTrue(queued.any { it.localUuid == after.localUuid })
    }
}
