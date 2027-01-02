package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.PaymentVoid
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelTimeEngine
import java.lang.reflect.Proxy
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
 * قفل الانحدار لمسار **الكتابة** لمفتاح اليوم الفندقي (`hotel_day_key`) —
 * بند P1 رقم 5 في «تقرير-تشخيص-اليوم-الفندقي.md»:
 *
 *  1. تعديل قيد بتاريخ جديد يعيد حسم المفتاح من التاريخ الجديد (والوقت
 *     قبل 14:01 يخص اليوم الفندقي السابق) ولا يترك المفتاح القديم.
 *  2. التاريخ بلا تغيير يحتفظ بالمفتاح الصريح، والمفتاح الفارغ لا يُخزَّن
 *     فارغاً أبداً — يُشتق من التاريخ أو من اليوم الفندقي الحالي.
 *  3. سجل إلغاء الدفعة (المستودع المستقل ومسار `void` الكامل) لا يخزّن
 *     مفتاحاً فارغاً/null، بل يقع على اليوم الفندقي الحالي.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class HotelDayKeyWritePathsTest {

    private lateinit var db: AppDatabase
    private lateinit var registry: SyncIngestorRegistry
    private lateinit var outbox: OutboxRepository
    private lateinit var payments: PaymentsRepositoryImpl
    private lateinit var expenses: ExpensesRepositoryImpl
    private lateinit var paymentVoids: PaymentVoidsRepositoryImpl

    private val keyPattern = Regex("^\\d{4}-\\d{2}-\\d{2}$")

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        registry = newRegistry()
        outbox = outboxRepository(context)
        val withdrawals = SalaryWithdrawalsRepositoryImpl(
            db, db.expensesDao(), db.salaryWithdrawalsDao(), db.employeesDao(), outbox
        )
        expenses = ExpensesRepositoryImpl(db, withdrawals, db.expensesDao(), db.employeesDao(), outbox)

        val enhanced = EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
            db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox, db
        )
        val derived = BookingDerivedRefreshService(
            db, db.bookingsDao(), db.paymentsDao(), db.bookingNightsDao(), enhanced, outbox
        )
        val bookings = BookingsRepositoryImpl(db, db.bookingsDao(), outbox, derived)
        payments = PaymentsRepositoryImpl(
            db.paymentsDao(), db.paymentVoidsDao(), outbox, db, bookings, UserSessionManager()
        )
        paymentVoids = PaymentVoidsRepositoryImpl(db.paymentVoidsDao(), outbox, db)
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    // ─── 1) المصروفات: update يعيد حسم المفتاح ───────────────────────────────

    @Test
    fun expenseUpdateWithChangedDateRecomputesHotelDayKey() = runBlocking {
        val id = expenses.insert(Expense(expenseType = "كهرباء", description = "فاتورة", amount = 100.0, date = "2026-12-27"))
        assertEquals("2026-12-27", db.expensesDao().getById(id)?.hotelDayKey)

        // المحرر يمرّر المفتاح القديم مع تاريخ جديد — المفتاح يُحسم من التاريخ.
        val stored = requireNotNull(db.expensesDao().getById(id)).toDomain()
        expenses.update(stored.copy(date = "2026-12-28"))
        assertEquals("2026-12-28", db.expensesDao().getById(id)?.hotelDayKey)
    }

    @Test
    fun expenseUpdateBeforeCutoffTimeShiftsToPreviousHotelDay() = runBlocking {
        val id = expenses.insert(Expense(expenseType = "ماء", description = "فاتورة", amount = 50.0, date = "2026-12-27"))
        val stored = requireNotNull(db.expensesDao().getById(id)).toDomain()

        // 2026-12-28 01:00 عدن ما زال داخل اليوم الفندقي 2026-12-27.
        expenses.update(stored.copy(date = "2026-12-28 01:00:00"))
        assertEquals("2026-12-27", db.expensesDao().getById(id)?.hotelDayKey)

        // بعد حدّ 14:01 يخص اليوم الفندقي الجديد.
        expenses.update(stored.copy(date = "2026-12-28 14:01:00"))
        assertEquals("2026-12-28", db.expensesDao().getById(id)?.hotelDayKey)
    }

    @Test
    fun expenseUpdateNeverStoresBlankOrStaleHotelDayKey() = runBlocking {
        val id = expenses.insert(Expense(expenseType = "نظافة", description = "مواد", amount = 30.0, date = "2026-12-27"))
        val stored = requireNotNull(db.expensesDao().getById(id)).toDomain()

        // مفتاح فارغ/مسافات مع تاريخ جديد: لا يبقى فارغاً ولا قديماً.
        expenses.update(stored.copy(date = "2026-12-28", hotelDayKey = ""))
        assertEquals("2026-12-28", db.expensesDao().getById(id)?.hotelDayKey)
        expenses.update(stored.copy(date = "2026-12-29", hotelDayKey = "   "))
        assertEquals("2026-12-29", db.expensesDao().getById(id)?.hotelDayKey)
        expenses.update(stored.copy(date = "2026-12-30", hotelDayKey = null))
        assertEquals("2026-12-30", db.expensesDao().getById(id)?.hotelDayKey)

        // تاريخ بلا تغيير: المفتاح الصريح يبقى، والفارغ يُشتق من التاريخ لا يُترك فارغاً.
        val afterNull = requireNotNull(db.expensesDao().getById(id)).toDomain()
        expenses.update(afterNull.copy(amount = 40.0, hotelDayKey = "2026-12-27"))
        assertEquals("2026-12-27", db.expensesDao().getById(id)?.hotelDayKey)
        expenses.update(afterNull.copy(amount = 45.0, hotelDayKey = ""))
        assertEquals("2026-12-30", db.expensesDao().getById(id)?.hotelDayKey)
    }

    // ─── 2) الدفعات: update يعيد حسم المفتاح ─────────────────────────────────

    @Test
    fun paymentUpdateWithChangedDateRecomputesHotelDayKey() = runBlocking {
        val id = payments.insert(Payment(amount = 250.0, paymentDate = "2026-12-27", paymentMethod = "نقدي", revenueType = "room"))
        assertEquals("2026-12-27", db.paymentsDao().getById(id)?.hotelDayKey)

        val stored = requireNotNull(db.paymentsDao().getById(id)).toDomain()
        payments.update(stored.copy(paymentDate = "2026-12-28"))
        assertEquals("2026-12-28", db.paymentsDao().getById(id)?.hotelDayKey)

        val moved = requireNotNull(db.paymentsDao().getById(id)).toDomain()
        payments.update(moved.copy(paymentDate = "2026-12-28 01:00:00"))
        assertEquals("2026-12-27", db.paymentsDao().getById(id)?.hotelDayKey)
    }

    @Test
    fun paymentUpdateNeverStoresBlankHotelDayKey() = runBlocking {
        val id = payments.insert(Payment(amount = 250.0, paymentDate = "2026-12-27", paymentMethod = "نقدي", revenueType = "room"))
        val stored = requireNotNull(db.paymentsDao().getById(id)).toDomain()

        payments.update(stored.copy(amount = 300.0, hotelDayKey = ""))
        assertEquals("2026-12-27", db.paymentsDao().getById(id)?.hotelDayKey)
        payments.update(stored.copy(amount = 320.0, hotelDayKey = "   "))
        val key = requireNotNull(db.paymentsDao().getById(id)).hotelDayKey.orEmpty()
        assertTrue("المفتاح لا يُخزَّن فارغاً: '$key'", key.isNotBlank() && keyPattern.matches(key))
    }

    // ─── 3) الإلغاء: سجل الإلغاء لا يخزّن مفتاحاً فارغاً ──────────────────────

    @Test
    fun paymentVoidAuditRecordFallsBackToCurrentHotelDayKey() = runBlocking {
        val id = payments.insert(Payment(amount = 180.0, paymentDate = "2026-12-27", paymentMethod = "نقدي", revenueType = "room"))
        // صف إلزامي قديم بمفتاح فارغ، ودفعته في اليوم الفندقي الحالي حتى يُسمح
        // بالإلغاء (سياق المالك: الإلغاء لليوم الفندقي الحالي فقط).
        val stored = requireNotNull(db.paymentsDao().getById(id))
        val nowIso = HotelTimeEngine.formatIso(System.currentTimeMillis())
        db.paymentsDao().update(stored.copy(hotelDayKey = "", paymentDate = nowIso))

        payments.void(id, "مدير الاختبار", "اختبار")

        val audit = db.paymentVoidsDao().getAll().first().single()
        assertEquals(HotelTimeEngine.currentHotelDayKey(), audit.hotelDayKey)
        assertTrue("المفتاح بأسكول لا أرقام عربية: ${audit.hotelDayKey}", keyPattern.matches(audit.hotelDayKey))
    }

    @Test
    fun paymentVoidsRepositoryBlankKeyFallsBackToCurrentHotelDay() = runBlocking {
        val today = HotelTimeEngine.currentHotelDayKey()
        val blankId = paymentVoids.voidPayment(
            PaymentVoid(originalPaymentUuid = "a", voidedAmount = 10, voidReason = "r", voidedBy = "b", hotelDayKey = "")
        )
        val spacesId = paymentVoids.voidPayment(
            PaymentVoid(originalPaymentUuid = "b", voidedAmount = 10, voidReason = "r", voidedBy = "b", hotelDayKey = "   ")
        )
        assertEquals(today, db.paymentVoidsDao().getById(blankId)?.hotelDayKey)
        assertEquals(today, db.paymentVoidsDao().getById(spacesId)?.hotelDayKey)
    }

    // ─── مساعدات ───────────────────────────────────────────────────────────────

    private fun newRegistry() = SyncIngestorRegistry(
        db = db, roomsDao = db.roomsDao(), bookingsDao = db.bookingsDao(),
        paymentsDao = db.paymentsDao(), expensesDao = db.expensesDao(), employeesDao = db.employeesDao(),
        debtsDao = db.debtsDao(), bookingNotesDao = db.bookingNotesDao(), bookingNightsDao = db.bookingNightsDao(),
        bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(), guestInfosDao = db.guestInfosDao(),
        shiftNotesDao = db.shiftNotesDao(), salaryCyclesDao = db.salaryCyclesDao(),
        salaryPaymentsDao = db.salaryPaymentsDao(), salaryWithdrawalsDao = db.salaryWithdrawalsDao(),
        salaryCarryOverLogsDao = db.salaryCarryOverLogsDao(), appUsersDao = db.appUsersDao(),
        devicesDao = db.devicesDao(), cashTransactionsDao = db.cashTransactionsDao(),
        auditLogsDao = db.auditLogsDao(), paymentVoidsDao = db.paymentVoidsDao(),
        priceAdjustmentsDao = db.priceAdjustmentsDao(), inventoryDao = db.inventoryDao(),
        blacklistEntriesDao = db.blacklistEntriesDao(),
        hotelDayLedgerDao = db.hotelDayLedgerDao(),
        outboxDao = db.outboxDao(),
        syncConflictsDao = db.syncConflictsDao()
    )

    private fun outboxRepository(context: Context): OutboxRepository {
        val syncPreferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        val workerApi = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in hotel-day write-path test: ${method.name}")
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
}
