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
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelTimeEngine
import java.lang.reflect.Proxy
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * مجموعة الرصيد/الديون: سداد دين بدفعة مرتبطة ذرياً، عكس مقيّد
 * بالموزع فعلياً، تحديث كاش الحجز عند الإدراج، قراءة الدفعات باتحاد
 * id/UUID — وكل المبالغ ريالات كاملة (لا كسور عشرية).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BalanceDebtsGroupTest {

    private lateinit var db: AppDatabase
    private lateinit var bookings: BookingsRepositoryImpl
    private lateinit var payments: PaymentsRepositoryImpl
    private lateinit var sessions: UserSessionManager

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        val registry = SyncIngestorRegistry(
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
        val preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        preferences.saveDeviceId("device-a")
        val workerApi = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in local test: ${method.name}")
        } as CloudflareWorkerApi
        val outbox = OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(
                api = workerApi, config = CloudflareConfig(context), preferences = preferences
            ),
            preferences = preferences,
            syncIngestorRegistry = registry,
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
        bookings = BookingsRepositoryImpl(db, db.bookingsDao(), outbox, derived)
        sessions = UserSessionManager()
        payments = PaymentsRepositoryImpl(
            db.paymentsDao(), db.paymentVoidsDao(), outbox, db, bookings, sessions
        )
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    /** حجز مكتمل بليلة مجمدة واحدة: المستحق = [due] حتمياً. */
    private suspend fun seedCompletedBooking(uuid: String, due: Double): Long {
        db.roomsDao().insert(
            RoomEntity(roomNumber = "101", type = "مزدوجة", price = due, status = "شاغرة",
                localUuid = "room-$uuid")
        )
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "700",
                guestNationality = "يمني", checkinDate = "2026-09-01T14:01:00",
                checkoutDate = "2026-09-02T14:00:59", actualCheckout = "2026-09-02T14:00:59",
                status = "مكتمل", localUuid = uuid, calculatedNights = 1, expectedNights = 1
            )
        )
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-09-01",
                nightStart = "2026-09-01 14:01:00", nightEnd = "2026-09-02 14:00:59",
                nightlyRate = due, baseRate = due, finalRate = due,
                sequence = 1, localUuid = "night-$uuid", bookingUuidCache = uuid
            )
        )
        return bookingId
    }

    private suspend fun seedDebt(
        uuid: String,
        bookingId: Long,
        bookingUuid: String,
        total: Double,
        auto: Boolean = false,
        dateRecorded: String = "2026-09-02",
        createdAt: Long = 100L
    ): Long = db.debtsDao().insert(
        DebtEntity(
            bookingLocalId = bookingId, guestName = "ضيف",
            checkinDate = "2026-09-01", checkoutDate = "2026-09-02",
            dateRecorded = dateRecorded,
            debtReason = if (auto) "مبلغ متبقي من إقامة - غرفة 101" else "دين يدوي",
            totalAmount = total, paidAmount = 0.0, remainingAmount = total,
            paymentDate = dateRecorded, localUuid = uuid, debtUuid = uuid,
            bookingUuidCache = bookingUuid, createdAt = createdAt
        )
    )

    @Test
    fun settleDebtCreatesLinkedPaymentAtomicallyInWholeRiyals() = runBlocking {
        val bookingId = seedCompletedBooking("b-settle", due = 100_000.0)
        // مدفوع سابق 70,000 على الحجز.
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "b-settle", roomNumber = "101",
                amount = 70_000.0, paymentDate = "2026-09-01", paymentMethod = "نقدي",
                revenueType = "room", localUuid = "pay-prior"
            )
        )
        val debtId = seedDebt("debt-manual", bookingId, "b-settle", total = 30_000.0)
        // دين تلقائي آخر: السداد المرتبط لا يوزَّع عليه فلا يتضاعف.
        val autoId = seedDebt("debt-auto", bookingId, "b-settle", total = 30_000.0, auto = true)
        val debt = db.debtsDao().getById(debtId)!!.toDomain()

        // كسر مدخل يُقصّ: 30,000.75 ← دفعة 30,000 كاملة.
        val paymentId = payments.settleDebtWithPayment(
            debt = debt, amount = 30_000.75, paymentDate = "2026-09-03",
            debtNote = debt.note, paymentNotes = "سداد دين ضيف"
        )

        val payment = db.paymentsDao().getById(paymentId)!!
        assertEquals(30_000.0, payment.amount, 0.0)
        assertEquals("debt-manual", payment.linkedDebtUuid)
        assertEquals(bookingId, payment.bookingLocalId)
        assertEquals("b-settle", payment.bookingUuidCache)
        assertEquals("101", payment.roomNumber)

        val settled = db.debtsDao().getById(debtId)!!
        assertEquals(30_000.0, settled.paidAmount, 0.0)
        assertEquals(0.0, settled.remainingAmount, 0.0)
        assertEquals(1, settled.isSettled)

        // لا توزيع تلقائي مكرر على الدين التلقائي.
        val auto = db.debtsDao().getById(autoId)!!
        assertEquals(0.0, auto.paidAmount, 0.0)
        assertEquals(30_000.0, auto.remainingAmount, 0.0)

        // كاش الحجز حدّث داخل المعاملة: 70,000 + 30,000 = 100,000.
        val booking = db.bookingsDao().getById(bookingId)!!
        assertEquals(100_000.0, booking.totalPaidCached, 0.0)
        assertEquals(0.0, booking.remainingBalanceCached, 0.0)
    }

    @Test
    fun partialLinkedPaymentAndVoidReverseOnlyLinkedDebt() = runBlocking {
        val bookingId = seedCompletedBooking("b-partial", due = 80_000.0)
        val manualId = seedDebt("debt-m", bookingId, "b-partial", total = 40_000.0)
        val autoId = seedDebt("debt-a", bookingId, "b-partial", total = 40_000.0, auto = true)
        val debt = db.debtsDao().getById(manualId)!!.toDomain()

        val today = HotelTimeEngine.currentHotelDayKey()
        val paymentId = payments.settleDebtWithPayment(
            debt = debt, amount = 15_000.9, paymentDate = today,
            debtNote = """{"payments":[{"amount":15000,"date":"$today","note":""}]}""",
            paymentNotes = "دفعة جزئية"
        )
        assertEquals(15_000.0, db.paymentsDao().getById(paymentId)!!.amount, 0.0)
        var manual = db.debtsDao().getById(manualId)!!
        assertEquals(15_000.0, manual.paidAmount, 0.0)
        assertEquals(25_000.0, manual.remainingAmount, 0.0)
        assertEquals(0, manual.isSettled)
        assertTrue(manual.note!!.contains("15000"))
        // الدين التلقائي لم يُمسّ.
        assertEquals(40_000.0, db.debtsDao().getById(autoId)!!.remainingAmount, 0.0)

        payments.void(paymentId, voidedBy = "مدير", voidReason = "خطأ")
        manual = db.debtsDao().getById(manualId)!!
        assertEquals(0.0, manual.paidAmount, 0.0)
        assertEquals(40_000.0, manual.remainingAmount, 0.0)
        assertEquals(0, manual.isSettled)
        assertEquals(40_000.0, db.debtsDao().getById(autoId)!!.remainingAmount, 0.0)
        assertEquals(0.0, db.debtsDao().getById(autoId)!!.paidAmount, 0.0)
    }

    @Test
    fun voidUnlinkedPaymentReversesOnlyItsFifoShare() = runBlocking {
        val bookingId = seedCompletedBooking("b-fifo", due = 20_000.0)
        val d1 = seedDebt("debt-1", bookingId, "b-fifo", 10_000.0, auto = true,
            dateRecorded = "2026-09-01", createdAt = 100L)
        val d2 = seedDebt("debt-2", bookingId, "b-fifo", 10_000.0, auto = true,
            dateRecorded = "2026-09-02", createdAt = 101L)

        val today = HotelTimeEngine.currentHotelDayKey()
        val p1 = payments.insert(Payment(bookingLocalId = bookingId, roomNumber = "101",
            amount = 10_000.0, paymentDate = today, hotelDayKey = today,
            paymentMethod = "نقدي", localUuid = "pay-1"))
        // كاش الحجز بعد الإدراج مباشرة.
        assertEquals(10_000.0, db.bookingsDao().getById(bookingId)!!.totalPaidCached, 0.0)
        val p2 = payments.insert(Payment(bookingLocalId = bookingId, roomNumber = "101",
            amount = 10_000.0, paymentDate = today, hotelDayKey = today,
            paymentMethod = "نقدي", localUuid = "pay-2"))
        assertEquals(20_000.0, db.bookingsDao().getById(bookingId)!!.totalPaidCached, 0.0)
        assertEquals(1, db.debtsDao().getById(d1)!!.isSettled)
        assertEquals(1, db.debtsDao().getById(d2)!!.isSettled)

        // إلغاء الأولى يعيد فتح الدين الأول فقط — لا الثاني الذي سددته الثانية.
        payments.void(p1, voidedBy = "مدير", voidReason = "خطأ")
        var first = db.debtsDao().getById(d1)!!
        var second = db.debtsDao().getById(d2)!!
        assertEquals(0.0, first.paidAmount, 0.0)
        assertEquals(10_000.0, first.remainingAmount, 0.0)
        assertEquals(0, first.isSettled)
        assertEquals(10_000.0, second.paidAmount, 0.0)
        assertEquals(0.0, second.remainingAmount, 0.0)
        assertEquals(1, second.isSettled)
        assertEquals(10_000.0, db.bookingsDao().getById(bookingId)!!.totalPaidCached, 0.0)

        payments.void(p2, voidedBy = "مدير", voidReason = "خطأ")
        first = db.debtsDao().getById(d1)!!
        second = db.debtsDao().getById(d2)!!
        assertEquals(10_000.0, first.remainingAmount, 0.0)
        assertEquals(0.0, second.paidAmount, 0.0)
        assertEquals(10_000.0, second.remainingAmount, 0.0)
        assertEquals(0, second.isSettled)
    }

    @Test
    fun insertRefreshesCacheAndGetByBookingUnionsUuid() = runBlocking {
        val bookingId = seedCompletedBooking("b-union", due = 50_000.0)
        // دفعة عبر جهاز آخر: UUID فقط، معرف محلي لا يطابق الحجز.
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = 999_999L, bookingUuidCache = "b-union", roomNumber = "101",
                amount = 20_000.0, paymentDate = "2026-09-01", paymentMethod = "نقدي",
                revenueType = "room", localUuid = "pay-uuid-only"
            )
        )
        assertEquals(listOf("pay-uuid-only"),
            payments.getByBooking(bookingId).first().map { it.localUuid })
        assertEquals(listOf("pay-uuid-only"),
            payments.getByBookingOnce(bookingId).map { it.localUuid })

        payments.insert(Payment(bookingLocalId = bookingId, roomNumber = "101",
            amount = 12_000.75, paymentMethod = "نقدي", localUuid = "pay-local"))
        val booking = db.bookingsDao().getById(bookingId)!!
        // 20,000 (UUID) + 12,000 (مقصوصة من 12,000.75) = 32,000؛ متبقي 18,000.
        assertEquals(32_000.0, booking.totalPaidCached, 0.0)
        assertEquals(18_000.0, booking.remainingBalanceCached, 0.0)
        assertEquals(2, payments.getByBookingOnce(bookingId).size)
    }

    @Test
    fun settleExceedingRemainingFailsAtomicallyWithoutPayment() = runBlocking {
        val bookingId = seedCompletedBooking("b-over", due = 5_000.0)
        val debtId = seedDebt("debt-over", bookingId, "b-over", total = 5_000.0)
        val debt = db.debtsDao().getById(debtId)!!.toDomain()
        try {
            payments.settleDebtWithPayment(
                debt = debt, amount = 6_000.0, paymentDate = "2026-09-03",
                debtNote = null, paymentNotes = "سداد"
            )
            fail("كان يجب رفض تجاوز المتبقي")
        } catch (expected: IllegalArgumentException) {
            // متوقع
        }
        assertTrue(db.paymentsDao().getByBookingOnce(bookingId).isEmpty())
        val after = db.debtsDao().getById(debtId)!!
        assertEquals(0.0, after.paidAmount, 0.0)
        assertEquals(5_000.0, after.remainingAmount, 0.0)
        assertFalse(after.isSettled == 1)
    }

    @Test
    fun pendingLegacyPaymentExcludedUntilManualConfirm() = runBlocking {
        val bookingId = seedCompletedBooking("b-pending", due = 10_000.0)
        val pendingId = db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "b-pending",
                roomNumber = "101", amount = 4_000.0, paymentDate = "2026-09-01",
                paymentMethod = "نقدي", revenueType = "room",
                isPendingBalance = true, localUuid = "pay-pending-legacy"
            )
        )
        bookings.refreshFinancialCache(bookingId)
        var booking = db.bookingsDao().getById(bookingId)!!
        // مستبعدة من المدفوع والمتبقي حتى الحسم اليدوي.
        assertEquals(0.0, booking.totalPaidCached, 0.0)
        assertEquals(10_000.0, booking.remainingBalanceCached, 0.0)

        // بلا صلاحية حسم: رفض وبقاء الاستبعاد.
        try {
            payments.confirmPendingBalance(pendingId)
            fail("كان يجب رفض الحسم بلا صلاحية")
        } catch (expected: IllegalStateException) {
            // متوقع
        }
        assertTrue(db.paymentsDao().getById(pendingId)!!.isPendingBalance)

        // مخوّل يؤكدها: تدخل الاحتساب ويُحدَّث الكاش ويُدرج outbox.
        sessions.startSession(AuthUser(id = 1, username = "mgr", userType = "manager"))
        payments.confirmPendingBalance(pendingId)
        val confirmed = db.paymentsDao().getById(pendingId)!!
        assertFalse(confirmed.isPendingBalance)
        booking = db.bookingsDao().getById(bookingId)!!
        assertEquals(4_000.0, booking.totalPaidCached, 0.0)
        assertEquals(6_000.0, booking.remainingBalanceCached, 0.0)
        assertTrue(
            db.outboxDao().getPendingPrimary().first().any {
                it.entity == "payments" && it.op == "update" &&
                    it.localUuid == "pay-pending-legacy"
            }
        )
        // تأكيد ثانٍ لا-عمل: لا احتساب مزدوج.
        payments.confirmPendingBalance(pendingId)
        assertEquals(4_000.0, db.bookingsDao().getById(bookingId)!!.totalPaidCached, 0.0)
        sessions.endSession()
    }
}
