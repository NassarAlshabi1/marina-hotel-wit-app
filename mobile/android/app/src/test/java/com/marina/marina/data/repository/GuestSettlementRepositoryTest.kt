package com.marina.marina.data.repository

import android.content.Context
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
import com.marina.marina.data.remote.PushWireContract
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.GuestSettlementEngine
import com.marina.marina.domain.util.HotelTimeEngine
import java.lang.reflect.Proxy
import java.time.LocalDate
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * تكامل خطة التسوية على قاعدة حقيقية: خدمة إدارة الضيوف بحرّاسها
 * وتدقيقها وoutbox، ونقل الغرفة بالمقاطع بقرار صريح — الحالات
 * 5 و6 و10 و12 و15 من قائمة الخطة الإلزامية.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class GuestSettlementRepositoryTest {

    private lateinit var db: AppDatabase
    private lateinit var bookings: BookingsRepositoryImpl
    private lateinit var service: GuestPriceAdjustmentService
    private lateinit var enhanced: EnhancedBookingCalculationService
    private lateinit var registry: SyncIngestorRegistry

    private val today: LocalDate =
        LocalDate.parse(HotelTimeEngine.currentHotelDayKey())
    private val admin = AuthUser(username = "admin", userType = "admin")
    private val employeeWithKey = AuthUser(
        username = "emp", userType = "employee",
        permissions = listOf("payments.discount")
    )
    private val managerNoKey = AuthUser(
        username = "manager", userType = "manager"
    )

    @Before
    fun openInMemoryDatabase() {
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
                api = workerApi, config = CloudflareConfig(context),
                preferences = preferences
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
        val rooms = RoomsRepositoryImpl(db.roomsDao(), db.bookingsDao(), outbox, db)
        val nights = BookingNightsRepositoryImpl(
            db, db.bookingsDao(), db.bookingNightsDao(),
            db.bookingPriceAdjustmentsDao(), db.hotelDayLedgerDao(), outbox
        )
        service = GuestPriceAdjustmentService(
            db, nights, rooms, enhanced, derived, outbox, db.auditLogsDao()
        )
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private suspend fun seedRoom(number: String, price: Double) {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = number, type = "مزدوجة", price = price,
                status = "شاغرة", localUuid = "room-$number"
            )
        )
    }

    private suspend fun seedBooking(
        uuid: String = "b-settle",
        actualCheckout: String? = null,
        status: String = "محجوزة"
    ): Long {
        seedRoom("101", 15_000.0)
        seedRoom("102", 20_000.0)
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "700",
                guestNationality = "يمني",
                checkinDate = "${today.minusDays(2)} 15:00",
                checkoutDate = "${today.plusDays(10)} 12:00",
                actualCheckout = actualCheckout,
                status = status, localUuid = uuid
            )
        )
        // دفتر ليالٍ مخزن بأساس معروف للماضي (لا سعر حالي صامت).
        for (offset in 2 downTo 0) {
            val day = today.minusDays(offset.toLong())
            db.bookingNightsDao().insert(
                BookingNightEntity(
                    bookingLocalId = bookingId,
                    hotelDayKey = day.toString(),
                    nightStart = "$day 14:01",
                    nightEnd = "${day.plusDays(1)} 14:00",
                    nightlyRate = 15_000.0, baseRate = 15_000.0,
                    finalRate = 15_000.0,
                    // تسلسل 1..3 زمنياً كما يكتبه الإنتاج؛ تركه 0
                    // يجعل الدفتر متسخاً فيُرفض ويظهر أساس الماضي
                    // مجهولاً رغم وجود صفوفه المخزنة.
                    sequence = 3 - offset,
                    bookingUuidCache = uuid,
                    localUuid = "night-$uuid-$day"
                )
            )
        }
        return bookingId
    }

    private suspend fun activeAdjustments(bookingId: Long, uuid: String) =
        db.bookingPriceAdjustmentsDao().getActiveByBookingOrId(bookingId, uuid)

    // إضافة مؤرخة + تخفيض بمعنى إيقاف الزيادة + تدقيق وoutbox.
    @Test
    fun addIncreaseThenStopToBaseWithAuditAndOutbox() = runBlocking {
        val bookingId = seedBooking()
        service.add(
            bookingId,
            GuestPriceAdjustmentService.Draft(
                amount = 2_000, type = 1, mode = "per_night",
                fromDay = today.minusDays(1), toDay = null,
                reason = "اتفاق موثق"
            ),
            user = admin
        )
        val increase = activeAdjustments(bookingId, "b-settle").single()
        assertEquals(today.minusDays(1).toString(), increase.effectiveHotelDay)

        // مبلغ جزئي لا يُفسَّر إيقافاً كاملاً صامتاً.
        try {
            service.reduceFromSurcharge(
                increase.localUuid, amount = 1_000, fromDay = today,
                meaning = GuestSettlementEngine.ReductionMeaning
                    .STOP_INCREASE_TO_BASE,
                lumpToDay = null, reason = "تخفيض", user = admin
            )
            fail("كان يجب رفض إيقاف جزئي بمعنى الإيقاف الكامل")
        } catch (expected: IllegalArgumentException) {
            assertTrue(expected.message!!.contains("الكامل"))
        }

        service.reduceFromSurcharge(
            increase.localUuid, amount = 2_000, fromDay = today,
            meaning = GuestSettlementEngine.ReductionMeaning
                .STOP_INCREASE_TO_BASE,
            lumpToDay = null, reason = "عودة للسعر الأصلي", user = admin
        )
        val stopped = activeAdjustments(bookingId, "b-settle").single()
        assertEquals(today.minusDays(1).toString(), stopped.endHotelDay)
        val pending = db.outboxDao().getPendingPrimary().first()
        assertTrue(pending.any { it.entity == "audit_logs" })
        assertTrue(pending.any { it.entity == "booking_price_adjustments" })
    }

    // 10) خصم يجعل ليلة صفراً يُرفض قبل الحفظ ولا يُكتب شيء.
    @Test
    fun freeNightDiscountRejectedBeforeSave() = runBlocking {
        val bookingId = seedBooking()
        try {
            service.add(
                bookingId,
                GuestPriceAdjustmentService.Draft(
                    amount = 15_000, type = 0, mode = "per_night",
                    fromDay = today, toDay = null, reason = "خصم كامل"
                ),
                user = admin
            )
            fail("كان يجب رفض ليلة مجانية")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("ريال واحد"))
        }
        assertTrue(activeAdjustments(bookingId, "b-settle").isEmpty())
    }

    // زيادة قبل يوم الدخول الفندقي تُرفض قبل الحفظ.
    @Test
    fun increaseBeforeCheckinRejectedBeforeSave() = runBlocking {
        val bookingId = seedBooking()
        try {
            service.add(
                bookingId,
                GuestPriceAdjustmentService.Draft(
                    amount = 1_000, type = 1, mode = "per_night",
                    fromDay = today.minusDays(3), toDay = null,
                    reason = "قبل الدخول"
                ),
                user = admin
            )
            fail("كان يجب رفض زيادة قبل يوم الدخول")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("قبل يوم دخول"))
        }
        assertTrue(activeAdjustments(bookingId, "b-settle").isEmpty())
    }

    // 12+15) مكتمل مجمّد عادياً، والرجعي للمدير الكامل ولو بلا مفتاح.
    @Test
    fun completedFrozenAndRetroactiveManagerOnly() = runBlocking {
        val bookingId = seedBooking(
            actualCheckout = "${today.minusDays(1)} 12:00", status = "مكتمل"
        )
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-settle", bookingLocalId = bookingId,
                bookingUuid = "b-settle", roomNumber = "101",
                amount = 2_000.0,
                effectiveHotelDay = today.minusDays(2).toString(),
                adjustmentType = 1, reason = "زيادة", localUuid = "adj-old"
            )
        )
        try {
            service.add(
                bookingId,
                GuestPriceAdjustmentService.Draft(
                    amount = 1_000, type = 1, mode = "per_night",
                    fromDay = today, toDay = null, reason = "زيادة"
                ),
                user = admin
            )
            fail("كان يجب تجميد الحجز المكتمل")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("مجمّد"))
        }
        // موظف بالمفتاح لا يصحح رجعياً؛ مدير بلا مفتاح كامل.
        try {
            service.retroactiveCancel(
                "adj-old", "خطأ إدخال", employeeWithKey
            )
            fail("كان يجب رفض الإلغاء الرجعي لغير المدير")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("للمدير فقط"))
        }
        service.retroactiveCancel("adj-old", "خطأ إدخال موثق", managerNoKey)
        assertTrue(activeAdjustments(bookingId, "b-settle").isEmpty())
        // تعطيل موثّق لا حذف: الصف باقٍ غير نشط.
        val row = db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-old")
        assertEquals(false, row?.isActive)
    }

    // 6) نقل بلا قرار يُرفض، وباستمرار يُغلق مقطع ويُفتح آخر
    // والمدفوعات تبقى بغرفتها التاريخية.
    @Test
    fun transferNeedsDecisionAndContinueSegments() = runBlocking {
        val bookingId = seedBooking()
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-settle", bookingLocalId = bookingId,
                bookingUuid = "b-settle", roomNumber = "101",
                amount = 2_000.0,
                effectiveHotelDay = today.minusDays(1).toString(),
                adjustmentType = 1, reason = "زيادة", localUuid = "adj-move"
            )
        )
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "b-settle",
                roomNumber = "101", amount = 15_000.0,
                paymentDate = "${today.minusDays(2)} 16:00",
                paymentMethod = "نقدي", revenueType = "room", localUuid = "pay-before-move"
            )
        )
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        try {
            bookings.update(booking.copy(roomNumber = "102"))
            fail("كان يجب طلب قرار استمرار/إيقاف صريح")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("قراراً صريحاً"))
        }
        assertEquals("101", db.bookingsDao().getById(bookingId)?.roomNumber)

        bookings.update(
            booking.copy(roomNumber = "102"),
            transferDecision = GuestSettlementEngine.TransferDecision.CONTINUE,
            actorName = "مدير"
        )
        assertEquals("102", db.bookingsDao().getById(bookingId)?.roomNumber)
        val segments = activeAdjustments(bookingId, "b-settle")
            .sortedBy { it.effectiveHotelDay }
        assertEquals(2, segments.size)
        assertEquals("101", segments[0].roomNumber)
        assertEquals(today.minusDays(1).toString(), segments[0].endHotelDay)
        assertEquals("102", segments[1].roomNumber)
        assertEquals(today.toString(), segments[1].effectiveHotelDay)
        val payment = db.paymentsDao().getByBookingOnce(bookingId).single()
        assertEquals("101", payment.roomNumber)
        val pending = db.outboxDao().getPendingPrimary().first()
        assertTrue(pending.any { it.entity == "audit_logs" })
        // تدقيق النقل بفرق مستحق فعلي: ليلة النقل 20,000+2,000
        // بدل 15,000+2,000 على الأفق المنقضي نفسه.
        val audit = db.auditLogsDao().getAllOnce()
            .single { it.operationType == "room_transfer" }
        assertEquals(5_000L, audit.amountImpact)
    }

    // P0: تفاوض الدفع داخل عقد التسوية وخصم الدفع تعديل مؤرخ.
    @Test
    fun negotiateAndSettlementDiscountInsideContract() = runBlocking {
        val bookingId = seedBooking()
        val noKey = AuthUser(username = "emp2", userType = "employee")
        try {
            service.negotiate(
                bookingId, 1_000, today, "اتفاق", noKey
            )
            fail("تفاوض بلا صلاحية يجب أن يُرفض")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("صلاحية"))
        }
        try {
            service.negotiate(
                bookingId, 1_000, today.minusDays(2),
                "اتفاق رجعي", employeeWithKey
            )
            fail("زيادة رجعية لغير المدير يجب أن تُرفض")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("صلاحية") || expected.message!!.contains("للمدير فقط"))
        }
        try {
            service.negotiate(
                bookingId, 1_000, today, "  ", managerNoKey
            )
            fail("سبب التفاوض إلزامي")
        } catch (expected: IllegalArgumentException) {
            assertTrue(expected.message!!.contains("إلزامي"))
        }
        assertTrue(
            service.negotiate(
                bookingId, 1_000, today.minusDays(2),
                "اتفاق موثق من الدخول", managerNoKey
            )
        )
        service.addSettlementDiscount(
            bookingId, 2_000, "خصم تسوية موثق", employeeWithKey
        )
        val booking = db.bookingsDao().getById(bookingId)!!
        // لا خصم إرثي جديد ولا تحويل صامت.
        assertEquals(0.0, booking.discount, 0.0)
        val adjustments = activeAdjustments(bookingId, "b-settle")
        assertTrue(adjustments.any {
            it.adjustmentType == 0 && it.adjustmentMode == "total" &&
                it.amount == 2_000.0
        })
        val audits = db.auditLogsDao().getAllOnce()
        assertTrue(audits.any {
            it.operationType == "price_adjustment_negotiated"
        })
        assertTrue(audits.any {
            it.operationType == "price_adjustment_settlement_discount"
        })
    }

    // P0: مكتمل بالحالة ولو بلا actualCheckout مجمّد عادياً.
    @Test
    fun completedByStatusWithoutActualCheckoutFrozen() = runBlocking {
        val bookingId = seedBooking(status = "مكتمل")
        try {
            service.add(
                bookingId,
                GuestPriceAdjustmentService.Draft(
                    amount = 1_000, type = 1, mode = "per_night",
                    fromDay = today, toDay = null, reason = "زيادة"
                ),
                user = admin
            )
            fail("كان يجب تجميد المكتمل بالحالة")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("مجمّد"))
        }
    }

    // تساوي التسوية عبر الأسطح لنفس fixture: إدارة الضيوف
    // (currentSettlement/preview) والدفع/المغادرة/التقارير/
    // Telegram (enhanced + withRecomputedBalances) وبيانات
    // تقرير الضيف/PDF (BookingFinancials.calculate).
    @Test
    fun settlementEqualAcrossSurfacesForSameFixture() = runBlocking {
        val bookingId = seedBooking()
        db.bookingsDao().getById(bookingId)!!.let { seeded ->
            db.bookingsDao().update(
                seeded.copy(
                    discount = 1_000.0, discountType = "per_night",
                    discountStartDate = today.minusDays(1).toString()
                )
            )
        }
        service.add(
            bookingId,
            GuestPriceAdjustmentService.Draft(
                amount = 2_000, type = 1, mode = "per_night",
                fromDay = today.minusDays(1), toDay = null,
                reason = "زيادة موثقة", roomNumber = "101"
            ),
            user = admin, legacyAcknowledged = true
        )
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "b-settle",
                roomNumber = "101", amount = 20_000.0,
                paymentDate = "${today.minusDays(1)} 16:00",
                paymentMethod = "نقدي", revenueType = "room", localUuid = "pay-surface"
            )
        )
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "b-settle",
                roomNumber = "101", amount = 99_000.0,
                paymentDate = "${today.minusDays(1)} 17:00",
                paymentMethod = "نقدي", revenueType = "room", localUuid = "pay-voided",
                isVoided = true
            )
        )
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val guests = service.currentSettlement(bookingId)
        val preview = service.preview(
            bookingId,
            db.bookingPriceAdjustmentsDao()
                .getActiveByBookingOrId(bookingId, "b-settle")
                .map { it.toDomain() }
        )
        val enhancedSummary =
            enhanced.calculateForBooking(booking).financialSummary
        val recomputed = enhanced.withRecomputedBalances(listOf(booking))
            .single()
        val (nights, adjustments) = enhanced.settlementInputs(booking)
        val payments = db.paymentsDao()
            .getByBookingOrUuidOnce(bookingId, "b-settle")
            .map { it.toDomain() }
        val reportSummary = BookingFinancials.calculate(
            booking, 15_000.0, payments,
            nights = nights, adjustments = adjustments
        )
        // 3 ليالٍ: 15,000 + (15,000+2,000-1,000) ×2 = 47,000.
        assertEquals(47_000L, guests.totalDue)
        assertEquals(20_000L, guests.paid)
        assertEquals(27_000L, guests.remaining)
        assertEquals(guests.totalDue, preview.before.totalDue)
        assertEquals(
            guests.totalDue.toDouble(), enhancedSummary.totalDue, 0.0
        )
        assertEquals(
            guests.paid.toDouble(), enhancedSummary.totalPaid, 0.0
        )
        assertEquals(
            guests.remaining.toDouble(),
            enhancedSummary.remainingBalance, 0.0
        )
        assertEquals(guests.totalDue.toDouble(), recomputed.totalDueCached, 0.0)
        assertEquals(
            guests.remaining.toDouble(),
            recomputed.remainingBalanceCached, 0.0
        )
        assertEquals(guests.totalDue.toDouble(), reportSummary.totalAmount, 0.0)
        assertEquals(guests.paid.toDouble(), reportSummary.paidAmount, 0.0)
        assertEquals(
            guests.remaining.toDouble(), reportSummary.remainingAmount, 0.0
        )
        // تدقيق الإضافة كامل العقد: قبل/بعد/فترة/مقطع/سبب/منفذ/فرق.
        val audit = db.auditLogsDao().getAllOnce()
            .single { it.operationType == "price_adjustment_add" }
        assertTrue(audit.previousState!!.contains("\"exists\":false"))
        for (field in listOf(
            "segment_room_number", "period_from_hotel_day",
            "period_to_hotel_day", "reason", "performed_by",
            "due_before", "due_after", "due_difference"
        )) {
            assertTrue("ينقص حقل تدقيق $field", audit.newState!!.contains(field))
        }
        assertEquals(4_000L, audit.amountImpact)
    }

    // تكافؤ التجميع المسبق للتقارير مع الحساب حجزاً حجزاً.
    @Test
    fun recomputedBalancesBatchMatchesPerBooking() = runBlocking {
        seedRoom("101", 15_000.0)
        val ids = mutableListOf<Long>()
        for (index in 0 until 30) {
            val uuid = "b-batch-$index"
            val id = db.bookingsDao().insert(
                BookingEntity(
                    roomNumber = "101", guestName = "ضيف $index",
                    guestPhone = "700", guestNationality = "يمني",
                    checkinDate = "${today.minusDays(2)} 15:00",
                    checkoutDate = "${today.plusDays(5)} 12:00",
                    status = "محجوزة", localUuid = uuid,
                    discount = if (index % 4 == 0) 500.0 else 0.0,
                    discountType = "per_night"
                )
            )
            ids += id
            for (offset in 2 downTo 0) {
                val day = today.minusDays(offset.toLong())
                db.bookingNightsDao().insert(
                    BookingNightEntity(
                        bookingLocalId = id, hotelDayKey = day.toString(),
                        nightStart = "$day 14:01",
                        nightEnd = "${day.plusDays(1)} 14:00",
                        nightlyRate = 15_000.0, baseRate = 15_000.0,
                        finalRate = 15_000.0, sequence = 3 - offset,
                        bookingUuidCache = uuid,
                        localUuid = "night-$uuid-$day"
                    )
                )
            }
            if (index % 3 == 0) {
                db.bookingPriceAdjustmentsDao().insert(
                    BookingPriceAdjustmentEntity(
                        bookingLocalUuid = uuid, bookingLocalId = id,
                        bookingUuid = uuid, roomNumber = "101",
                        amount = 1_000.0,
                        effectiveHotelDay = today.minusDays(1).toString(),
                        adjustmentType = 1, reason = "زيادة",
                        localUuid = "adj-$uuid"
                    )
                )
            }
            db.paymentsDao().insert(
                PaymentEntity(
                    bookingLocalId = id, bookingUuidCache = uuid,
                    roomNumber = "101", amount = 10_000.0 + index,
                    paymentDate = "${today.minusDays(1)} 16:00",
                    paymentMethod = "نقدي", revenueType = "room", localUuid = "pay-$uuid"
                )
            )
        }
        val bookingsList = ids.map { db.bookingsDao().getById(it)!!.toDomain() }
        val batched = enhanced.withRecomputedBalances(bookingsList)
        for ((booking, recomputed) in bookingsList.zip(batched)) {
            val single = enhanced.calculateForBooking(booking)
                .financialSummary
            assertEquals(single.totalDue, recomputed.totalDueCached, 0.0)
            assertEquals(
                single.remainingBalance,
                recomputed.remainingBalanceCached, 0.0
            )
            assertEquals(
                single.totalNights, recomputed.totalNightsCached
            )
        }
    }

    // محاكاة جهازين أوفلاين على مستوى العقد: تعديل + نقل محليان
    // في الجهاز الأول -> حمولات outbox الفعلية -> تطبيقها في
    // قاعدة/محرك ثانٍ عبر مستقبل المزامنة -> نفس الماضي والرصيد.
    // لا ادعاء جهاز فعلي.
    @Test
    fun twoDeviceOfflineContractViaOutboxPayloads() = runBlocking {
        val bookingId = seedBooking()
        // الجهاز الثاني: نفس خط الأساس المتزامن قبل الانقطاع.
        val context = ApplicationProvider.getApplicationContext<Context>()
        val db2 = Room.inMemoryDatabaseBuilder(
            context, AppDatabase::class.java
        ).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries().build()
        try {
            val registry2 = SyncIngestorRegistry(
                db = db2, roomsDao = db2.roomsDao(),
                bookingsDao = db2.bookingsDao(),
                paymentsDao = db2.paymentsDao(),
                expensesDao = db2.expensesDao(),
                employeesDao = db2.employeesDao(),
                debtsDao = db2.debtsDao(),
                bookingNotesDao = db2.bookingNotesDao(),
                bookingNightsDao = db2.bookingNightsDao(),
                bookingPriceAdjustmentsDao =
                    db2.bookingPriceAdjustmentsDao(),
                guestInfosDao = db2.guestInfosDao(),
                shiftNotesDao = db2.shiftNotesDao(),
                salaryCyclesDao = db2.salaryCyclesDao(),
                salaryPaymentsDao = db2.salaryPaymentsDao(),
                salaryWithdrawalsDao = db2.salaryWithdrawalsDao(),
                salaryCarryOverLogsDao = db2.salaryCarryOverLogsDao(),
                appUsersDao = db2.appUsersDao(),
                devicesDao = db2.devicesDao(),
                cashTransactionsDao = db2.cashTransactionsDao(),
                auditLogsDao = db2.auditLogsDao(),
                paymentVoidsDao = db2.paymentVoidsDao(),
                priceAdjustmentsDao = db2.priceAdjustmentsDao(),
                inventoryDao = db2.inventoryDao(),
                blacklistEntriesDao = db2.blacklistEntriesDao(),
                hotelDayLedgerDao = db2.hotelDayLedgerDao(),
                outboxDao = db2.outboxDao(),
                syncConflictsDao = db2.syncConflictsDao()
            )
            db2.roomsDao().insert(
                RoomEntity(
                    roomNumber = "101", type = "مزدوجة", price = 15_000.0,
                    status = "محجوزة", localUuid = "room-101"
                )
            )
            db2.roomsDao().insert(
                RoomEntity(
                    roomNumber = "102", type = "مزدوجة", price = 20_000.0,
                    status = "شاغرة", localUuid = "room-102"
                )
            )
            val booking2Id = db2.bookingsDao().insert(
                db.bookingsDao().getById(bookingId)!!.copy(id = 0)
            )
            for (night in db.bookingNightsDao()
                .getByBookingOrUuid(bookingId, "b-settle")) {
                db2.bookingNightsDao().insert(
                    night.copy(id = 0, bookingLocalId = booking2Id)
                )
            }

            // أوفلاين في الأول: زيادة من أمس ثم نقل باستمرار.
            service.add(
                bookingId,
                GuestPriceAdjustmentService.Draft(
                    amount = 2_000, type = 1, mode = "per_night",
                    fromDay = today.minusDays(1), toDay = null,
                    reason = "اتفاق أوفلاين"
                ),
                user = admin
            )
            val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
            bookings.update(
                booking.copy(roomNumber = "102"),
                transferDecision =
                    GuestSettlementEngine.TransferDecision.CONTINUE,
                actorName = "مدير"
            )
            val first = service.currentSettlement(bookingId)

            // حمولات outbox الفعلية بترتيبها إلى مستقبل الثاني.
            val pending = db.outboxDao().getPendingPrimary().first()
                .sortedBy { it.id }
                .filter {
                    it.entity in setOf(
                        "bookings", "booking_price_adjustments",
                        "booking_nights", "rooms", "audit_logs"
                    )
                }
            assertTrue(pending.isNotEmpty())
            // حمولة outbox المخزنة تحمل مفاتيح camelCase؛ ما يصل
            // الجهاز الثاني فعلياً هو صف السلك بعد PushWireContract
            // (snake_case) ثم ختم الخادم last_modified. تغذية الحمولة
            // الخام للمستوعب كانت تمحو حقول الحجز بالافتراضيات.
            // الخادم يطبّق العمليات بترتيبها ويختم كل كتابة بطابع
            // ونسخة متقدمين؛ بلا تقدم الطابع تُحسم العمليات المتعاقبة
            // على الصف نفسه بتعادل LWW فيُتخطى النقل بعد الإجماليات.
            val records = pending.mapIndexed { index, row ->
                val operation = PushWireContract.buildOperation(
                    row, "device-a"
                )
                @Suppress("UNCHECKED_CAST")
                (operation.data + mapOf(
                    "_entity" to operation.entity,
                    "_op" to operation.operation,
                    "last_modified" to operation.updatedAt + index
                ))
            }
            val report = registry2.ingestPage(records)
            assertTrue(
                "تطبيق حمولات الجهاز الأول في الثاني فشل جزئياً: $report",
                report.applied > 0
            )

            // تسوية الثاني من قاعدته ومحركه وحدهما.
            val preferences2 = SyncPreferences(
                EncryptedSharedPreferencesManager(context)
            )
            val workerApi2 = Proxy.newProxyInstance(
                CloudflareWorkerApi::class.java.classLoader,
                arrayOf(CloudflareWorkerApi::class.java)
            ) { _, method, _ ->
                throw AssertionError(
                    "Unexpected network call: ${method.name}"
                )
            } as CloudflareWorkerApi
            val outbox2 = OutboxRepository(
                outboxDao = db2.outboxDao(),
                syncService = CloudflareSyncService(
                    api = workerApi2, config = CloudflareConfig(context),
                    preferences = preferences2
                ),
                preferences = preferences2,
                syncIngestorRegistry = registry2,
                syncConflictsDao = db2.syncConflictsDao()
            )
            val enhanced2 = EnhancedBookingCalculationService(
                db2.bookingsDao(), db2.bookingNightsDao(), db2.roomsDao(),
                db2.paymentsDao(), db2.bookingPriceAdjustmentsDao(),
                outbox2, db2
            )
            val derived2 = BookingDerivedRefreshService(
                db2, db2.bookingsDao(), db2.roomsDao(), db2.paymentsDao(),
                db2.bookingNightsDao(), enhanced2, outbox2
            )
            val service2 = GuestPriceAdjustmentService(
                db2,
                BookingNightsRepositoryImpl(
                    db2, db2.bookingsDao(), db2.bookingNightsDao(),
                    db2.bookingPriceAdjustmentsDao(),
                    db2.hotelDayLedgerDao(), outbox2
                ),
                RoomsRepositoryImpl(
                    db2.roomsDao(), db2.bookingsDao(), outbox2, db2
                ),
                enhanced2, derived2, outbox2, db2.auditLogsDao()
            )
            val second = service2.currentSettlement(booking2Id)
            assertEquals(
                "second booking=" + db2.bookingsDao().getById(booking2Id) +
                    " nights=" + db2.bookingNightsDao()
                        .getByBookingOrUuid(booking2Id, "b-settle") +
                    " rooms=" + db2.roomsDao().getByNumber("102") +
                    " adjustments=" + db2.bookingPriceAdjustmentsDao()
                        .getActiveByBookingOrId(booking2Id, "b-settle") +
                    " report=" + report,
                first.totalDue, second.totalDue
            )
            assertEquals(first.remaining, second.remaining)
            assertEquals(
                first.periods.map { it.due },
                second.periods.map { it.due }
            )
            // الماضي لم يُعاد تسعيره في الثاني: ليلة الدخول 15,000.
            assertEquals(15_000L, second.periods.first().netPerNight)
            assertEquals(
                "102",
                db2.bookingsDao().getById(booking2Id)?.roomNumber
            )
        } finally {
            db2.close()
        }
    }

    // تصحيح رجعي ينقل بداية زيادة لاحقاً فيكشف تخفيضاً يجعل
    // ليالٍ مضت مجانية: يُرفض ولو كانت الليالي قبل يوم السريان
    // الجديد، ولا يتغير الصف.
    @Test
    fun retroCorrectionCreatingPastFreeNightRejected() = runBlocking {
        val bookingId = seedBooking()
        // أساس 15,000 − تخفيض 20,000 + زيادة 6,000 = 1,000 سليم.
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-settle", bookingLocalId = bookingId,
                bookingUuid = "b-settle", roomNumber = "101",
                amount = 20_000.0,
                effectiveHotelDay = today.minusDays(2).toString(),
                adjustmentType = 0, reason = "تخفيض موثق",
                localUuid = "adj-big-discount"
            )
        )
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-settle", bookingLocalId = bookingId,
                bookingUuid = "b-settle", roomNumber = "101",
                amount = 6_000.0,
                effectiveHotelDay = today.minusDays(2).toString(),
                adjustmentType = 1, reason = "زيادة موثقة",
                localUuid = "adj-covering-increase"
            )
        )
        try {
            service.correctInPlace(
                "adj-covering-increase",
                GuestPriceAdjustmentService.Draft(
                    amount = 6_000, type = 1, mode = "per_night",
                    fromDay = today, toDay = null,
                    reason = "نقل بداية الزيادة"
                ),
                user = admin
            )
            fail("كان يجب رفض كشف ليالٍ ماضية مجانية")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("ريال واحد"))
        }
        val increase = activeAdjustments(bookingId, "b-settle")
            .single { it.localUuid == "adj-covering-increase" }
        assertEquals(
            today.minusDays(2).toString(), increase.effectiveHotelDay
        )
    }

    // تغيير مقطوع من تاريخ بلا نهاية مذكورة يرث نهاية الفترة
    // الحالية كما تعاينه الواجهة، لا يرفضه تحقق المسودة.
    @Test
    fun changeFromTotalInheritsCurrentEndDay() = runBlocking {
        val bookingId = seedBooking()
        val endDay = today.plusDays(5)
        service.add(
            bookingId,
            GuestPriceAdjustmentService.Draft(
                amount = 7_000, type = 1, mode = "total",
                fromDay = today.minusDays(1), toDay = endDay,
                reason = "مقطوع موثق"
            ),
            user = admin
        )
        val lump = activeAdjustments(bookingId, "b-settle").single()
        service.changeFrom(
            lump.localUuid,
            changeDay = today,
            draft = GuestPriceAdjustmentService.Draft(
                amount = 3_500, type = 1, mode = "total",
                fromDay = today, toDay = null,
                reason = "تغيير المقطوع"
            ),
            user = admin
        )
        val opened = activeAdjustments(bookingId, "b-settle")
            .single { it.effectiveHotelDay == today.toString() }
        assertEquals(endDay.toString(), opened.endHotelDay)
        assertEquals(3_500.0, opened.amount, 0.0)
    }

    // إيقاف/تخفيض قبل يوم الدخول الفندقي مرفوضان كالإضافة.
    @Test
    fun stopAndReduceBeforeCheckinRejected() = runBlocking {
        val bookingId = seedBooking()
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "b-settle", bookingLocalId = bookingId,
                bookingUuid = "b-settle", roomNumber = "101",
                amount = 2_000.0,
                effectiveHotelDay = today.minusDays(5).toString(),
                adjustmentType = 1, reason = "زيادة قديمة",
                localUuid = "adj-pre-checkin"
            )
        )
        try {
            service.stopFrom(
                "adj-pre-checkin", today.minusDays(3), "إيقاف", admin
            )
            fail("كان يجب رفض إيقاف قبل الدخول")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("قبل يوم دخول"))
        }
        try {
            service.reduceFromSurcharge(
                "adj-pre-checkin", amount = 2_000,
                fromDay = today.minusDays(3),
                meaning = GuestSettlementEngine.ReductionMeaning
                    .STOP_INCREASE_TO_BASE,
                lumpToDay = null, reason = "تخفيض", user = admin
            )
            fail("كان يجب رفض تخفيض قبل الدخول")
        } catch (expected: IllegalStateException) {
            assertTrue(expected.message!!.contains("قبل يوم دخول"))
        }
    }
}
