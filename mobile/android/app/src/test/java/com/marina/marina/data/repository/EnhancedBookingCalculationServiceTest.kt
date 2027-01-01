package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.repository.SyncIngestorRegistry
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.domain.model.BookingCalculationResult
import com.marina.marina.domain.model.FinancialSummary
import com.marina.marina.domain.model.NightlyBreakdown
import com.marina.marina.domain.util.HotelTimeEngine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * P0-2 (PLAN_SYNC_FIELDS_CALCULATIONS.md §2.2): عقد المحرك الموحد —
 * التفكيك الليلي، الملخص المالي، الخصومات والتعديلات، إعادة الحساب بعد
 * السحب، وتجميد الإقامة المكتملة.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class EnhancedBookingCalculationServiceTest {

    private lateinit var db: AppDatabase
    private lateinit var service: EnhancedBookingCalculationService

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        service = EnhancedBookingCalculationService(
            bookingsDao = db.bookingsDao(),
            nightsDao = db.bookingNightsDao(),
            roomsDao = db.roomsDao(),
            paymentsDao = db.paymentsDao(),
            bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
            outboxRepository = outboxRepository()
        )
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    /** بناء OutboxRepository بلا شبكة — نفس نمط RepositoryEpochParityTest. */
    private fun outboxRepository(): OutboxRepository {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val syncPreferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        val workerApi = java.lang.reflect.Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in calculation test: ${method.name}")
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
            syncIngestorRegistry = SyncIngestorRegistry(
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
            ),
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    private suspend fun seedRoom(price: Double): Long = db.roomsDao().insert(
        RoomEntity(roomNumber = "101", type = "single", price = price, status = "محجوزة", localUuid = "room-calc")
    )

    private suspend fun seedBooking(
        localUuid: String = "calc-b1",
        checkin: String = "2026-01-01T14:01:00",
        checkout: String = "2026-01-03T14:01:00",
        actualCheckout: String? = null,
        status: String = "نشط",
        discount: Double = 0.0,
        discountType: String = "per_night",
        calculatedNights: Int = 2
    ): Long = db.bookingsDao().insert(
        BookingEntity(
            roomNumber = "101", guestName = "ضيف", guestPhone = "", guestNationality = "يمني",
            checkinDate = checkin, checkoutDate = checkout,
            actualCheckout = actualCheckout, status = status, localUuid = localUuid,
            discount = discount, discountType = discountType,
            calculatedNights = calculatedNights, expectedNights = 2
        )
    )

    /** دفتر ليالٍ مخزنة لليلة واحدة بسعر نهائي 90 (أساس 100 وخصم 10). */
    private suspend fun seedStoredNight(bookingId: Long, uuid: String = "night-1") = db.bookingNightsDao().insert(
        BookingNightEntity(
            bookingLocalId = bookingId, hotelDayKey = "2026-01-01",
            nightStart = "2026-01-01 14:01:00", nightEnd = "2026-01-02 14:00:59",
            nightlyRate = 100.0, baseRate = 100.0, adjustment = -10.0, finalRate = 90.0,
            sequence = 1, localUuid = uuid, bookingUuidCache = "calc-b1"
        )
    )

    @Test
    fun synthesizedBreakdownPricesNightsFromRoomRate() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:01:00")
        val result = service.calculateForBooking(db.bookingsDao().getById(bookingId)!!.toDomain())
        assertEquals(2, result.breakdown.size)
        assertTrue(result.breakdown.all { it.baseRate == 100.0 && it.finalRate == 100.0 })
        assertEquals(200.0, result.financialSummary.totalDue, 0.001)
        assertEquals(0.0, result.financialSummary.totalPaid, 0.001)
        assertEquals(200.0, result.financialSummary.remainingBalance, 0.001)
        assertFalse(result.financialSummary.isFullyPaid)
        assertEquals("2026-01-01", result.hotelDayCheckin)
        assertTrue(result.stayDurationIso.contains("/"))
    }

    @Test
    fun perNightDiscountAppliesWithNullStartDateToAllNights() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(
            discount = 30.0, discountType = "per_night",
            actualCheckout = "2026-01-02T14:00:59", calculatedNights = 1
        )
        val result = service.calculateForBooking(db.bookingsDao().getById(bookingId)!!.toDomain())
        // ليلة واحدة، بلا تاريخ بداية خصم ⇒ الخصم على كل الليالي (عقد
        // countNightsWithDiscount): التعديل -30 والنهاية 70.
        assertEquals(1, result.breakdown.size)
        assertEquals(-30.0, result.breakdown[0].adjustmentAmount, 0.001)
        assertEquals(70.0, result.breakdown[0].finalRate, 0.001)
        assertEquals(-30.0, result.financialSummary.totalAdjustments, 0.001)
        assertEquals(70.0, result.financialSummary.totalDue, 0.001)
    }

    @Test
    fun bookingPriceAdjustmentPerNightAppliesToItsRange() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:01:00", calculatedNights = 2)
        // الربط بالحجز والفترة لا برقم الغرفة (النقل مقاطع).
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "calc-b1", bookingUuid = "calc-b1", amount = 20.0,
                roomNumber = "101",
                effectiveHotelDay = "2026-01-01", endHotelDay = null,
                adjustmentMode = "per_night", adjustmentType = 1, localUuid = "adj-per-1"
            )
        )
        val result = service.calculateForBooking(db.bookingsDao().getById(bookingId)!!.toDomain())
        // ✅ عقد Dart `_isWithinRange`: نهاية غائبة = نطاق مفتوح على كل
        // الليالي القادمة من تاريخ النفاذ (لا ليلة واحدة).
        val first = result.breakdown.first { it.hotelDayKey == "2026-01-01" }
        assertEquals(20.0, first.adjustmentAmount, 0.001)
        assertEquals(120.0, first.finalRate, 0.001)
        assertEquals(120.0, result.breakdown.first { it.hotelDayKey == "2026-01-02" }.finalRate, 0.001)
        assertEquals(1, first.appliedAdjustments.size)
    }

    @Test
    fun adjustmentWithoutRoomNumberStillAppliesByBookingLink() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:01:00", calculatedNights = 2)
        // خطة التسوية: لا فلتر غرفة ولا إسقاط صامت — تعديل مرتبط
        // بالحجز بلا غرفة (أو بغرفة مقطع قديم بعد نقل) يُحسب بفترته.
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "calc-b1", bookingUuid = "calc-b1", amount = 20.0,
                roomNumber = null,
                effectiveHotelDay = "2026-01-01", endHotelDay = null,
                adjustmentMode = "per_night", localUuid = "adj-orphan-room"
            )
        )
        val result = service.calculateForBooking(db.bookingsDao().getById(bookingId)!!.toDomain())
        assertTrue(result.breakdown.all { it.adjustmentAmount == -20.0 })
        assertEquals(160.0, result.financialSummary.totalDue, 0.001)
    }

    @Test
    fun totalModeAdjustmentIsProratedWithRemainderOnLastNight() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:01:00", calculatedNights = 2)
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "calc-b1", bookingUuid = "calc-b1", amount = 50.0,
                roomNumber = "101",
                effectiveHotelDay = "2026-01-01", endHotelDay = "2026-01-02",
                adjustmentMode = "total", adjustmentType = 1, localUuid = "adj-total-1"
            )
        )
        val result = service.calculateForBooking(db.bookingsDao().getById(bookingId)!!.toDomain())
        // 50 موزعة على ليلتين: 25 + 25 (الحصّة الأخيرة تستوعب الكسر).
        assertEquals(50.0, result.breakdown.sumOf { it.adjustmentAmount }, 0.001)
        assertEquals(250.0, result.financialSummary.totalDue, 0.001)
    }

    @Test
    fun totalAdjustmentRemainderIsPlacedOnFirstAffectedNight() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-04T14:00:59", calculatedNights = 3)
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "calc-b1", bookingUuid = "calc-b1", amount = 10.0,
                roomNumber = "101",
                effectiveHotelDay = "2026-01-01", endHotelDay = "2026-01-03",
                adjustmentMode = "total", adjustmentType = 1, localUuid = "adj-total-remainder"
            )
        )
        val result = service.calculateForBooking(db.bookingsDao().getById(bookingId)!!.toDomain())
        assertEquals(3, result.breakdown.size)
        assertEquals(10.0, result.breakdown.sumOf { it.adjustmentAmount }, 0.001)
        assertEquals(104.0, result.breakdown.first().finalRate, 0.001)
        assertEquals(103.0, result.breakdown[1].finalRate, 0.001)
        assertEquals(103.0, result.breakdown[2].finalRate, 0.001)
    }

    @Test
    fun nightlyPriceIsCappedAtOneHundredTimesBaseRate() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:00:59")
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "calc-b1", bookingUuid = "calc-b1", amount = 50_000.0,
                roomNumber = "101",
                effectiveHotelDay = "2026-01-01", adjustmentMode = "per_night", adjustmentType = 1,
                localUuid = "adj-cap"
            )
        )
        val result = service.calculateForBooking(db.bookingsDao().getById(bookingId)!!.toDomain())
        assertEquals(10_000.0, result.breakdown.single().finalRate, 0.001)
        assertEquals(10_000.0, result.financialSummary.totalDue, 0.001)
    }

    @Test
    fun storedNightLedgerWinsOverRoomRate() = runBlocking {
        seedRoom(100.0)
        // إقامة مكتملة فعلاً (actual_checkout في الماضي) كي يسلك الاختبار
        // مسار الليالي المخزنة المجمدة بغضّ النظر عن تاريخ التشغيل — البذور
        // الثابتة القديمة صارت نشطة مع دوران التاريخ فتوسعت بالصيغة لليوم.
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:00:59")
        seedStoredNight(bookingId)
        val result = service.calculateForBooking(db.bookingsDao().getById(bookingId)!!.toDomain())
        assertEquals(1, result.breakdown.size)
        assertEquals(100.0, result.breakdown[0].baseRate, 0.001)
        assertEquals(-10.0, result.breakdown[0].adjustmentAmount, 0.001)
        assertEquals(90.0, result.breakdown[0].finalRate, 0.001)
        assertEquals(90.0, result.financialSummary.totalDue, 0.001)
    }

    @Test
    fun financialSummaryExcludesVoidedAndPendingPayments() = runBlocking {
        seedRoom(100.0)
        // إقامة مكتملة (actual_checkout في الماضي) — بذور ثابتة متعفنة زمنياً
        // كانت تتوسع بالصيغة إلى اليوم الحالي فتكسر الأرقام المتوقعة.
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:00:59")
        seedStoredNight(bookingId)
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, amount = 40.0, paymentDate = "2026-01-01",
                paymentMethod = "cash", revenueType = "room", localUuid = "pay-ok"
            )
        )
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, amount = 60.0, paymentDate = "2026-01-01",
                paymentMethod = "cash", revenueType = "room", localUuid = "pay-voided", isVoided = true
            )
        )
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, amount = 25.0, paymentDate = "2026-01-01",
                paymentMethod = "cash", revenueType = "room", localUuid = "pay-pending", isPendingBalance = true
            )
        )
        val summary = service.buildFinancialSummary(
            db.bookingsDao().getById(bookingId)!!.toDomain(),
            service.buildNightlyBreakdown(db.bookingsDao().getById(bookingId)!!.toDomain()),
            db.paymentsDao().getByBookingOnce(bookingId).map { it.toDomain() }
        )
        assertEquals(40.0, summary.totalPaid, 0.001)
        assertEquals(50.0, summary.remainingBalance, 0.001)
        assertFalse(summary.isFullyPaid)
    }

    @Test
    fun overpaymentKeepsNegativeBalanceAndFullyPaid() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:00:59")
        seedStoredNight(bookingId)
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, amount = 120.0, paymentDate = "2026-01-01",
                paymentMethod = "cash", revenueType = "room", localUuid = "pay-over"
            )
        )
        val summary = service.buildFinancialSummary(
            db.bookingsDao().getById(bookingId)!!.toDomain(),
            service.buildNightlyBreakdown(db.bookingsDao().getById(bookingId)!!.toDomain()),
            db.paymentsDao().getByBookingOnce(bookingId).map { it.toDomain() }
        )
        assertEquals(-30.0, summary.remainingBalance, 0.001)
        assertTrue(summary.isFullyPaid)
    }

    @Test
    fun recalculateAfterSyncWritesStoredCache() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:00:59")
        seedStoredNight(bookingId)
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, amount = 90.0, paymentDate = "2026-01-01",
                paymentMethod = "cash", revenueType = "room", localUuid = "calc-pay-90"
            )
        )
        assertTrue(service.recalculateAfterSync(bookingId))
        val refreshed = db.bookingsDao().getById(bookingId)!!
        assertEquals(1, refreshed.calculatedNights)
        assertEquals(90.0, refreshed.totalDueCached, 0.001)
        assertEquals(90.0, refreshed.totalPaidCached, 0.001)
        assertEquals(0.0, refreshed.remainingBalanceCached, 0.001)
        assertTrue(refreshed.isFullyPaid)
    }

    @Test
    fun refreshCompletedStayNeverRepricesFromCurrentRoomRate() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(
            actualCheckout = "2026-01-02T14:00:59", status = "مكتمل", calculatedNights = 1
        )
        seedStoredNight(bookingId)
        // سعر الغرفة يتغير بعد انتهاء الإقامة — الليالي المخزنة مجمدة.
        val room = db.roomsDao().getByNumber("101")!!
        db.roomsDao().update(room.copy(price = 500.0))

        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        assertTrue(service.refreshCompletedStay(booking))
        val refreshed = db.bookingsDao().getById(bookingId)!!
        assertEquals(90.0, refreshed.totalDueCached, 0.001)
        assertEquals(1, refreshed.calculatedNights)
    }

    @Test
    fun refreshCompletedStayWithoutNightsReportsNotRebuilt() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:00:59", status = "مكتمل")
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        assertFalse(service.refreshCompletedStay(booking))
    }

    @Test
    fun lastNightEpochIsSecondsNotMillis() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking(actualCheckout = "2026-01-02T14:00:59")
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()

        val result = service.calculateForBooking(booking)
        val expectedSeconds =
            HotelTimeEngine.parseDate("2026-01-02T14:00:59")!! / 1_000L
        assertEquals(expectedSeconds, result.lastNightEpoch)
        assertTrue(
            "ثوانٍ لا ميلي: ${result.lastNightEpoch}",
            (result.lastNightEpoch ?: Long.MAX_VALUE) < 2_000_000_000L
        )

        // والمخزَّن في عمود Int? هو الثواني نفسها بلا قصّ 32بت.
        assertTrue(service.recalculateAfterSync(bookingId))
        assertEquals(
            expectedSeconds.toInt(),
            db.bookingsDao().getById(bookingId)!!.lastNightEpoch
        )
    }

    @Test
    fun rebuildActiveNightsQueuesInsertAndUpdateWhenEnabled() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val initial = NightlyBreakdown(
            hotelDayKey = "2026-01-01",
            nightStart = "2026-01-01T14:01:00",
            nightEnd = "2026-01-02T14:00:59",
            baseRate = 100.0,
            adjustmentAmount = 0.0,
            finalRate = 100.0,
            appliedAdjustments = emptyList()
        )

        service.rebuildActiveNights(booking, listOf(initial), enqueueOutbox = true, allowBookingNights = true)
        service.rebuildActiveNights(booking, listOf(initial.copy(finalRate = 110.0)), enqueueOutbox = true, allowBookingNights = true)

        val rows = db.outboxDao().getPendingPrimary().first()
        // ✅ فجوة #17: التحديث الثاني يُجمَّع في صف الإدراج المعلّق
        // غير المُرسل (يبقى insert بحمولة أحدث) لا صفّاً ثانياً.
        assertEquals(1, rows.size)
        assertEquals(listOf("insert"), rows.map { it.op })
        assertTrue(rows.all { it.entity == "booking_nights" })
        assertTrue(rows.single().payload.contains("110"))
        assertEquals(110.0, db.bookingNightsDao().getByNaturalKey(bookingId, "2026-01-01")!!.finalRate, 0.001)
    }

    @Test
    fun rebuildActiveNightsDoesNotQueueWhenDisabled() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val night = NightlyBreakdown(
            hotelDayKey = "2026-01-01",
            nightStart = "2026-01-01T14:01:00",
            nightEnd = "2026-01-02T14:00:59",
            baseRate = 100.0,
            adjustmentAmount = 0.0,
            finalRate = 100.0,
            appliedAdjustments = emptyList()
        )

        service.rebuildActiveNights(booking, listOf(night), enqueueOutbox = false)

        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
        assertEquals(100.0, db.bookingNightsDao().getByNaturalKey(bookingId, "2026-01-01")!!.finalRate, 0.001)
    }

    @Test
    fun segmentEndIsNextHotelDayStartEvenWhenCheckinWithinLastMinute() = runBlocking {
        // Dart _buildNightSegments: +1min floor applies to the last segment
        // only; the first segment ends exactly at the next 14:01 even when
        // check-in was 14:00:30 (30s before the boundary).
        seedRoom(100.0)
        val bookingId = seedBooking(
            checkin = "2026-01-01T14:00:30",
            actualCheckout = "2026-01-02T15:00:00",
            status = "مكتمل"
        )
        val result = service.calculateForBooking(db.bookingsDao().getById(bookingId)!!.toDomain())
        assertEquals("2025-12-31", result.breakdown[0].hotelDayKey)
        assertEquals("2026-01-01T14:01:00", result.breakdown[0].nightEnd)
    }

    @Test
    fun unparseableCheckinFallsBackToCalculationMomentOneNight() = runBlocking {
        // Dart _resolveDateRange: unparseable check-in -> moment, one night.
        seedRoom(100.0)
        val bookingId = seedBooking(checkin = "garbage")
        val result = service.calculateForBooking(
            db.bookingsDao().getById(bookingId)!!.toDomain(),
            System.currentTimeMillis()
        )
        assertEquals(1, result.breakdown.size)
    }

    private fun night(day: String, rate: Double = 100.0) = NightlyBreakdown(
        hotelDayKey = day,
        nightStart = "${day}T14:01:00",
        nightEnd = "${day}T23:59:59",
        baseRate = rate,
        adjustmentAmount = 0.0,
        finalRate = rate,
        appliedAdjustments = emptyList()
    )

    @Test
    fun rebuildTombstonesDuplicateLiveRowsAndKeepsChosenLiveRow() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        // Tombstone first (lowest sequence), then two live duplicates.
        // The extra live duplicate carries no booking_uuid_cache: with
        // the partial unique index (82) two live rows sharing
        // (cache, day) can no longer be seeded — legacy duplicates
        // outside the index are exactly what rebuild must still dedupe.
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-01-01",
                nightStart = "s", nightEnd = "e", sequence = 0,
                localUuid = "dup-tomb", bookingUuidCache = "calc-b1", deletedAt = 10L
            )
        )
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-01-01",
                nightStart = "keep-start", nightEnd = "keep-end", sequence = 5,
                nightlyRate = 90.0, baseRate = 90.0, finalRate = 90.0,
                localUuid = "dup-chosen", bookingUuidCache = "calc-b1", version = 7
            )
        )
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-01-01",
                nightStart = "s2", nightEnd = "e2", sequence = 6,
                localUuid = "dup-extra", bookingUuidCache = null
            )
        )
        service.rebuildActiveNights(booking, listOf(night("2026-01-01")), enqueueOutbox = false)
        val all = db.bookingNightsDao().getAllByBookingIncludingDeleted(bookingId)
        val live = all.filter { it.deletedAt == null }
        assertEquals(1, live.size)
        assertEquals("dup-chosen", live.single().localUuid)
        // Dart sequence is 1-based; existing nightStart/nightEnd are kept;
        // a derived (enqueueOutbox=false) write does not bump version.
        assertEquals(1, live.single().sequence)
        assertEquals("keep-start", live.single().nightStart)
        assertEquals(7, live.single().version)
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
    }

    @Test
    fun rebuildRevivesTombstoneClearingDeletedIso() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-01-01",
                nightStart = "s", nightEnd = "e", sequence = 3,
                localUuid = "revive-me", bookingUuidCache = "calc-b1",
                deletedAt = 10L, deletedAtIso = "2026-01-01T00:00:10Z"
            )
        )
        service.rebuildActiveNights(booking, listOf(night("2026-01-01")), enqueueOutbox = false)
        val row = db.bookingNightsDao().getByNaturalKey(bookingId, "2026-01-01")!!
        assertEquals("revive-me", row.localUuid)
        assertEquals(null, row.deletedAt)
        assertEquals(null, row.deletedAtIso)
        assertEquals(1, row.sequence)
    }

    @Test
    fun rebuildUnchangedRowWritesNothingAndQueuesNothing() = runBlocking {
        seedRoom(100.0)
        val bookingId = seedBooking()
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        service.rebuildActiveNights(booking, listOf(night("2026-01-01")), enqueueOutbox = true, allowBookingNights = true)
        val first = db.bookingNightsDao().getByNaturalKey(bookingId, "2026-01-01")!!
        assertEquals(1, first.sequence)
        assertTrue(first.createdAtIso != null && first.createdAtEpoch > 0)
        service.rebuildActiveNights(booking, listOf(night("2026-01-01")), enqueueOutbox = true, allowBookingNights = true)
        val second = db.bookingNightsDao().getByNaturalKey(bookingId, "2026-01-01")!!
        assertEquals(first.version, second.version)
        assertEquals(first.updatedAt, second.updatedAt)
        assertEquals(1, db.outboxDao().getPendingPrimary().first().size)
    }

    /**
     * تقسيم الإقامة عند نقل الغرفة (قرار المالك): 3 ليالٍ منقضية في غرفة
     * بسعر 10000 مع تخفيض 2000 وزيادة 500 (صافي 8500/ليلة)، ثم نقل في
     * اليوم الفندقي الرابع لغرفة 15000 فالليلة الجارية 13500، ودفع جزئي
     * 20000 — الإجمالي 39000 والمتبقي 19000 بلا إعادة تسعير الماضي
     * (إعادة التسعير الكاملة كانت ستعطي 4×13500=54000).
     * نقل متكرر في اليوم الخامس لغرفة 20000: الليلة الرابعة تبقى 13500
     * والخامسة 18500 — الإجمالي 57500.
     */
    @Test
    fun roomTransferSplitsStayPricingWithoutRepricingPast() = runBlocking {
        db.roomsDao().insert(
            RoomEntity(roomNumber = "102", type = "double", price = 15_000.0, status = "محجوزة", localUuid = "room-102")
        )
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "102", guestName = "ضيف", guestPhone = "", guestNationality = "يمني",
                checkinDate = "2026-01-01T14:01:00", checkoutDate = "2026-01-10T14:01:00",
                status = "نشط", localUuid = "transfer-b1", expectedNights = 9
            )
        )
        // دفتر الليالي المنقضية بسعر الغرفة القديمة 10000.
        for ((index, day) in listOf("2026-01-01", "2026-01-02", "2026-01-03").withIndex()) {
            db.bookingNightsDao().insert(
                BookingNightEntity(
                    bookingLocalId = bookingId, hotelDayKey = day,
                    nightStart = "s", nightEnd = "e",
                    nightlyRate = 8_500.0, baseRate = 10_000.0,
                    adjustment = -1_500.0, finalRate = 8_500.0,
                    sequence = index + 1, localUuid = "transfer-night-$day",
                    bookingUuidCache = "transfer-b1"
                )
            )
        }
        // التخفيض والزيادة انتقلا ذرياً لرقم الغرفة الجديدة.
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "transfer-b1", bookingUuid = "transfer-b1",
                amount = 2_000.0, roomNumber = "102", reason = "تخفيض إداري",
                effectiveHotelDay = "2026-01-01", endHotelDay = null,
                adjustmentMode = "per_night", adjustmentType = 0, localUuid = "transfer-disc"
            )
        )
        db.bookingPriceAdjustmentsDao().insert(
            BookingPriceAdjustmentEntity(
                bookingLocalUuid = "transfer-b1", bookingUuid = "transfer-b1",
                amount = 500.0, roomNumber = "102",
                effectiveHotelDay = "2026-01-01", endHotelDay = null,
                adjustmentMode = "per_night", adjustmentType = 1, localUuid = "transfer-surch"
            )
        )
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, amount = 20_000.0, paymentDate = "2026-01-02",
                paymentMethod = "cash", revenueType = "room", localUuid = "transfer-pay",
                roomNumber = "102", bookingUuidCache = "transfer-b1"
            )
        )
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val dayFour = HotelTimeEngine.parseDate("2026-01-04T15:00:00")!!
        val result = service.calculateForBooking(booking, dayFour)
        assertEquals(4, result.breakdown.size)
        assertEquals(
            listOf(8_500.0, 8_500.0, 8_500.0, 13_500.0),
            result.breakdown.map { it.finalRate }
        )
        assertEquals(
            listOf(10_000.0, 10_000.0, 10_000.0, 15_000.0),
            result.breakdown.map { it.baseRate }
        )
        assertEquals(39_000.0, result.financialSummary.totalDue, 0.001)
        assertEquals(20_000.0, result.financialSummary.totalPaid, 0.001)
        assertEquals(19_000.0, result.financialSummary.remainingBalance, 0.001)

        // إعادة توليد الليالي تكتب التقسيم في الدفتر بهوياته القائمة.
        service.rebuildActiveNights(booking, result.breakdown, enqueueOutbox = false)
        val storedFourth = db.bookingNightsDao().getByNaturalKey(bookingId, "2026-01-04")!!
        assertEquals(15_000.0, storedFourth.baseRate, 0.001)
        assertEquals(13_500.0, storedFourth.finalRate, 0.001)
        val storedFirst = db.bookingNightsDao().getByNaturalKey(bookingId, "2026-01-01")!!
        assertEquals("transfer-night-2026-01-01", storedFirst.localUuid)
        assertEquals(10_000.0, storedFirst.baseRate, 0.001)

        // نقل متكرر في اليوم الخامس لغرفة 20000 مع نقل التعديلات إليها.
        db.roomsDao().insert(
            RoomEntity(roomNumber = "103", type = "suite", price = 20_000.0, status = "محجوزة", localUuid = "room-103")
        )
        for (adjustment in db.bookingPriceAdjustmentsDao()
            .getActiveByBookingOrId(bookingId, "transfer-b1")) {
            db.bookingPriceAdjustmentsDao().update(adjustment.copy(roomNumber = "103"))
        }
        val movedAgain = booking.copy(roomNumber = "103")
        val dayFive = HotelTimeEngine.parseDate("2026-01-05T15:00:00")!!
        val second = service.calculateForBooking(movedAgain, dayFive)
        assertEquals(
            listOf(8_500.0, 8_500.0, 8_500.0, 13_500.0, 18_500.0),
            second.breakdown.map { it.finalRate }
        )
        assertEquals(57_500.0, second.financialSummary.totalDue, 0.001)
        assertEquals(37_500.0, second.financialSummary.remainingBalance, 0.001)
    }

    // ------------------------------------------------------------------
    // محرك المكتملة الواحد: إعادة بناء دفتر عند تعديل التواريخ
    // ------------------------------------------------------------------

    private suspend fun seedLedger(
        bookingId: Long,
        days: List<String>,
        rate: Double = 8_000.0,
        uuidCache: String = "calc-b1"
    ) {
        days.forEachIndexed { index, day ->
            db.bookingNightsDao().insert(
                BookingNightEntity(
                    bookingLocalId = bookingId, hotelDayKey = day,
                    nightStart = "${day}T14:01:00",
                    nightEnd = "${day}T23:59:59",
                    nightlyRate = rate, baseRate = rate,
                    adjustment = 0.0, finalRate = rate,
                    sequence = index + 1,
                    localUuid = "ledger-$uuidCache-$day",
                    bookingUuidCache = uuidCache
                )
            )
        }
    }

    @Test
    fun completedShortenedStayRebuildsLedgerAtOriginalPrices() = runBlocking {
        // دفتر 5×8000 قُصّ لثلاث وسعر الغرفة الحالي 10000:
        // التفكيك والمستحق 24000 لا 30000، وإعادة البناء المادية
        // تحذف الليالي خارج الحد ناعمياً وترقّم الباقي.
        seedRoom(10_000.0)
        val bookingId = seedBooking(
            checkout = "2026-01-04T14:00:00",
            actualCheckout = "2026-01-04T14:00:00",
            status = "مكتمل", calculatedNights = 5
        )
        seedLedger(
            bookingId,
            listOf(
                "2026-01-01", "2026-01-02", "2026-01-03",
                "2026-01-04", "2026-01-05"
            )
        )
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val now = HotelTimeEngine.parseDate("2026-01-10T15:00:00")!!
        val result = service.calculateForBooking(booking, now)
        assertEquals(
            listOf("2026-01-01", "2026-01-02", "2026-01-03"),
            result.breakdown.map { it.hotelDayKey }
        )
        assertTrue(result.breakdown.all { it.finalRate == 8_000.0 })
        assertEquals(24_000.0, result.financialSummary.totalDue, 0.001)
        assertEquals(3, result.financialSummary.totalNights)

        assertTrue(service.refreshCompletedStay(booking))
        val refreshed = db.bookingsDao().getById(bookingId)!!
        assertEquals(3, refreshed.calculatedNights)
        assertEquals(24_000.0, refreshed.totalDueCached, 0.001)
        val live = db.bookingNightsDao().getByBookingOrUuid(bookingId, "calc-b1")
        assertEquals(
            listOf("2026-01-01", "2026-01-02", "2026-01-03"),
            live.sortedBy { it.sequence }.map { it.hotelDayKey }
        )
        assertEquals(listOf(1, 2, 3), live.sortedBy { it.sequence }.map { it.sequence })
        val all = db.bookingNightsDao()
            .getAllByBookingIncludingDeleted(bookingId)
        assertEquals(2, all.count { it.deletedAt != null })
    }

    @Test
    fun completedExtendedStayInsertsNightsAtOriginalPrice() = runBlocking {
        // دفتر 3×8000 مُدّد لخمس وسعر الغرفة الحالي 10000:
        // المضافة بسعر الليلة الأصلية: 40000 لا 44000، وتُدرج
        // مادياً بهوية حتمية عند إعادة البناء.
        seedRoom(10_000.0)
        val bookingId = seedBooking(
            checkout = "2026-01-06T14:00:00",
            actualCheckout = "2026-01-06T14:00:00",
            status = "مكتمل", calculatedNights = 3
        )
        seedLedger(
            bookingId,
            listOf("2026-01-01", "2026-01-02", "2026-01-03")
        )
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val now = HotelTimeEngine.parseDate("2026-01-10T15:00:00")!!
        val result = service.calculateForBooking(booking, now)
        assertEquals(5, result.breakdown.size)
        assertTrue(result.breakdown.all { it.finalRate == 8_000.0 })
        assertEquals(40_000.0, result.financialSummary.totalDue, 0.001)

        assertTrue(service.refreshCompletedStay(booking))
        val refreshed = db.bookingsDao().getById(bookingId)!!
        assertEquals(5, refreshed.calculatedNights)
        assertEquals(40_000.0, refreshed.totalDueCached, 0.001)
        val live = db.bookingNightsDao().getByBookingOrUuid(bookingId, "calc-b1")
            .sortedBy { it.sequence }
        assertEquals(5, live.size)
        assertEquals(
            listOf(
                "2026-01-01", "2026-01-02", "2026-01-03",
                "2026-01-04", "2026-01-05"
            ),
            live.map { it.hotelDayKey }
        )
        assertTrue(live.all { it.finalRate == 8_000.0 })
        assertEquals(listOf(1, 2, 3, 4, 5), live.map { it.sequence })
    }

    @Test
    fun completedArrivalMovedLaterDropsEarlierNights() = runBlocking {
        // وصول قُدّم فعلياً من 01-01 إلى 01-03: لا ليالٍ قبل
        // الوصول الجديد في التفكيك ولا في الدفتر بعد إعادة البناء.
        seedRoom(10_000.0)
        val bookingId = seedBooking(
            checkin = "2026-01-03T14:01:00",
            checkout = "2026-01-06T14:00:00",
            actualCheckout = "2026-01-06T14:00:00",
            status = "مكتمل", calculatedNights = 5
        )
        seedLedger(
            bookingId,
            listOf(
                "2026-01-01", "2026-01-02", "2026-01-03",
                "2026-01-04", "2026-01-05"
            )
        )
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val now = HotelTimeEngine.parseDate("2026-01-10T15:00:00")!!
        val result = service.calculateForBooking(booking, now)
        assertEquals(
            listOf("2026-01-03", "2026-01-04", "2026-01-05"),
            result.breakdown.map { it.hotelDayKey }
        )
        assertEquals(24_000.0, result.financialSummary.totalDue, 0.001)
        assertTrue(service.refreshCompletedStay(booking))
        val live = db.bookingNightsDao().getByBookingOrUuid(bookingId, "calc-b1")
        assertEquals(
            listOf("2026-01-03", "2026-01-04", "2026-01-05"),
            live.sortedBy { it.sequence }.map { it.hotelDayKey }
        )
    }

    @Test
    fun futureArrivalBillsNoNightUntilItArrives() = runBlocking {
        seedRoom(10_000.0)
        val bookingId = seedBooking(
            checkin = "2026-01-10T14:01:00",
            checkout = "2026-01-12T14:00:00",
            status = "نشط", calculatedNights = 2
        )
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        val beforeArrival =
            HotelTimeEngine.parseDate("2026-01-05T15:00:00")!!
        val result = service.calculateForBooking(booking, beforeArrival)
        assertTrue(result.breakdown.isEmpty())
        assertEquals(0, result.financialSummary.totalNights)
        assertEquals(0.0, result.financialSummary.totalDue, 0.001)
        // يوم الوصول نفسه بعد وصوله: ليلة واحدة مستحقة.
        val arrivalEvening =
            HotelTimeEngine.parseDate("2026-01-10T20:00:00")!!
        val arrived = service.calculateForBooking(booking, arrivalEvening)
        assertEquals(1, arrived.breakdown.size)
        assertEquals(10_000.0, arrived.financialSummary.totalDue, 0.001)
    }

    @Test
    fun openEndedActiveStayAccruesAndBoundarySecondsDecide() = runBlocking {
        seedRoom(10_000.0)
        val bookingId = seedBooking(
            checkout = "2026-01-03T14:00:00",
            status = "نشط", calculatedNights = 2
        )
        val booking = db.bookingsDao().getById(bookingId)!!.toDomain()
        // مفتوحة بلا خروج فعلي عند 01-05 14:00:59: أربع ليالٍ،
        // وعند 14:01:00 خمس، و14:02 خمس كذلك.
        val before = service.calculateForBooking(
            booking, HotelTimeEngine.parseDate("2026-01-05T14:00:59")!!
        )
        assertEquals(4, before.breakdown.size)
        assertEquals(40_000.0, before.financialSummary.totalDue, 0.001)
        val atBoundary = service.calculateForBooking(
            booking, HotelTimeEngine.parseDate("2026-01-05T14:01:00")!!
        )
        assertEquals(5, atBoundary.breakdown.size)
        val afterBoundary = service.calculateForBooking(
            booking, HotelTimeEngine.parseDate("2026-01-05T14:02:00")!!
        )
        assertEquals(5, afterBoundary.breakdown.size)
        assertEquals("2026-01-05", afterBoundary.breakdown.last().hotelDayKey)
    }
}
