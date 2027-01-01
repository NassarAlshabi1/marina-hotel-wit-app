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
import com.marina.marina.domain.model.AuthUser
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
    private lateinit var derived: BookingDerivedRefreshService
    private lateinit var priceAdjustments: GuestPriceAdjustmentService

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
        derived = BookingDerivedRefreshService(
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
        priceAdjustments = GuestPriceAdjustmentService(
            db, nights, rooms, enhanced, derived, outbox, db.auditLogsDao()
        )
        operations = BookingFinanceOperations(
            db, bookings, payments, rooms, priceAdjustments, enhanced
        )
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private suspend fun seedRoom(number: String = "101", price: Double = 10_000.0) {
        db.roomsDao().insert(
            RoomEntity(roomNumber = number, type = "مزدوجة", price = price, status = "شاغرة", localUuid = "room-$number")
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
    fun completedRoomCorrectionKeepsAdjustmentHistoryAndPayments() = runBlocking {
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
                checkoutDate = "2026-09-02 12:00",
                actualCheckout = "2026-09-02 12:00",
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
        // ملغاة غير محذوفة: غرفتها نسبة إيراد تاريخية لا تنتقل.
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
        // حجز مكتمل مجمّد: تصحيح رقم الغرفة لا يعيد كتابة تاريخ
        // التعديلات؛ تبقى منسوبة لغرفة مقطعها 101 وتُحسب بربط الحجز.
        assertEquals("101", db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-discount")?.roomNumber)
        assertEquals("101", db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-surcharge")?.roomNumber)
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

        // المدفوعات القائمة لا تُعاد كتابة غرفتها: إيرادها التاريخي
        // يبقى منسوباً لغرفة 101 التي قُبض فيها.
        assertEquals("101", db.paymentsDao().getByLocalUuid("pay-by-id")?.roomNumber)
        assertEquals("101", db.paymentsDao().getByLocalUuid("pay-by-uuid")?.roomNumber)
        assertEquals("101", db.paymentsDao().getByLocalUuid("pay-voided")?.roomNumber)
        assertEquals("101", db.paymentsDao().getByLocalUuid("pay-deleted")?.roomNumber)
        assertEquals("101", db.paymentsDao().getByLocalUuid("pay-other")?.roomNumber)

        // outbox update لإكمال روابط التعديلين فقط، ولا عملية دفعات.
        val pending = db.outboxDao().getPendingPrimary().first()
        val adjustmentOps = pending.filter { it.entity == "booking_price_adjustments" }
        assertEquals(
            setOf("adj-discount", "adj-surcharge"),
            adjustmentOps.map { it.localUuid }.toSet()
        )
        assertTrue(adjustmentOps.all { it.op == "update" })
        val paymentOps = pending.filter { it.entity == "payments" }
        assertTrue(paymentOps.isEmpty())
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
                transferDecision = com.marina.marina.domain.util
                    .GuestSettlementEngine.TransferDecision.CONTINUE,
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
        // هوية الرد الجديد بصيغة Dart (جيل 0)، لا صيغة Kotlin القديمة.
        assertEquals("9c638a1b-0c24-5ba7-81bb-6b9b5691f146", refund.localUuid)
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
    fun backdatedCheckoutRecomputesRefundAfterVoidingExtraNight() = runBlocking {
        seedRoom("101", price = 10_000.0)
        // دخول 2026-09-02 الساعة 01:00 (يُسند لليوم الفندقي السابق)
        // ومغادرة فعلية 2026-09-03 الساعة 12:00 (قبل حد 14:01):
        // المستحق الصحيح لليلتين 20,000، لكن
        // شاشة تأكيد المغادرة القديمة ما زالت تعرض ليلة تلقائية زائدة
        // فتُظهر مستحق 30,000 ورداً أولياً 7,000.
        val bookingId = seedCreditBooking("b-backdated-refund", paid = 37_000.0)
        db.bookingsDao().getById(bookingId)!!.let { seeded ->
            db.bookingsDao().update(seeded.copy(checkinDate = "2026-09-02 01:00"))
        }
        // إدراج الدفعة في seedCreditBooking يحدث الكاش وقد يولّد ليالي
        // حسب ساعة الجهاز الحالية؛ أزلها كي تكون بذرة هذا السيناريو
        // حتمية ولا تصطدم بالليلة نفسها على المفتاح الطبيعي.
        db.bookingNightsDao().deleteByBooking(bookingId)
        // بعد عبور 14:01 في 2026-09-03 أضيفت ليلة بهذا المفتاح،
        // وهو اليوم الفندقي التالي لخروج النزيل الحقيقي.
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-09-03",
                nightStart = "2026-09-03 14:01", nightEnd = "2026-09-04 14:00",
                nightlyRate = 10_000.0, sequence = 3, baseRate = 10_000.0,
                finalRate = 10_000.0, bookingUuidCache = "b-backdated-refund",
                localUuid = "night-extra-backdated"
            )
        )
        val booking = bookings.getById(bookingId)!!
        // الرد المطلوب متسق مع لقطة الشاشة، لكن المستحق المعاد
        // حسابه بعد إلغاء الليلة الزائدة 20,000 ← رد كامل 17,000.
        val result = operations.checkout(
            updatedBooking = booking.copy(
                status = "مكتمل", actualCheckout = "2026-09-03 12:00",
                calculatedNights = 2
            ),
            refundPayment = refundPayment(bookingId, "b-backdated-refund", 7_000.0),
            totalDueAtCheckout = 30_000.0
        )
        assertEquals(17_000.0, result.refundAmount, 0.0)
        val refund = db.paymentsDao().getByBookingOnce(bookingId).single { it.amount < 0 }
        assertEquals(-17_000.0, refund.amount, 0.0)
        assertTrue(db.bookingNightsDao().getByLocalUuid("night-extra-backdated")!!.deletedAt != null)
        assertEquals("مكتمل", bookings.getById(bookingId)?.status)
    }

    @Test
    fun backdatedCheckoutWithZeroScreenCreditStillRefundsVoidedNight() = runBlocking {
        seedRoom("101", price = 10_000.0)
        // دفع مسبق كامل 30,000 لثلاث ليالٍ: رصيد الشاشة صفر فلا رد
        // متوقع منها، لكن المغادرة الرجعية تلغي الليلة الزائدة
        // فيصير المستحق 20,000 والدائن 10,000 — يجب إنشاء الحركة
        // داخل المعاملة لا بقاء مال النزيل بلا رد.
        for ((uuid, passTemplate) in listOf(
            "b-backdated-zero-credit" to true,
            // بلا قالب رد ولا لقطة مستحق أصلاً (مستدعٍ آخر): إعادة
            // الحساب وحدها تنشئ الحركة.
            "b-backdated-no-template" to false
        )) {
            val bookingId = seedCreditBooking(uuid, paid = 30_000.0)
            db.bookingsDao().getById(bookingId)!!.let { seeded ->
                db.bookingsDao().update(seeded.copy(checkinDate = "2026-09-02 01:00"))
            }
            db.bookingNightsDao().deleteByBooking(bookingId)
            db.bookingNightsDao().insert(
                BookingNightEntity(
                    bookingLocalId = bookingId, hotelDayKey = "2026-09-03",
                    nightStart = "2026-09-03 14:01", nightEnd = "2026-09-04 14:00",
                    nightlyRate = 10_000.0, sequence = 3, baseRate = 10_000.0,
                    finalRate = 10_000.0, bookingUuidCache = uuid,
                    localUuid = "night-extra-$uuid"
                )
            )
            val booking = bookings.getById(bookingId)!!
            val result = operations.checkout(
                updatedBooking = booking.copy(
                    status = "مكتمل", actualCheckout = "2026-09-03 12:00",
                    calculatedNights = 2
                ),
                refundPayment = if (passTemplate) {
                    refundPayment(bookingId, uuid, 0.0)
                } else {
                    null
                },
                totalDueAtCheckout = if (passTemplate) 30_000.0 else null
            )
            assertEquals(10_000.0, result.refundAmount, 0.0)
            assertTrue(result.refundPaymentId != null)
            val rows = db.paymentsDao().getByBookingOnce(bookingId)
            val refund = rows.single { it.amount < 0 }
            assertEquals(-10_000.0, refund.amount, 0.0)
            assertEquals(
                BookingFinanceOperations.CHECKOUT_REFUND_REFERENCE,
                refund.referenceNumber
            )
            // الصافي بعد الرد = مستحق الليلتين تماماً.
            assertEquals(
                20_000.0,
                rows.filter { !it.isVoided && !it.isPendingBalance }
                    .sumOf { it.amount },
                0.0
            )
            assertTrue(
                db.bookingNightsDao().getByLocalUuid("night-extra-$uuid")!!
                    .deletedAt != null
            )
            assertEquals("مكتمل", bookings.getById(bookingId)?.status)
        }
    }

    @Test
    fun futureCheckoutIsRejectedAtomically() = runBlocking {
        seedRoom("101", price = 10_000.0)
        val bookingId = seedCreditBooking("b-future-checkout", paid = 30_000.0)
        val booking = bookings.getById(bookingId)!!
        val future = com.marina.marina.domain.util.HotelTimeEngine.formatIso(
            System.currentTimeMillis() + 86_400_000L
        )
        try {
            operations.checkout(
                updatedBooking = booking.copy(
                    status = "مكتمل", actualCheckout = future,
                    calculatedNights = 3
                ),
                refundPayment = refundPayment(bookingId, "b-future-checkout", 0.0),
                totalDueAtCheckout = 30_000.0
            )
            fail("كان يجب رفض مغادرة مستقبلية")
        } catch (expected: IllegalArgumentException) {
            assertTrue(expected.message!!.contains("مستقبلي"))
        }
        // لا مغادرة ولا حركة رد بقيا.
        assertEquals(null, bookings.getById(bookingId)?.actualCheckout)
        assertTrue(
            db.paymentsDao().getByBookingOnce(bookingId).none { it.amount < 0 }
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

    // ── تقرير الوكيل الخارجي 2026-12-22: تفاوض/حذف/تعديل ──────────

    @Test
    fun negotiatedIncreaseRebuildsCanonicallyInOneTransaction() = runBlocking {
        seedRoom("101", price = 10_000.0)
        // حجز نشط بليلتين منقضيتين/جاريتين: التفاوض العادي لا يمس
        // حجزاً مكتملاً مجمّداً، وسريانه صريح من يوم الدخول هنا.
        val today = java.time.LocalDate.parse(
            com.marina.marina.domain.util.HotelTimeEngine.currentHotelDayKey()
        )
        val checkinDay = today.minusDays(1)
        val bookingId = seedBooking(uuid = "b-negotiated", roomNumber = "101")
        val seeded = db.bookingsDao().getById(bookingId)!!
        db.bookingsDao().update(
            seeded.copy(
                discount = 1_000.0, discountType = "per_night",
                checkinDate = "$checkinDay 15:00",
                checkoutDate = "${today.plusDays(4)} 12:00"
            )
        )
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-negotiated", bookingLocalId = bookingId,
                bookingUuid = "b-negotiated", roomNumber = "101",
                amount = 1_000.0, effectiveHotelDay = checkinDay.toString(),
                adjustmentType = 0, reason = "خصم", localUuid = "adj-neg-discount"
            )
        )
        // دفتر قديم متراكم خطأً: إعادة البناء الكنونية لا تجمع فوقه.
        for ((index, day) in listOf(checkinDay, today).withIndex()) {
            db.bookingNightsDao().insert(
                BookingNightEntity(
                    bookingLocalId = bookingId, hotelDayKey = day.toString(),
                    nightStart = "${day}T14:01:00", nightEnd = "${day}T14:01:00",
                    nightlyRate = 19_999.0, sequence = index + 1,
                    baseRate = 10_000.0, adjustment = 9_999.0,
                    finalRate = 19_999.0, bookingUuidCache = "b-negotiated",
                    localUuid = "night-neg-$index"
                )
            )
        }

        // التفاوض عبر خدمة التسوية وحدها: مدير كامل لرجعي من
        // الدخول، سبب صريح، وإقرار جمع الخصم الإرثي القائم.
        priceAdjustments.negotiate(
            bookingId = bookingId,
            increasePerNight = 500,
            fromDay = checkinDay,
            reason = "تفاوض سعر الغرفة من شاشة الدفع",
            user = AuthUser(username = "manager", userType = "manager"),
            legacyAcknowledged = true
        )

        val nightsAfter = db.bookingNightsDao()
            .getByBookingOrUuid(bookingId, "b-negotiated")
        // 10,000 − خصم إداري 1,000 − تعديل خصم 1,000 + زيادة 500.
        assertEquals(listOf(8_500.0, 8_500.0), nightsAfter.map { it.finalRate })
        assertEquals(17_000.0, db.bookingsDao().getById(bookingId)?.totalDueCached ?: -1.0, 0.0)
        val pending = db.outboxDao().getPendingPrimary().first()
        assertTrue(pending.any { it.entity == "booking_price_adjustments" && it.op == "insert" })
        // قرار المالك: الليالي المعاد بناؤها وإجماليات الحجز تُرفع عند
        // تعديل السعر نفسه (لا بعد كل مزامنة).
        assertEquals(
            setOf("night-neg-0", "night-neg-1"),
            pending.filter { it.entity == "booking_nights" && it.op == "update" }
                .map { it.localUuid }.toSet()
        )
        val totals = pending.single { it.entity == "bookings" && it.op == "update" }
        assertTrue(totals.payload.contains("__upload_booking_totals"))
        assertTrue(totals.payload.contains("17000"))
    }

    @Test
    fun softDeleteAdjustmentsAndNightsLeavesNoOrphans() = runBlocking {
        seedRoom("101", price = 10_000.0)
        val bookingId = seedBooking(uuid = "b-delete-cascade", roomNumber = "101")
        for ((uuid, active) in listOf("adj-del-active" to true, "adj-del-inactive" to false)) {
            db.bookingPriceAdjustmentsDao().insert(
                BookingPriceAdjustmentEntity(
                    bookingLocalUuid = "b-delete-cascade", bookingLocalId = bookingId,
                    bookingUuid = "b-delete-cascade", roomNumber = "101",
                    amount = 500.0, effectiveHotelDay = "2026-09-01",
                    isActive = active, adjustmentType = 1, reason = "زيادة",
                    localUuid = uuid
                )
            )
        }
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-09-01",
                nightStart = "2026-09-01T14:01:00", nightEnd = "2026-09-02T14:01:00",
                nightlyRate = 10_500.0, sequence = 1, baseRate = 10_000.0,
                adjustment = 500.0, finalRate = 10_500.0,
                bookingUuidCache = "b-delete-cascade", localUuid = "night-del"
            )
        )

        nights.softDeleteAdjustmentsAndNightsForBooking(bookingId, "b-delete-cascade")

        for (uuid in listOf("adj-del-active", "adj-del-inactive")) {
            val row = db.bookingPriceAdjustmentsDao().getByLocalUuid(uuid)!!
            assertTrue(row.deletedAt != null && !row.isActive)
        }
        val night = db.bookingNightsDao().getByLocalUuid("night-del")!!
        assertTrue(night.deletedAt != null)
        val pending = db.outboxDao().getPendingPrimary().first()
        assertEquals(
            setOf("adj-del-active", "adj-del-inactive"),
            pending.filter { it.entity == "booking_price_adjustments" && it.op == "delete" }
                .map { it.localUuid }.toSet()
        )
        assertTrue(
            pending.any {
                it.entity == "booking_nights" && it.op == "delete" &&
                    it.localUuid == "night-del"
            }
        )
    }

    @Test
    fun updateAdjustmentEditsAllFieldsAndRejectsBadRange() = runBlocking {
        seedRoom("101", price = 10_000.0)
        val bookingId = seedBooking(uuid = "b-edit-adjustment", roomNumber = "101")
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-edit-adjustment", bookingLocalId = bookingId,
                bookingUuid = "b-edit-adjustment", roomNumber = "101",
                amount = 500.0, effectiveHotelDay = "2026-09-01",
                adjustmentType = 0, adjustmentMode = "per_night",
                reason = "قديم", localUuid = "adj-edit-full"
            )
        )

        val bad = runCatching {
            nights.updateAdjustment(
                "adj-edit-full", 700.0, "2026-09-05", "2026-09-01",
                1, "total", "جديد"
            )
        }.exceptionOrNull()
        assertTrue(bad is IllegalArgumentException)
        assertEquals(500.0, db.bookingPriceAdjustmentsDao()
            .getByLocalUuid("adj-edit-full")?.amount ?: -1.0, 0.0)

        nights.updateAdjustment(
            "adj-edit-full", 700.0, "2026-09-02", "2026-09-04",
            1, "total", "جديد"
        )
        val row = db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-edit-full")!!
        assertEquals(700.0, row.amount, 0.0)
        assertEquals("2026-09-02", row.effectiveHotelDay)
        assertEquals("2026-09-04", row.endHotelDay)
        assertEquals(1, row.adjustmentType)
        assertEquals("total", row.adjustmentMode)
        assertEquals("جديد", row.reason)
    }

    @Test
    fun retryingCreateBookingWithAdvanceSameUuidIsIdempotent() = runBlocking {
        seedRoom("105", price = 15_000.0)
        val bookingUuid = "b-idempotent-retry-1"
        val paymentUuid = "p-idempotent-retry-1"
        val requestBooking = Booking(
            roomNumber = "105",
            guestName = "نزيل اختبار الإعادة",
            guestIdNumber = "123456",
            guestPhone = "967700000000",
            guestNationality = "يمني",
            checkinDate = "2026-10-01 14:00:00",
            status = "محجوزة",
            expectedNights = 1,
            calculatedNights = 1,
            hotelDayCheckin = "2026-10-01",
            localUuid = bookingUuid
        )
        val requestAdvance = Payment(
            roomNumber = "105",
            amount = 5_000.0,
            paymentDate = "2026-10-01 14:05:00",
            paymentMethod = "نقدي",
            revenueType = "deposit",
            localUuid = paymentUuid
        )

        val firstId = operations.createBookingWithAdvance(requestBooking, requestAdvance)
        val secondId = operations.createBookingWithAdvance(requestBooking, requestAdvance)

        assertEquals(firstId, secondId)
        val bookingRows = db.bookingsDao().getAllOnce().filter { it.localUuid == bookingUuid }
        assertEquals(1, bookingRows.size)
        val paymentRows = db.paymentsDao().getAllOnce().filter { it.localUuid == paymentUuid }
        assertEquals(1, paymentRows.size)

        val pending = db.outboxDao().getPendingPrimary().first()
        assertEquals(
            1,
            pending.count {
                it.entity == "bookings" && it.op == "insert" && it.localUuid == bookingUuid
            }
        )
        assertEquals(
            1,
            pending.count {
                it.entity == "payments" && it.op == "insert" && it.localUuid == paymentUuid
            }
        )
    }
}
