package com.marina.marina.data.repository

import android.content.Context
import android.database.sqlite.SQLiteConstraintException
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.BookingPriceAdjustmentService
import java.lang.reflect.Proxy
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
 * بنود المالية العالية 4–8 على قاعدة حقيقية (Robolectric):
 * دين بلا تكرار وربط سداد، ذرية تمديد، ABORT، حارس غرفة، تجميد باتحاد.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class FinanceHighItemsRepositoryTest {

    private lateinit var db: AppDatabase
    private lateinit var outbox: OutboxRepository
    private lateinit var bookings: BookingsRepositoryImpl
    private lateinit var payments: PaymentsRepositoryImpl
    private lateinit var debts: DebtsRepositoryImpl
    private lateinit var rooms: RoomsRepositoryImpl
    private lateinit var nights: BookingNightsRepositoryImpl
    private lateinit var enhanced: EnhancedBookingCalculationService
    private lateinit var operations: BookingFinanceOperations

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
        outbox = OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(
                api = workerApi, config = CloudflareConfig(context), preferences = preferences
            ),
            preferences = preferences,
            syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
        enhanced = EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
            db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox, db
        )
        val derived = BookingDerivedRefreshService(
            db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(),
            db.bookingNightsDao(), enhanced, outbox
        )
        bookings = BookingsRepositoryImpl(db, db.bookingsDao(), outbox, derived)
        payments = PaymentsRepositoryImpl(
            db.paymentsDao(), db.paymentVoidsDao(), outbox, db, bookings, UserSessionManager()
        )
        debts = DebtsRepositoryImpl(db.debtsDao(), db, outbox)
        rooms = RoomsRepositoryImpl(db.roomsDao(), db.bookingsDao(), outbox, db)
        nights = BookingNightsRepositoryImpl(
            db, db.bookingsDao(), db.bookingNightsDao(),
            db.bookingPriceAdjustmentsDao(), db.hotelDayLedgerDao(), outbox
        )
        operations = BookingFinanceOperations(
            db, bookings, payments, rooms,
            BookingPriceAdjustmentService(bookings, rooms, nights)
        )
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private suspend fun seedRoom(number: String = "101", price: Double = 10_000.0) {
        db.roomsDao().insert(
            RoomEntity(roomNumber = number, type = "مزدوجة", price = price, status = "شاغرة")
        )
    }

    private suspend fun seedBooking(
        uuid: String = "booking-uuid-1",
        roomNumber: String = "101",
        status: String = "محجوزة",
        actualCheckout: String? = null
    ): Long = db.bookingsDao().insert(
        BookingEntity(
            roomNumber = roomNumber, guestName = "ضيف", guestPhone = "700",
            guestNationality = "يمني", checkinDate = "2026-09-01 15:00",
            checkoutDate = "2026-09-06 12:00", actualCheckout = actualCheckout,
            status = status, localUuid = uuid
        )
    )

    // ── بند 4: دين بلا تكرار + ربط سداد وإغلاق ───────────────────────

    @Test
    fun debtFromRemainingDedupesAndPaymentSettlesIt() = runBlocking {
        seedRoom()
        val bookingId = seedBooking()
        val template = Debt(
            bookingLocalId = bookingId,
            bookingUuidCache = "booking-uuid-1",
            guestName = "ضيف",
            checkinDate = "2026-09-01",
            checkoutDate = "2026-09-06",
            dateRecorded = "2026-09-06",
            debtReason = "مبلغ متبقي من إقامة - غرفة 101",
            paymentDate = "2026-09-06"
        )
        val first = debts.insertFromRemaining(template, bookingRemaining = 30_000.0)
        assertTrue(first.created)
        assertEquals(30_000.0, first.createdAmount, 0.0)

        // استدعاء ثانٍ بنفس المتبقي: لا دين مكرر.
        val second = debts.insertFromRemaining(template, bookingRemaining = 30_000.0)
        assertFalse(second.created)
        assertEquals(30_000.0, second.alreadyCoveredAmount, 0.0)
        assertEquals(1, debts.getByBookingOnce(bookingId, "booking-uuid-1").size)

        // نمو المتبقي: يُنشأ بالفرق فقط.
        val third = debts.insertFromRemaining(template, bookingRemaining = 45_000.0)
        assertEquals(15_000.0, third.createdAmount, 0.0)

        // دفعة حجز 45k تسدد الدينين وتغلقهما.
        val paymentId = payments.insert(
            Payment(
                bookingLocalId = bookingId, roomNumber = "101",
                amount = 45_000.0, paymentMethod = "نقدي"
            )
        )
        val afterPay = debts.getByBookingOnce(bookingId, "booking-uuid-1")
        assertTrue(afterPay.all { it.isSettled && it.remainingAmount == 0.0 })
        assertEquals(45_000.0, afterPay.sumOf { it.paidAmount }, 0.0)

        // إلغاء الدفعة يعيد فتح الدين بمقدار السداد.
        payments.void(paymentId, voidedBy = "مدير", voidReason = "خطأ")
        val afterVoid = debts.getByBookingOnce(bookingId, "booking-uuid-1")
        assertTrue(afterVoid.none { it.isSettled })
        assertEquals(45_000.0, afterVoid.sumOf { it.remainingAmount }, 0.0)
        assertEquals(0.0, afterVoid.sumOf { it.paidAmount }, 0.0)
    }

    // ── بند 6: ABORT + إعادة آمنة بالهوية ────────────────────────────

    @Test
    fun duplicateInsertAbortsAndRepositoryRetryIsIdempotent() = runBlocking {
        seedRoom()
        val bookingId = seedBooking()
        // DAO: إدراج ثانٍ بنفس local_uuid يرمي ولا يمحو الأصلي.
        try {
            db.bookingsDao().insert(
                BookingEntity(
                    roomNumber = "102", guestName = "آخر", guestPhone = "701",
                    guestNationality = "يمني", checkinDate = "2026-09-01 15:00",
                    status = "محجوزة", localUuid = "booking-uuid-1"
                )
            )
            fail("كان يجب أن يرمي ABORT")
        } catch (expected: SQLiteConstraintException) {
            // متوقع
        }
        assertEquals("ضيف", db.bookingsDao().getById(bookingId)?.guestName)

        try {
            val entity = PaymentEntity(
                bookingLocalId = bookingId, roomNumber = "101", amount = 100.0,
                paymentDate = "2026-09-02 15:00", paymentMethod = "نقدي", revenueType = "room",
                localUuid = "pay-uuid-1"
            )
            db.paymentsDao().insert(entity)
            db.paymentsDao().insert(entity.copy(amount = 999.0))
            fail("كان يجب أن يرمي ABORT")
        } catch (expected: SQLiteConstraintException) {
            // متوقع
        }
        assertEquals(100.0, db.paymentsDao().getByLocalUuid("pay-uuid-1")?.amount ?: 0.0, 0.0)

        // مستودع: إعادة بنفس UUID تعيد القائم بلا دفعة ثانية.
        val payment = Payment(
            bookingLocalId = bookingId, roomNumber = "101", amount = 500.0,
            paymentMethod = "نقدي", localUuid = "pay-uuid-2"
        )
        val firstId = payments.insert(payment)
        val retryId = payments.insert(payment)
        assertEquals(firstId, retryId)
        assertEquals(
            1,
            db.paymentsDao().getByBookingOnce(bookingId).count { it.localUuid == "pay-uuid-2" }
        )
    }

    // ── بند 7: حارس ازدواج الغرفة ────────────────────────────────────

    @Test
    fun roomGuardCoversCheckedInExcludesDepartedAllowsHistorical() = runBlocking {
        seedRoom()
        // نزيل checked_in حالي يحجب حجزاً نشطاً ثانياً.
        seedBooking(uuid = "b-checked-in", status = "checked_in")
        try {
            bookings.insert(
                Booking(
                    roomNumber = "101", guestName = "ثانٍ",
                    checkinDate = "2026-09-02 15:00", status = "مؤكد",
                    localUuid = "b-second"
                )
            )
            fail("كان يجب منع الازدواج")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("يوجد حجز نشط"))
        }

        // تعديل/إدراج تاريخي مكتمل في غرفة مشغولة الآن: مسموح.
        val historicalId = bookings.insert(
            Booking(
                roomNumber = "101", guestName = "قديم",
                checkinDate = "2025-01-01 15:00",
                actualCheckout = "2025-01-03 12:00",
                status = "مكتمل", localUuid = "b-historical"
            )
        )
        assertTrue(historicalId > 0)
        // تعديل التاريخي نفسه لا يُمنع.
        val historical = bookings.getById(historicalId)!!
        bookings.update(historical.copy(notes = "تصحيح تاريخي"))
    }

    @Test
    fun roomGuardIgnoresDepartedActiveStatusBooking() = runBlocking {
        seedRoom()
        // حالة نشطة لكن مغادرة فعلية مضت: لا تحجب.
        seedBooking(
            uuid = "b-departed", status = "نشط",
            actualCheckout = "2026-09-03 12:00"
        )
        val id = bookings.insert(
            Booking(
                roomNumber = "101", guestName = "جديد",
                checkinDate = "2026-09-04 15:00", status = "محجوزة",
                localUuid = "b-new"
            )
        )
        assertTrue(id > 0)
    }

    // ── بند 5: ذرية التمديد + الدفعة ─────────────────────────────────

    @Test
    fun extendAndPayRollsBackExtensionWhenPaymentFails() = runBlocking {
        seedRoom()
        val bookingId = seedBooking()
        val booking = bookings.getById(bookingId)!!
        // دفعة بهوية id صريحة مكررة ستفشل ABORT داخل المعاملة.
        val existingPaymentId = payments.insert(
            Payment(
                bookingLocalId = bookingId, roomNumber = "101",
                amount = 1_000.0, paymentMethod = "نقدي", localUuid = "pay-existing"
            )
        )
        try {
            operations.extendAndPay(
                booking.copy(checkoutDate = "2026-09-10 12:00", expectedNights = 9),
                Payment(
                    id = existingPaymentId,
                    bookingLocalId = bookingId, roomNumber = "101",
                    amount = 40_000.0, paymentMethod = "نقدي",
                    localUuid = "pay-extension"
                )
            )
            fail("كان يجب أن تفشل الدفعة")
        } catch (expected: Exception) {
            // متوقع: تعارض ABORT
        }
        val after = bookings.getById(bookingId)!!
        assertEquals("2026-09-06 12:00", after.checkoutDate)
        assertEquals(1, db.paymentsDao().getByBookingOnce(bookingId).size)
    }

    // ── بند 8: تجميد مكتملة باتحاد UUID+رقمي ─────────────────────────

    @Test
    fun frozenCompletedStayReadsUuidOnlyNights() = runBlocking {
        // سعر الغرفة الحالي 99k — التجميد يجب أن يبقي سعر الليالي 7k.
        seedRoom(price = 99_000.0)
        val bookingId = seedBooking(
            uuid = "b-frozen", status = "مكتمل",
            actualCheckout = "2026-09-03 12:00"
        )
        // ليالٍ برابط UUID فقط (booking_local_id يشير لحجز آخر).
        listOf("2026-09-01", "2026-09-02").forEachIndexed { index, day ->
            db.bookingNightsDao().insert(
                BookingNightEntity(
                    bookingLocalId = 999L,
                    hotelDayKey = day,
                    nightStart = "$day 14:01",
                    nightEnd = "$day 14:00",
                    nightlyRate = 7_000.0,
                    sequence = index + 1,
                    baseRate = 7_000.0,
                    finalRate = 7_000.0,
                    bookingUuidCache = "b-frozen",
                    localUuid = "night-frozen-$index"
                )
            )
        }
        // قراءة المستودع بالاتحاد.
        assertEquals(2, nights.getByBooking(bookingId).size)

        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        assertTrue(enhanced.refreshCompletedStay(booking))
        val refreshed = db.bookingsDao().getById(bookingId)!!
        assertEquals(14_000.0, refreshed.totalDueCached, 0.0)
    }
}
