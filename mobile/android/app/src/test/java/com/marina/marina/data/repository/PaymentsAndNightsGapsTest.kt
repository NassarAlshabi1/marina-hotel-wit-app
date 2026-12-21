package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.google.gson.JsonNull
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.PaymentVoid
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.IdGen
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
 * فجوات عالية الخطورة غير مغطاة: اشتقاق `hotel_day_key` عند إدراج دفعة،
 * محتوى سجل تدقيق الإلغاء وروابط UUID، مستودع سجلات الإلغاء، رفض/تراجع
 * `replaceNights` (مكرر/قبر/إعادة ربط بذاكرة UUID)، دفن max-attempts مع
 * تعارض مرئي، وبقاء المسح الصريح null عبر تجميع outbox.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PaymentsAndNightsGapsTest {

    private lateinit var db: AppDatabase
    private lateinit var outbox: OutboxRepository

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
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private fun paymentsRepository(
        sessions: UserSessionManager = UserSessionManager()
    ): PaymentsRepositoryImpl {
        val enhanced = EnhancedBookingCalculationService(
            db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
            db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox, db
        )
        val derived = BookingDerivedRefreshService(
            db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(),
            db.bookingNightsDao(), enhanced, outbox
        )
        val bookings = BookingsRepositoryImpl(db, db.bookingsDao(), outbox, derived)
        return PaymentsRepositoryImpl(
            db.paymentsDao(), db.paymentVoidsDao(), outbox, db, bookings, sessions
        )
    }

    private fun nightsRepository() = BookingNightsRepositoryImpl(
        db, db.bookingsDao(), db.bookingNightsDao(),
        db.bookingPriceAdjustmentsDao(), db.hotelDayLedgerDao(), outbox
    )

    private suspend fun seedBooking(uuid: String = "booking-uuid-1"): Long =
        db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "ضيف", guestPhone = "700",
                guestNationality = "يمني", checkinDate = "2026-09-01 14:01",
                status = "active", localUuid = uuid
            )
        )

    private fun night(day: String, rate: Double = 5000.0) = BookingNight(
        hotelDayKey = day, nightStart = "$day 14:01", nightEnd = "$day 14:00",
        nightlyRate = rate, baseRate = rate, finalRate = rate
    )

    // -------------------------------------------------------------------------
    // المدفوعات: اشتقاق اليوم الفندقي + رابط الحجز UUID
    // -------------------------------------------------------------------------

    @Test
    fun insertDerivesHotelDayKeyAcrossBoundaryAndLinksBookingUuid() = runBlocking {
        val bookingId = seedBooking()
        val payments = paymentsRepository()

        suspend fun insertedKey(payment: Payment): Pair<String?, String?> {
            val id = payments.insert(payment)
            val row = requireNotNull(db.paymentsDao().getById(id))
            return row.hotelDayKey to row.bookingUuidCache
        }

        // تاريخ بلا وقت يدل على يومه نفسه — لا يُرمى لليوم السابق.
        assertEquals(
            "2026-09-02" to "booking-uuid-1",
            insertedKey(
                Payment(
                    amount = 100.0, paymentDate = "2026-09-02", paymentMethod = "نقدي",
                    revenueType = "room", bookingLocalId = bookingId
                )
            )
        )
        // قبل 14:01: اليوم الفندقي السابق. عند 14:01 تماماً: الحالي.
        assertEquals(
            "2026-09-02",
            insertedKey(
                Payment(amount = 100.0, paymentDate = "2026-09-03 10:00",
                    paymentMethod = "نقدي", revenueType = "room")
            ).first
        )
        assertEquals(
            "2026-09-03",
            insertedKey(
                Payment(amount = 100.0, paymentDate = "2026-09-03 14:01",
                    paymentMethod = "نقدي", revenueType = "room")
            ).first
        )
        // مفتاح صريح من المستدعي لا يُستبدل ولو خالف التاريخ.
        assertEquals(
            "2026-09-03",
            insertedKey(
                Payment(amount = 100.0, paymentDate = "2026-09-03 10:00",
                    hotelDayKey = "2026-09-03", paymentMethod = "نقدي", revenueType = "room")
            ).first
        )
        // بلا تاريخ ولا مفتاح: اليوم الفندقي الحالي.
        val before = HotelTimeEngine.currentHotelDayKey()
        val blankKey = insertedKey(
            Payment(amount = 100.0, paymentMethod = "نقدي", revenueType = "room")
        ).first
        assertTrue(blankKey == before || blankKey == HotelTimeEngine.currentHotelDayKey())
    }

    @Test
    fun voidWritesAuditRowWithStableUuidLinksAndBothOutboxOps() = runBlocking {
        val bookingId = seedBooking()
        val payments = paymentsRepository()
        val currentDay = HotelTimeEngine.currentHotelDayKey()
        val id = payments.insert(
            Payment(
                amount = 401.0, paymentDate = "$currentDay 15:00",
                hotelDayKey = currentDay, paymentMethod = "نقدي",
                revenueType = "room", bookingLocalId = bookingId
            )
        )
        val inserted = requireNotNull(db.paymentsDao().getById(id))

        payments.void(id, voidedBy = "مدير", voidReason = "خطأ إدخال")

        val voided = requireNotNull(db.paymentsDao().getById(id))
        assertTrue(voided.isVoided)
        assertEquals("خطأ إدخال", voided.voidReason)
        assertEquals("مدير", voided.voidedBy)

        val audit = db.paymentVoidsDao().getAllOnce().single()
        assertEquals(inserted.localUuid, audit.originalPaymentUuid)
        assertEquals(inserted.localUuid, audit.paymentUuid)
        assertEquals("booking-uuid-1", audit.bookingUuid)
        assertEquals(401L, audit.voidedAmount)
        assertEquals(401.0, audit.originalAmount ?: -1.0, 0.0)
        assertEquals(currentDay, audit.hotelDayKey)
        assertTrue(audit.localUuid.isNotBlank())
        assertTrue(audit.createdAt in 1_000_000_000L..2_000_000_000L)

        val pending = db.outboxDao().getPendingPrimary().first()
        val voidOp = pending.single { it.entity == "payment_voids" }
        assertEquals("insert", voidOp.op)
        assertEquals(audit.localUuid, voidOp.localUuid)
        assertTrue(voidOp.payload.contains(inserted.localUuid))
        // إنشاء الدفعة وإلغاؤها قبل أي إرسال يتجمعان في صف واحد يحمل سبب الإلغاء.
        val paymentOps = pending.filter { it.entity == "payments" }
        assertEquals(1, paymentOps.size)
        assertTrue(paymentOps.single().payload.contains("خطأ إدخال"))

        // إلغاء معرّف غير موجود: لا تدقيق ولا outbox إضافي.
        val pendingBefore = pending.size
        payments.void(9999L, voidedBy = "مدير", voidReason = "وهمي")
        assertEquals(1, db.paymentVoidsDao().getAllOnce().size)
        assertEquals(pendingBefore, db.outboxDao().getPendingPrimary().first().size)
    }

    @Test
    fun voidOnlyCurrentHotelDayPaymentEvenWithPaymentsVoidPermission() = runBlocking {
        // قرار المالك الأحدث 2026-12-18: إلغاء الدفعات لليوم الفندقي
        // الحالي فقط حتى بصلاحية payments.void؛ حسم المعلّقة الإرثية
        // اليدوي الصريح قرار مستقل لا يخضع لقيد اليوم.
        val bookingId = seedBooking()
        val sessions = UserSessionManager()
        val payments = paymentsRepository(sessions)
        val currentDay = HotelTimeEngine.currentHotelDayKey()
        val previousDay = HotelTimeEngine.shiftCalendarDateKey(currentDay, -3)!!
        val previousId = payments.insert(
            Payment(
                amount = 7000.0, paymentDate = "$previousDay 15:00",
                hotelDayKey = previousDay, paymentMethod = "نقدي",
                revenueType = "room", bookingLocalId = bookingId
            )
        )
        // بلا صلاحية: مرفوض ولا أثر.
        val denied = runCatching { payments.softDelete(previousId, "خطأ") }
        assertTrue(denied.exceptionOrNull() is IllegalStateException)
        assertTrue(!requireNotNull(db.paymentsDao().getById(previousId)).isVoided)

        sessions.startSession(
            AuthUser(
                id = 7, username = "cashier", userType = "employee",
                permissions = listOf("payments.view", "payments.void")
            )
        )
        // بصلاحية payments.void: دفعة اليوم السابق مرفوضة برسالة واضحة،
        // في الإلغاء الفردي softDelete والمباشر void على السواء.
        val previousDenied = runCatching {
            payments.softDelete(previousId, "أُدخلت بالخطأ في يوم سابق")
        }
        assertTrue(previousDenied.exceptionOrNull() is IllegalStateException)
        assertEquals(
            "إلغاء الدفعات مسموح لليوم الفندقي الحالي فقط",
            previousDenied.exceptionOrNull()?.message
        )
        val directDenied = runCatching {
            payments.void(previousId, voidedBy = "cashier", voidReason = "خطأ")
        }
        assertTrue(directDenied.exceptionOrNull() is IllegalStateException)
        assertTrue(!requireNotNull(db.paymentsDao().getById(previousId)).isVoided)
        assertTrue(db.paymentVoidsDao().getAllOnce().isEmpty())

        // دفعة اليوم الفندقي الحالي تُلغى بصلاحية payments.void.
        val currentId = payments.insert(
            Payment(
                amount = 7000.0, paymentDate = "$currentDay 15:00",
                hotelDayKey = currentDay, paymentMethod = "نقدي",
                revenueType = "room", bookingLocalId = bookingId
            )
        )
        payments.softDelete(currentId, "أُدخلت بالخطأ اليوم")
        val voided = requireNotNull(db.paymentsDao().getById(currentId))
        assertTrue(voided.isVoided)
        assertEquals("أُدخلت بالخطأ اليوم", voided.voidReason)
        val audit = db.paymentVoidsDao().getAllOnce().single()
        assertEquals(currentDay, audit.hotelDayKey)
        assertEquals(7000L, audit.voidedAmount)
        // إعادة الإلغاء لا تدقيق مكرر.
        payments.softDelete(currentId, "مرة أخرى")
        assertEquals(1, db.paymentVoidsDao().getAllOnce().size)

        // المعلّقة الإرثية من يوم سابق: الإلغاء العادي مرفوض، والحسم
        // اليدوي الصريح يمر رغم قيد اليوم لأنه قرار مستقل.
        val pendingId = payments.insert(
            Payment(
                amount = 3000.0, paymentDate = "$previousDay 16:00",
                hotelDayKey = previousDay, paymentMethod = "نقدي",
                revenueType = "room", bookingLocalId = bookingId,
                isPendingBalance = true
            )
        )
        val pendingDenied = runCatching { payments.softDelete(pendingId, "خطأ") }
        assertTrue(pendingDenied.exceptionOrNull() is IllegalStateException)
        assertTrue(!requireNotNull(db.paymentsDao().getById(pendingId)).isVoided)
        payments.softDelete(
            pendingId, "إلغاء دفعة معلّقة عند الحسم اليدوي",
            allowPendingResolution = true
        )
        assertTrue(requireNotNull(db.paymentsDao().getById(pendingId)).isVoided)
        sessions.endSession()
    }

    @Test
    fun paymentVoidsRepositoryStampsEpochsGeneratesUuidAndFiltersByBooking() = runBlocking {
        val repo = PaymentVoidsRepositoryImpl(db.paymentVoidsDao(), outbox, db)
        val id = repo.voidPayment(
            PaymentVoid(
                originalPaymentUuid = "payment-1", bookingUuid = "booking-a",
                voidedAmount = 100L, voidReason = "سبب", voidedBy = "مدير",
                hotelDayKey = "2026-09-02"
            )
        )
        val stored = requireNotNull(db.paymentVoidsDao().getById(id))
        assertTrue(stored.localUuid.isNotBlank())
        assertTrue(stored.createdAt in 1_000_000_000L..2_000_000_000L)
        assertEquals(stored.createdAt, stored.updatedAt)
        assertEquals(stored.createdAt, stored.lastModified)

        repo.voidPayment(
            PaymentVoid(
                originalPaymentUuid = "payment-2", bookingUuid = "booking-b",
                voidedAmount = 200L, hotelDayKey = "2026-09-02", localUuid = "void-fixed"
            )
        )
        assertEquals(listOf("payment-1"), repo.getByBooking("booking-a").map { it.originalPaymentUuid })
        assertEquals(2, repo.getAll().first().size)
        val voidOps = db.outboxDao().getPendingPrimary().first()
            .filter { it.entity == "payment_voids" }
        assertEquals(setOf(stored.localUuid, "void-fixed"), voidOps.map { it.localUuid }.toSet())
        assertTrue(voidOps.all { it.op == "insert" })
    }

    // -------------------------------------------------------------------------
    // الليالي: رفض ذرّي، قبر يمنع الإحياء مع تراجع كامل، إعادة ربط UUID
    // -------------------------------------------------------------------------

    @Test
    fun replaceNightsRejectsDuplicateBlankAndMissingBookingAtomically() = runBlocking {
        val bookingId = seedBooking()
        val repo = nightsRepository()

        val duplicate = runCatching {
            repo.replaceNights(bookingId, listOf(night("2026-09-01"), night("2026-09-01")))
        }.exceptionOrNull()
        assertTrue(duplicate is IllegalArgumentException)

        val blank = runCatching {
            repo.replaceNights(bookingId, listOf(night("  ")))
        }.exceptionOrNull()
        assertTrue(blank is IllegalArgumentException)

        val missing = runCatching {
            repo.replaceNights(9999L, listOf(night("2026-09-01")))
        }.exceptionOrNull()
        assertTrue(missing is IllegalArgumentException)

        assertTrue(db.bookingNightsDao().getByBooking(bookingId).isEmpty())
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
    }

    @Test
    fun replaceNightsTombstoneBlocksRevivalAndRollsBackWholeReplace() = runBlocking {
        val bookingId = seedBooking()
        db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = bookingId, hotelDayKey = "2026-09-02",
                nightStart = "s", nightEnd = "e", localUuid = "night-tomb",
                bookingUuidCache = "booking-uuid-1", deletedAt = 123L
            )
        )
        val repo = nightsRepository()

        val error = runCatching {
            repo.replaceNights(bookingId, listOf(night("2026-09-01"), night("2026-09-02")))
        }.exceptionOrNull()

        assertTrue(error is IllegalStateException)
        // الليلة الجديدة الأولى تراجعت مع المعاملة كلها — لا صف ولا outbox.
        assertTrue(db.bookingNightsDao().getByBooking(bookingId).isEmpty())
        assertEquals(123L, db.bookingNightsDao().getByLocalUuid("night-tomb")?.deletedAt)
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
    }

    @Test
    fun replaceNightsRelinksRowByBookingUuidCacheAndRenumbersSequence() = runBlocking {
        val bookingId = seedBooking()
        // صف حي ذاكرته UUID الحجز لكن رقمه المحلي يشير لحجز آخر (رابط قديم):
        // يُحدَّث في مكانه ويُعاد ربطه بدل اصطدام الإدراج بالقيد الفريد.
        val orphanId = db.bookingNightsDao().insert(
            BookingNightEntity(
                bookingLocalId = 999L, hotelDayKey = "2026-09-02",
                nightStart = "s", nightEnd = "e", nightlyRate = 5000.0, sequence = 9,
                localUuid = "night-orphan", bookingUuidCache = "booking-uuid-1",
                serverId = 77, version = 3
            )
        )
        val repo = nightsRepository()

        repo.replaceNights(bookingId, listOf(night("2026-09-01"), night("2026-09-02", rate = 6000.0)))

        val rows = db.bookingNightsDao().getByBooking(bookingId)
        assertEquals(2, rows.size)
        val relinked = rows.single { it.hotelDayKey == "2026-09-02" }
        assertEquals(orphanId, relinked.id)
        assertEquals(bookingId, relinked.bookingLocalId)
        assertEquals("night-orphan", relinked.localUuid)
        assertEquals(77, relinked.serverId)
        assertEquals(4, relinked.version)
        assertEquals(6000.0, relinked.nightlyRate, 0.001)
        assertEquals(listOf(1, 2), rows.sortedBy { it.sequence }.map { it.sequence })
        // الليلة الجديدة بهوية حتمية من UUID الحجز واليوم.
        val created = rows.single { it.hotelDayKey == "2026-09-01" }
        assertEquals(IdGen.bookingNightUuid("booking-uuid-1", "2026-09-01"), created.localUuid)
        assertEquals("booking-uuid-1", created.bookingUuidCache)
    }

    // -------------------------------------------------------------------------
    // المزامنة: دفن max-attempts + مسح null عبر التجميع
    // -------------------------------------------------------------------------

    @Test
    fun processPendingNeverBuriesOnNetworkFailureEvenAtAttemptLimit() = runBlocking {
        // عقد بند 3 (2026-12-18): attempts إرثية=5 من فشل شبكة لا
        // تدفن قبل الإرسال — الدفن فقط بعد رد HTTP فعلي مستنفد.
        val context = ApplicationProvider.getApplicationContext<Context>()
        val preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        preferences.saveDeviceId("device-a")
        preferences.saveAuthToken("synthetic-jwt")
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
        val offlineApi = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            Proxy.newProxyInstance(
                retrofit2.Call::class.java.classLoader,
                arrayOf(retrofit2.Call::class.java)
            ) { _, call, _ ->
                check(call.name == "execute") { "Unexpected call ${method.name}.${call.name}" }
                throw java.io.IOException("network blocked")
            }
        } as CloudflareWorkerApi
        val offlineOutbox = OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(
                api = offlineApi, config = CloudflareConfig(context), preferences = preferences
            ),
            preferences = preferences,
            syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
        val id = db.outboxDao().insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "room-exhausted",
                payload = "{}", clientTs = 1L, attempts = 5
            )
        )

        assertEquals(0, offlineOutbox.processPending())

        // بقي معلّقاً بلا دفن وبلا عدّ محاولة HTTP جديدة، مع إشارة
        // فشل عابر لتصعيد backoff.
        assertTrue(db.outboxDao().getDeadLetterPrimary().first().isEmpty())
        assertEquals(listOf(id), db.outboxDao().getPendingPrimary().first().map { it.id })
        assertEquals(5, db.outboxDao().getById(id)!!.attempts)
        assertTrue(offlineOutbox.lastDrainHadTransientFailure)
    }

    @Test
    fun coalescedExplicitNullClearSurvivesPayloadMerge() = runBlocking {
        val first = outbox.enqueue(
            "rooms", "insert", "room-null",
            mapOf("local_uuid" to "room-null", "room_number" to "101", "notes" to "قديمة")
        )
        val second = outbox.enqueue(
            "rooms", "update", "room-null",
            mapOf("local_uuid" to "room-null", "notes" to JsonNull.INSTANCE)
        )

        assertEquals(first, second)
        val pending = db.outboxDao().getPendingPrimary().first()
        assertEquals(1, pending.size)
        assertEquals("insert", pending.single().op)
        // المسح الصريح يبقى null حاضراً في الحمولة المدموجة، وبقية لقطة
        // الإنشاء لا تُمحى بحمولة التحديث الجزئية.
        assertTrue(pending.single().payload.contains("\"notes\":null"))
        assertTrue(pending.single().payload.contains("room_number"))
    }

    @Test
    fun editAndCancelPriceAdjustmentByUuidEnqueueOutbox() = runBlocking {
        val bookingId = seedBooking()
        val repo = nightsRepository()
        val adjId = repo.upsertAdjustment(
            BookingPriceAdjustment(
                bookingLocalUuid = "booking-uuid-1",
                bookingLocalId = bookingId,
                bookingUuid = "booking-uuid-1",
                roomNumber = "101",
                amount = 1000.0,
                effectiveHotelDay = "2026-09-01",
                adjustmentType = 1,
                adjustmentMode = "per_night",
                reason = "زيادة تفاوضية",
                localUuid = "adj-uuid-1"
            )
        )
        assertTrue(adjId > 0)

        // تعديل المبلغ: ريالات كاملة بلا كسور، وإعادة معرّف الحجز.
        assertEquals(bookingId, repo.updateAdjustmentAmount("adj-uuid-1", 1500.9))
        var row = db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-uuid-1")!!
        assertEquals(1500.0, row.amount, 0.0)
        assertTrue(row.isActive)

        // الإلغاء بتعطيل مع ختم الإلغاء.
        assertEquals(
            bookingId,
            repo.deactivateAdjustmentByUuid("adj-uuid-1", "المدير")
        )
        row = db.bookingPriceAdjustmentsDao().getByLocalUuid("adj-uuid-1")!!
        assertEquals(false, row.isActive)
        assertEquals("المدير", row.cancelledBy)
        assertTrue(!row.cancelledAt.isNullOrBlank())

        // كل خطوة في outbox بهوية UUID نفسها.
        val pending = db.outboxDao().getPendingPrimary().first()
            .filter { it.entity == "booking_price_adjustments" }
        assertTrue(pending.isNotEmpty())
        assertTrue(pending.all { it.localUuid == "adj-uuid-1" })
    }

    @Test
    fun editPriceAdjustmentRejectsZeroAmount() = runBlocking {
        seedBooking()
        val repo = nightsRepository()
        repo.upsertAdjustment(
            BookingPriceAdjustment(
                bookingLocalUuid = "booking-uuid-1",
                bookingUuid = "booking-uuid-1",
                amount = 500.0,
                effectiveHotelDay = "2026-09-01",
                adjustmentType = 0,
                localUuid = "adj-uuid-2"
            )
        )
        var rejected = false
        try {
            repo.updateAdjustmentAmount("adj-uuid-2", 0.0)
        } catch (_: IllegalArgumentException) {
            rejected = true
        }
        assertTrue(rejected)
    }
}
