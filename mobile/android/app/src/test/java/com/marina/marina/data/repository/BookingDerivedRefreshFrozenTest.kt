package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.di.DatabaseModule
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
 * P0-3 (PLAN_SYNC_FIELDS_CALCULATIONS.md §2.3): منطق الليالي المجمدة في
 * إعادة بناء الحقول المشتقة — الإقامة المكتملة بليالٍ مخزنة لا تُعاد
 * تسعيرها بسعر الغرفة الحالي، والحجوزات النشطة تُعاد بكامل محركها.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BookingDerivedRefreshFrozenTest {

    private lateinit var db: AppDatabase
    private lateinit var derived: BookingDerivedRefreshService

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        derived = BookingDerivedRefreshService(
            db, db.bookingsDao(), db.paymentsDao(), db.bookingNightsDao(),
            EnhancedBookingCalculationService(
                db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
                db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outboxRepository()
            ),
            outboxRepository()
        )
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    // مرساة زمنية **نسبية**: كان الاختبار يبني الإقامة بتواريخ ثابتة
    // (2026-01-01T14:01) فانكسر في 2027-01-02 14:01 عدن حين تجاوزت
    // «الليالي منذ الدخول» سقف MAX_NIGHTS = 366 (خطأ سنة كاملة يجمّد
    // البناء) — فصار البناء يرد false رغم ثبات المنطق. الآن تُبنى
    // الإقامة دائماً كنشطة منذ نحو 36 ساعة، والدخول **على حدّ 14:01
    // نفسه** (hotelDayStart) كالأصل الثابت: بهذا تمتد المكتملة ليلةَ
    // فندقية واحدة بالضبط (checkin+24h−1s يقع قبل حدّ اليوم التالي)،
    // والنشطة تعدّ ليلتين/ثلاث ≤ السقف مع «الليلة الجارية تُحسب».
    private val checkinMillis: Long =
        HotelTimeEngine.hotelDayStart(System.currentTimeMillis() - 36L * 60L * 60L * 1000L)

    private suspend fun seed(price: Double, completed: Boolean, roomUuid: String = "frozen-room"): Long {
        db.roomsDao().insert(
            RoomEntity(roomNumber = "101", type = "single", price = price, status = "محجوزة", localUuid = roomUuid)
        )
        return db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "", guestNationality = "يمني",
                checkinDate = HotelTimeEngine.formatIso(checkinMillis),
                // المكتملة: مغادرتها المجدولة في الماضي أيضاً — مستقبلها
                // يُبقي الصف «داخل إقامته» فيمنع مسار التجميد ويسعّر من جديد.
                checkoutDate = HotelTimeEngine.formatIso(
                    if (completed) checkinMillis + 24L * 60L * 60L * 1000L - 1000L
                    else checkinMillis + 48L * 60L * 60L * 1000L
                ),
                actualCheckout = if (completed)
                    HotelTimeEngine.formatIso(checkinMillis + 24L * 60L * 60L * 1000L - 1000L) else null,
                status = if (completed) "مكتمل" else "نشط", localUuid = "frozen-b1",
                calculatedNights = 1, expectedNights = 2,
                totalDueCached = 90.0
            )
        )
    }

    private suspend fun seedNight(bookingId: Long) = db.bookingNightsDao().insert(
        BookingNightEntity(
            bookingLocalId = bookingId, hotelDayKey = HotelTimeEngine.hotelDayKey(checkinMillis),
            nightStart = HotelTimeEngine.formatIso(checkinMillis),
            nightEnd = HotelTimeEngine.formatIso(checkinMillis + 24L * 60L * 60L * 1000L - 1000L),
            nightlyRate = 100.0, baseRate = 100.0, adjustment = -10.0, finalRate = 90.0,
            sequence = 1, localUuid = "frozen-night-1", bookingUuidCache = "frozen-b1"
        )
    )

    private suspend fun seedPayment(bookingId: Long, amount: Double) = db.paymentsDao().insert(
        PaymentEntity(
            bookingLocalId = bookingId, amount = amount,
            paymentDate = HotelTimeEngine.hotelDayKey(checkinMillis),
            paymentMethod = "cash", revenueType = "room", localUuid = "frozen-pay-$amount"
        )
    )

    @Test
    fun frozenCompletedStayWithStoredNightsIsNotRepriced() = runBlocking {
        val bookingId = seed(price = 100.0, completed = true)
        seedNight(bookingId)
        seedPayment(bookingId, 40.0)

        // سعر الغرفة يرتفع إلى 500 بعد انتهاء الإقامة.
        val room = db.roomsDao().getByNumber("101")!!
        db.roomsDao().update(room.copy(price = 500.0))

        // مسار السحب (refreshAllActiveBookings) يمر على مرشّحي التجميد:
        // المستحق من الليالي المخزنة (90) لا من السعر الحالي (500).
        assertTrue(derived.refreshAllActiveBookings() >= 1)
        val booking = db.bookingsDao().getById(bookingId)!!
        assertEquals(90.0, booking.totalDueCached, 0.001)
        assertEquals(40.0, booking.totalPaidCached, 0.001)
        assertEquals(50.0, booking.remainingBalanceCached, 0.001)
        assertFalse(booking.isFullyPaid)
        assertEquals(1, booking.calculatedNights)
    }

    @Test
    fun activeStayRebuildsFromCurrentRoomRate() = runBlocking {
        val bookingId = seed(price = 100.0, completed = false)
        seedPayment(bookingId, 40.0)

        val room = db.roomsDao().getByNumber("101")!!
        db.roomsDao().update(room.copy(price = 200.0))

        assertTrue(derived.refreshForBookingId(bookingId))
        val booking = db.bookingsDao().getById(bookingId)!!
        // إقامة نشطة: الليلة الجارية تُحسب — nightsWithCutoff(دخول 01-01
        // 14:01، الآن) ≥ 1، والمستحق من السعر الحالي (عدد الليالي × 200).
        assertTrue(booking.calculatedNights >= 1)
        assertEquals(booking.calculatedNights * 200.0, booking.totalDueCached, 0.001)
        assertEquals(40.0, booking.totalPaidCached, 0.001)
    }

    @Test
    fun frozenWithoutNightsKeepsLocalEstimate() = runBlocking {
        val bookingId = seed(price = 100.0, completed = true)
        seedPayment(bookingId, 30.0)
        // بلا ليالٍ مخزنة: تقدير من الإجمالي المحلي المخزن (90) — مسار
        // السحب المجمّد القائم قبل P0-3 يبقى كما هو.
        assertTrue(derived.refreshAllActiveBookings() >= 1)
        val booking = db.bookingsDao().getById(bookingId)!!
        assertEquals(90.0, booking.totalDueCached, 0.001)
        assertEquals(30.0, booking.totalPaidCached, 0.001)
        assertEquals(60.0, booking.remainingBalanceCached, 0.001)
    }

    @Test
    fun refreshAllPromotesProvisionalAfterCutoffAndWritesDerivedFlags() = runBlocking {
        db.roomsDao().insert(
            RoomEntity(roomNumber = "102", type = "single", price = 100.0, status = "محجوزة", localUuid = "promo-room")
        )
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "102", guestName = "مؤقت", guestPhone = "", guestNationality = "يمني",
                checkinDate = "2026-01-01T14:01:00", checkoutDate = "2026-01-02T14:00:00",
                actualCheckout = null, status = "مؤقت", localUuid = "promo-b1",
                calculatedNights = 1, expectedNights = 1
            )
        )
        // لحظة بعد حدّ 14:01 والمخطط مضى: ترقية + expected ينمو + overdue/review.
        val moment = com.marina.marina.domain.util.HotelTimeEngine
            .atHotelTime(2026, 1, 3, 15, 0, 0)
        derived.refreshAllActiveBookings(
            enqueueOutbox = false, promoteProvisional = true, nowMillis = moment
        )
        val booking = db.bookingsDao().getById(bookingId)!!
        assertEquals("محجوزة", booking.status)
        assertEquals(booking.calculatedNights, booking.expectedNights)
        assertTrue(booking.calculatedNights >= 2)
        assertTrue(booking.isOverdue)
        assertTrue(booking.needsCheckoutReview)
    }

    @Test
    fun refreshAllWithoutPromoteKeepsProvisionalStatus() = runBlocking {
        db.roomsDao().insert(
            RoomEntity(roomNumber = "103", type = "single", price = 100.0, status = "محجوزة", localUuid = "promo-room-2")
        )
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "103", guestName = "مؤقت", guestPhone = "", guestNationality = "يمني",
                checkinDate = "2026-01-01T14:01:00", checkoutDate = "2026-01-02T14:00:00",
                actualCheckout = null, status = "provisional", localUuid = "promo-b2",
                calculatedNights = 1, expectedNights = 1
            )
        )
        val moment = com.marina.marina.domain.util.HotelTimeEngine
            .atHotelTime(2026, 1, 3, 15, 0, 0)
        derived.refreshAllActiveBookings(
            enqueueOutbox = false, promoteProvisional = false, nowMillis = moment
        )
        assertEquals("provisional", db.bookingsDao().getById(bookingId)!!.status)
    }

    @Test
    fun derivedRefreshGateCoversTheSevenSyncEntities() {
        // ستة Dart + rooms: تغيّر سعر الغرفة يعيد حساب نشطيها فقط (بند 9).
        assertEquals(
            setOf(
                "bookings", "booking_nights", "payments", "price_adjustments",
                "booking_price_adjustments", "payment_voids", "rooms"
            ),
            BookingDerivedRefreshService.DERIVED_REFRESH_ENTITIES
        )
        assertTrue(BookingDerivedRefreshService.affectsDerived(setOf("payments")))
        assertTrue(BookingDerivedRefreshService.affectsDerived(setOf("rooms")))
        assertFalse(BookingDerivedRefreshService.affectsDerived(setOf("guest_infos")))
    }

    /** حجز بليالٍ مخزنة Jan1..Jan3 بسعر 100، لحالات الإلغاء/إعادة التفعيل. */
    private suspend fun seedStay(
        status: String,
        actualCheckout: String?,
        checkoutDate: String = "2026-01-10T14:01:00",
        uuid: String = "stay-b1"
    ): Long {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "101", type = "single", price = 100.0,
                status = "محجوزة", localUuid = "stay-room-$uuid"
            )
        )
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "",
                guestNationality = "يمني",
                checkinDate = "2026-01-01T14:01:00",
                checkoutDate = checkoutDate,
                actualCheckout = actualCheckout,
                status = status, localUuid = uuid,
                calculatedNights = 3, expectedNights = 9,
                totalDueCached = 300.0
            )
        )
        for (day in listOf("2026-01-01", "2026-01-02", "2026-01-03")) {
            db.bookingNightsDao().insert(
                BookingNightEntity(
                    bookingLocalId = bookingId, hotelDayKey = day,
                    nightStart = "${day}T14:01:00", nightEnd = "${day}T23:59:00",
                    nightlyRate = 100.0, baseRate = 100.0, finalRate = 100.0,
                    sequence = day.takeLast(2).toInt(),
                    localUuid = "stay-night-$uuid-$day", bookingUuidCache = uuid
                )
            )
        }
        return bookingId
    }

    @Test
    fun cancelledStayNightsStayLockedAfterDays() = runBlocking {
        // إلغاء مختوم Jan3: إعادة حساب Jan6 لا تولّد Jan4..Jan6.
        val bookingId = seedStay(
            status = "ملغي", actualCheckout = "2026-01-03T15:00:00"
        )
        val moment = HotelTimeEngine.atHotelTime(2026, 1, 6, 15, 0, 0)
        assertTrue(derived.refreshForBookingId(bookingId, nowMillis = moment))
        val live = db.bookingNightsDao().getByBooking(bookingId)
        assertEquals(
            listOf("2026-01-01", "2026-01-02", "2026-01-03"),
            live.map { it.hotelDayKey }.sorted()
        )
        assertEquals(300.0, db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.001)
    }

    @Test
    fun reactivatingCancelledDoesNotBillCancellationGap() = runBlocking {
        // إعادة تفعيل ملغي: نشط بختم إلغاء Jan3 معلّق، والآن Jan6.
        val bookingId = seedStay(
            status = "محجوزة", actualCheckout = "2026-01-03T15:00:00"
        )
        val moment = HotelTimeEngine.atHotelTime(2026, 1, 6, 15, 0, 0)
        assertTrue(derived.refreshForBookingId(bookingId, nowMillis = moment))
        val booking = db.bookingsDao().getById(bookingId)!!
        // الختم مُسح بعد تحويل فجوته فالمغادرة الثانية ممكنة.
        org.junit.Assert.assertNull(booking.actualCheckout)
        val all = db.bookingNightsDao().getAllByBookingIncludingDeleted(bookingId)
        assertEquals(
            listOf("2026-01-01", "2026-01-02", "2026-01-03", "2026-01-06"),
            all.filter { it.deletedAt == null }.map { it.hotelDayKey }.sorted()
        )
        val gap = all.filter { it.hotelDayKey in setOf("2026-01-04", "2026-01-05") }
        assertEquals(2, gap.size)
        assertTrue(gap.all {
            it.deletedAt != null &&
                it.origin == BookingDerivedRefreshService.CANCELLED_GAP_ORIGIN
        })
        // Jan1..Jan3 + Jan6 فقط: فترة الإلغاء غير مفوترة.
        assertEquals(400.0, booking.totalDueCached, 0.001)
        assertEquals(4, booking.calculatedNights)
        // قبور الفجوة ومسح الختم يسافران في outbox.
        val pending = db.outboxDao().getPendingPrimary().first()
        assertTrue(pending.any {
            it.entity == "booking_nights" && it.op == "delete" &&
                gap.any { row -> row.localUuid == it.localUuid }
        })
        assertTrue(pending.any {
            it.entity == "bookings" && it.payload.contains("actual_checkout")
        })
        // إعادة حساب لاحقة Jan7: ليلة جديدة ولا إحياء للفجوة.
        val next = HotelTimeEngine.atHotelTime(2026, 1, 7, 15, 0, 0)
        assertTrue(derived.refreshForBookingId(bookingId, nowMillis = next))
        val after = db.bookingNightsDao().getAllByBookingIncludingDeleted(bookingId)
        assertEquals(
            listOf(
                "2026-01-01", "2026-01-02", "2026-01-03",
                "2026-01-06", "2026-01-07"
            ),
            after.filter { it.deletedAt == null }.map { it.hotelDayKey }.sorted()
        )
        assertEquals(500.0, db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.001)
    }

    @Test
    fun reactivatingCompletedGeneratesNewNights() = runBlocking {
        // مكتمل أُعيد تفعيله: الختم ممسوح والحالة نشطة، فتتولد
        // ليالي Jan4..Jan6 عند إعادة الحساب.
        val bookingId = seedStay(status = "محجوزة", actualCheckout = null)
        val moment = HotelTimeEngine.atHotelTime(2026, 1, 6, 15, 0, 0)
        assertTrue(derived.refreshForBookingId(bookingId, nowMillis = moment))
        val live = db.bookingNightsDao().getByBooking(bookingId)
        assertEquals(6, live.size)
        assertEquals(600.0, db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.001)
    }

    @Test
    fun receiverDoesNotRestoreShortenedSyncedNight() = runBlocking {
        // تقصير نشط وصل المستقبِل: مغادرة مختصرة Jan3 وليلة
        // متزامنة Jan5 حية — إعادة بناء السحب تدفنها ولا تستعيدها.
        val bookingId = seedStay(
            status = "محجوزة", actualCheckout = null,
            checkoutDate = "2026-01-03T14:01:00", uuid = "short-b1"
        )
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-01-05",
                nightStart = "2026-01-05T14:01:00",
                nightEnd = "2026-01-05T23:59:00",
                nightlyRate = 100.0, baseRate = 100.0, finalRate = 100.0,
                sequence = 5, localUuid = "short-night-jan5",
                bookingUuidCache = "short-b1", origin = "remote"
            )
        )
        val moment = HotelTimeEngine.atHotelTime(2026, 1, 3, 15, 0, 0)
        derived.refreshAffectedBookings(
            setOf("short-b1"), enqueueOutbox = false, nowMillis = moment
        )
        val jan5 = db.bookingNightsDao().getByLocalUuid("short-night-jan5")!!
        assertTrue(jan5.deletedAt != null)
        assertEquals(300.0, db.bookingsDao().getById(bookingId)!!.totalDueCached, 0.001)
    }

    @Test
    fun shorteningActiveEnqueuesSyncedNightTombstone() = runBlocking {
        // مرسِل التقصير: تعديل محلي يدفن ليلة متزامنة Jan5 وقبرها
        // يدخل outbox رغم غياب سماح تعديل السعر.
        val bookingId = seedStay(
            status = "محجوزة", actualCheckout = null,
            checkoutDate = "2026-01-03T14:01:00", uuid = "short-b2"
        )
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-01-05",
                nightStart = "2026-01-05T14:01:00",
                nightEnd = "2026-01-05T23:59:00",
                nightlyRate = 100.0, baseRate = 100.0, finalRate = 100.0,
                sequence = 5, localUuid = "short2-night-jan5",
                bookingUuidCache = "short-b2", origin = "remote"
            )
        )
        val moment = HotelTimeEngine.atHotelTime(2026, 1, 3, 15, 0, 0)
        assertTrue(
            derived.refreshForBookingId(
                bookingId, enqueueOutbox = true, nowMillis = moment
            )
        )
        val pending = db.outboxDao().getPendingPrimary().first()
        val tombstone = pending.single {
            it.entity == "booking_nights" &&
                it.localUuid == "short2-night-jan5"
        }
        assertEquals("delete", tombstone.op)
        assertTrue(tombstone.payload.contains("deleted_at"))
    }

    /** بناء OutboxRepository بلا شبكة — نفس نمط RepositoryEpochParityTest. */
    private fun outboxRepository(): OutboxRepository {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val syncPreferences = com.marina.marina.data.remote.SyncPreferences(
            com.marina.marina.di.EncryptedSharedPreferencesManager(context)
        )
        val workerApi = java.lang.reflect.Proxy.newProxyInstance(
            com.marina.marina.data.remote.CloudflareWorkerApi::class.java.classLoader,
            arrayOf(com.marina.marina.data.remote.CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in frozen test: ${method.name}")
        } as com.marina.marina.data.remote.CloudflareWorkerApi
        val syncService = com.marina.marina.data.remote.CloudflareSyncService(
            api = workerApi,
            config = com.marina.marina.data.remote.CloudflareConfig(context),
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
}
