package com.marina.marina.data.repository

import android.content.Context
import android.database.sqlite.SQLiteConstraintException
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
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

    // ── نقل الغرفة: التخفيض/الزيادة والمدفوعات تنتقل مع الحجز ───────

    @Test
    fun roomTransferMovesActiveAdjustmentsAndPaymentsWithOutboxPerRow() = runBlocking {
        // غرفتان بنفس السعر كي يعزل المثال أثر النقل عن فرق سعر الغرفة:
        // ليلة 10,000 − تخفيض 2,000 + زيادة 500 = 8,500 قبل النقل وبعده
        // (بلا الإصلاح كان المحرك يُسقط التعديلين بعد النقل فيصبح 10,000).
        seedRoom("101", price = 10_000.0)
        seedRoom("102", price = 10_000.0)
        // حجز مكتمل عمداً: النقل لا يُمنع للمكتمل.
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "700",
                guestNationality = "يمني", checkinDate = "2026-09-01 15:00",
                // مغادرة بعد حدّ 14:01 كي تُحتسب ليلة واحدة كاملة.
                checkoutDate = "2026-09-02 15:00",
                actualCheckout = "2026-09-02 15:00",
                status = "مكتمل", localUuid = "b-transfer"
            )
        )
        val otherBookingId = seedBooking(uuid = "b-other", roomNumber = "101")

        // تخفيض نشط مرتبط بـbooking_uuid فقط (بلا رقمي وبلا local_uuid أب).
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "", bookingLocalId = null,
                bookingUuid = "b-transfer", roomNumber = "101",
                amount = 2_000.0, effectiveHotelDay = "2026-09-01",
                adjustmentType = 0, adjustmentMode = "per_night",
                reason = "تخفيض متفق عليه", localUuid = "adj-discount"
            )
        )
        // زيادة نشطة مرتبطة بالرقمي فقط.
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "", bookingLocalId = bookingId,
                bookingUuid = null, roomNumber = "101",
                amount = 500.0, effectiveHotelDay = "2026-09-01",
                adjustmentType = 1, adjustmentMode = "per_night",
                reason = "زيادة متفق عليها", localUuid = "adj-surcharge"
            )
        )
        // تعديل غير نشط: أثر تاريخي لا ينتقل.
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-transfer", bookingLocalId = bookingId,
                bookingUuid = "b-transfer", roomNumber = "101",
                amount = 300.0, effectiveHotelDay = "2026-09-01",
                isActive = false, adjustmentType = 0,
                reason = "ملغي", localUuid = "adj-inactive"
            )
        )
        // تعديل حجز آخر: لا يُلمس.
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-other", bookingLocalId = otherBookingId,
                bookingUuid = "b-other", roomNumber = "101",
                amount = 700.0, effectiveHotelDay = "2026-09-01",
                adjustmentType = 0, reason = "آخر", localUuid = "adj-other"
            )
        )

        fun payment(
            uuid: String, amount: Double, localId: Long?, cache: String?,
            voided: Boolean = false, deletedAt: Long? = null
        ) = PaymentEntity(
            bookingLocalId = localId, bookingUuidCache = cache,
            roomNumber = "101", amount = amount,
            paymentDate = "2026-09-01 16:00", paymentMethod = "نقدي",
            revenueType = "room", isVoided = voided,
            deletedAt = deletedAt, localUuid = uuid
        )
        // دفعة بالرقمي فقط + دفعة بـUUID فقط = 8,500 (كامل المستحق).
        db.paymentsDao().insert(payment("pay-by-id", 6_000.0, bookingId, null))
        db.paymentsDao().insert(payment("pay-by-uuid", 2_500.0, null, "b-transfer"))
        // ملغاة غير محذوفة تنتقل أيضاً (نسبة إيرادها التاريخية تتبع الحجز).
        db.paymentsDao().insert(payment("pay-voided", 1_000.0, bookingId, "b-transfer", voided = true))
        // محذوفة (قبر) وحجز آخر: لا تُلمس.
        db.paymentsDao().insert(payment("pay-deleted", 400.0, bookingId, "b-transfer", deletedAt = 1L))
        db.paymentsDao().insert(payment("pay-other", 900.0, otherBookingId, "b-other"))

        val before = bookings.getById(bookingId)!!
        assertEquals(
            8_500.0,
            enhanced.calculateForBooking(before).financialSummary.totalDue, 0.0
        )

        bookings.update(before.copy(roomNumber = "102"))

        val after = bookings.getById(bookingId)!!
        assertEquals("102", after.roomNumber)
        // التخفيض والزيادة ما زالا مطبقين على الغرفة الجديدة.
        assertEquals(
            8_500.0,
            enhanced.calculateForBooking(after).financialSummary.totalDue, 0.0
        )
        assertEquals("102", db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-discount")?.roomNumber)
        assertEquals("102", db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-surcharge")?.roomNumber)
        assertEquals("101", db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-inactive")?.roomNumber)
        assertEquals("101", db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-other")?.roomNumber)
        // روابط الأب الناقصة أُكملت في الاتجاهين.
        val discount = db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-discount")!!
        assertEquals(bookingId, discount.bookingLocalId)
        assertEquals("b-transfer", discount.bookingLocalUuid)
        assertEquals(
            "b-transfer",
            db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-surcharge")?.bookingUuid
        )

        assertEquals("102", db.paymentsDao().getByLocalUuid("pay-by-id")?.roomNumber)
        assertEquals("102", db.paymentsDao().getByLocalUuid("pay-by-uuid")?.roomNumber)
        assertEquals("102", db.paymentsDao().getByLocalUuid("pay-voided")?.roomNumber)
        assertEquals("101", db.paymentsDao().getByLocalUuid("pay-deleted")?.roomNumber)
        assertEquals("101", db.paymentsDao().getByLocalUuid("pay-other")?.roomNumber)
        assertEquals(bookingId, db.paymentsDao().getByLocalUuid("pay-by-uuid")?.bookingLocalId)
        assertEquals("b-transfer", db.paymentsDao().getByLocalUuid("pay-by-id")?.bookingUuidCache)

        // outbox update مستقل لكل صف منقول (2 تعديل + 3 دفعات)،
        // بحمولة تحمل الغرفة الجديدة، ولا شيء لغير المنقول.
        val pending = db.outboxDao().getPendingPrimary().first()
        val adjustmentOps = pending.filter { it.entity == "booking_price_adjustments" }
        assertEquals(
            setOf("adj-discount", "adj-surcharge"),
            adjustmentOps.map { it.localUuid }.toSet()
        )
        assertTrue(adjustmentOps.all { it.op == "update" && it.payload.contains("\"102\"") })
        val paymentOps = pending.filter { it.entity == "payments" }
        assertEquals(
            setOf("pay-by-id", "pay-by-uuid", "pay-voided"),
            paymentOps.map { it.localUuid }.toSet()
        )
        assertTrue(paymentOps.all { it.op == "update" && it.payload.contains("\"102\"") })
    }

    @Test
    fun sameRoomSaveDoesNotTouchLinkedRowsOrEnqueueTransferOps() = runBlocking {
        seedRoom("101", price = 10_000.0)
        val bookingId = seedBooking(uuid = "b-same-room", roomNumber = "101")
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-same-room", bookingLocalId = bookingId,
                bookingUuid = "b-same-room", roomNumber = "101",
                amount = 1_000.0, effectiveHotelDay = "2026-09-01",
                adjustmentType = 0, reason = "تخفيض", localUuid = "adj-same"
            )
        )
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "b-same-room",
                roomNumber = "101", amount = 5_000.0,
                paymentDate = "2026-09-01 16:00", paymentMethod = "نقدي",
                revenueType = "room", localUuid = "pay-same"
            )
        )

        val booking = bookings.getById(bookingId)!!
        bookings.update(booking.copy(notes = "تعديل بلا نقل"))

        val pending = db.outboxDao().getPendingPrimary().first()
        assertTrue(pending.none { it.entity == "booking_price_adjustments" })
        assertTrue(pending.none { it.entity == "payments" })
        assertEquals(1, db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-same")?.version)
        assertEquals(1, db.paymentsDao().getByLocalUuid("pay-same")?.version)
    }

    @Test
    fun roomTransferRollsBackWhenAdvancePaymentFails() = runBlocking {
        seedRoom("101", price = 10_000.0)
        seedRoom("102", price = 10_000.0)
        val bookingId = seedBooking(uuid = "b-transfer-rollback", roomNumber = "101")
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-transfer-rollback", bookingLocalId = bookingId,
                bookingUuid = "b-transfer-rollback", roomNumber = "101",
                amount = 1_000.0, effectiveHotelDay = "2026-09-01",
                adjustmentType = 0, reason = "تخفيض", localUuid = "adj-rollback"
            )
        )
        val existingPaymentId = db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "b-transfer-rollback",
                roomNumber = "101", amount = 5_000.0,
                paymentDate = "2026-09-01 16:00", paymentMethod = "نقدي",
                revenueType = "room", localUuid = "pay-rollback"
            )
        )

        // مسار حفظ التعديل نفسه: نقل + دفعة مقدمة بهوية رقمية مكررة تفشل
        // ABORT — يجب ألا يبقى أي أثر للنقل (حجز/تعديل/دفعة/outbox).
        try {
            operations.updateBookingWithAdvance(
                booking = bookings.getById(bookingId)!!.copy(roomNumber = "102"),
                advancePayment = Payment(
                    id = existingPaymentId, bookingLocalId = bookingId,
                    roomNumber = "102", amount = 1_000.0,
                    paymentMethod = "نقدي", localUuid = "pay-advance-duplicate"
                )
            )
            fail("كان يجب أن تفشل الدفعة المقدمة")
        } catch (expected: Exception) {
            // متوقع: تعارض ABORT
        }

        assertEquals("101", bookings.getById(bookingId)?.roomNumber)
        assertEquals("101", db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-rollback")?.roomNumber)
        assertEquals("101", db.paymentsDao().getByLocalUuid("pay-rollback")?.roomNumber)
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
    }

    // ── رد نقدي للرصيد الدائن عند المغادرة (قرار المالك) ─────────────

    private suspend fun seedCreditBooking(
        uuid: String,
        paid: Double,
        roomNumber: String = "101"
    ): Long {
        val bookingId = seedBooking(uuid = uuid, roomNumber = roomNumber)
        payments.insert(
            Payment(
                bookingLocalId = bookingId, bookingUuidCache = uuid,
                roomNumber = roomNumber, amount = paid,
                paymentMethod = "نقدي", revenueType = "room",
                localUuid = "pay-$uuid"
            )
        )
        return bookingId
    }

    private fun refundPayment(bookingId: Long, uuid: String, amount: Double) = Payment(
        bookingLocalId = bookingId, bookingUuidCache = uuid,
        roomNumber = "101", amount = -amount,
        paymentMethod = "نقدي", revenueType = "room",
        notes = "رد نقدي عند المغادرة - رصيد دائن للنزيل"
    )

    @Test
    fun checkoutRefundsCreditInFullAndZeroesBalance() = runBlocking {
        seedRoom("101", price = 10_000.0)
        // مستحق 30,000 ومدفوع تراكمي 37,000 ← رصيد دائن 7,000 يُرد نقداً.
        val bookingId = seedCreditBooking("b-credit", paid = 37_000.0)
        val booking = bookings.getById(bookingId)!!

        val result = operations.checkout(
            updatedBooking = booking.copy(
                status = "مكتمل", actualCheckout = "2026-09-04 12:00",
                calculatedNights = 3
            ),
            refundPayment = refundPayment(bookingId, "b-credit", 7_000.0),
            totalDueAtCheckout = 30_000.0
        )

        assertEquals(7_000.0, result.refundAmount, 0.0)
        val rows = db.paymentsDao().getByBookingOnce(bookingId)
        // حركة سالبة واحدة مرتبطة بالUUID بمرجع الرد، بلا حذف الدفعة.
        val refund = rows.single { it.amount < 0 }
        assertEquals(-7_000.0, refund.amount, 0.0)
        assertEquals("b-credit", refund.bookingUuidCache)
        assertEquals(
            BookingFinanceOperations.CHECKOUT_REFUND_REFERENCE, refund.referenceNumber
        )
        assertEquals("نقدي", refund.paymentMethod)
        // الرصيد صفر: مجموع المقبوضات الصافي = المستحق تماماً.
        assertEquals(
            30_000.0,
            rows.filter { !it.isVoided && !it.isPendingBalance }.sumOf { it.amount },
            0.0
        )
        assertEquals("مكتمل", bookings.getById(bookingId)?.status)
        // الحركة في outbox للمزامنة.
        val pending = db.outboxDao().getPendingPrimary().first()
        assertTrue(
            pending.any {
                it.entity == "payments" && it.localUuid == refund.localUuid &&
                    it.payload.contains("CHECKOUT_REFUND")
            }
        )
    }

    @Test
    fun secondCheckoutRefundAttemptIsRejectedAtomically() = runBlocking {
        seedRoom("101", price = 10_000.0)
        val bookingId = seedCreditBooking("b-credit-twice", paid = 37_000.0)
        val booking = bookings.getById(bookingId)!!
        val completed = booking.copy(
            status = "مكتمل", actualCheckout = "2026-09-04 12:00",
            calculatedNights = 3
        )
        operations.checkout(
            updatedBooking = completed,
            refundPayment = refundPayment(bookingId, "b-credit-twice", 7_000.0),
            totalDueAtCheckout = 30_000.0
        )

        // محاولة ثانية بنسخة شاشة متقادمة: تُرفض ولا حركة ثانية.
        try {
            operations.checkout(
                updatedBooking = completed,
                refundPayment = refundPayment(bookingId, "b-credit-twice", 7_000.0),
                totalDueAtCheckout = 30_000.0
            )
            fail("كان يجب رفض الرد الثاني")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("مسبقاً"))
        }
        assertEquals(
            1,
            db.paymentsDao().getByBookingOnce(bookingId).count { it.amount < 0 }
        )

        // مبلغ متقادم قبل أي مغادرة: تغيّر المدفوع يلغي العملية كلها.
        val staleId = seedCreditBooking("b-credit-stale", paid = 40_000.0)
        val stale = bookings.getById(staleId)!!
        try {
            operations.checkout(
                updatedBooking = stale.copy(
                    status = "مكتمل", actualCheckout = "2026-09-04 12:00"
                ),
                refundPayment = refundPayment(staleId, "b-credit-stale", 7_000.0),
                totalDueAtCheckout = 30_000.0
            )
            fail("كان يجب رفض مبلغ متقادم")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("تغيّر رصيد النزيل"))
        }
        // لا مغادرة ولا رد جزئي بقيا.
        assertEquals(null, bookings.getById(staleId)?.actualCheckout)
        assertTrue(
            db.paymentsDao().getByBookingOnce(staleId).none { it.amount < 0 }
        )
    }

    @Test
    fun earlyCheckoutRefundAndVoidReversalRestoreCredit() = runBlocking {
        seedRoom("101", price = 10_000.0)
        // مدفوع 50,000 لخمس ليالٍ، مغادرة بعد ليلتين (تكلفة 20,000)
        // ← مردود مبكر 30,000.
        val bookingId = seedCreditBooking("b-early-refund", paid = 50_000.0)
        val booking = bookings.getById(bookingId)!!
        val result = operations.checkout(
            updatedBooking = booking.copy(
                status = "مكتمل", actualCheckout = "2026-09-03 12:00",
                calculatedNights = 2
            ),
            refundPayment = refundPayment(bookingId, "b-early-refund", 30_000.0)
                .copy(notes = "مردود مغادرة مبكرة - 3 ليالي غير مستخدمة"),
            totalDueAtCheckout = 20_000.0
        )
        assertEquals(30_000.0, result.refundAmount, 0.0)

        // عكس الرد بنمط void القائم يعيد الرصيد الدائن كاملاً.
        payments.void(
            result.refundPaymentId!!,
            voidedBy = "مدير", voidReason = "رد سُجّل بالخطأ"
        )
        val rows = db.paymentsDao().getByBookingOnce(bookingId)
        assertEquals(
            50_000.0,
            rows.filter { !it.isVoided && !it.isPendingBalance }.sumOf { it.amount },
            0.0
        )
        assertTrue(rows.single { it.amount < 0 }.isVoided)

        // إلغاء الدفعة الأصلية بعد رد قائم: يظهر متبقٍّ موجب بقدر
        // المستحق بدل رصيد سالب مخفي (لا ابتلاع صامت).
        val secondId = seedCreditBooking("b-void-after-refund", paid = 37_000.0)
        val second = bookings.getById(secondId)!!
        operations.checkout(
            updatedBooking = second.copy(
                status = "مكتمل", actualCheckout = "2026-09-04 12:00",
                calculatedNights = 3
            ),
            refundPayment = refundPayment(secondId, "b-void-after-refund", 7_000.0),
            totalDueAtCheckout = 30_000.0
        )
        val original = db.paymentsDao().getByBookingOnce(secondId)
            .single { it.amount > 0 }
        payments.void(original.id, voidedBy = "مدير", voidReason = "دفعة خاطئة")
        val net = db.paymentsDao().getByBookingOnce(secondId)
            .filter { !it.isVoided && !it.isPendingBalance }.sumOf { it.amount }
        // الصافي -7,000 مقابل مستحق 30,000 ← متبقٍّ 37,000 ظاهر.
        assertEquals(-7_000.0, net, 0.0)
        assertEquals(37_000.0, 30_000.0 - net, 0.0)
    }
}
