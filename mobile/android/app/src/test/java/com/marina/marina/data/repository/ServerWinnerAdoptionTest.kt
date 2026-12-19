package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.google.gson.JsonParser
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.remote.WorkerPullResponse
import com.marina.marina.data.remote.WorkerPushResponse
import com.marina.marina.data.remote.WorkerPushResult
import com.marina.marina.data.remote.WorkerPushSummary
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import java.io.IOException
import java.lang.reflect.Proxy
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Call
import retrofit2.Response

/**
 * بنود مزامنة 2/3/9 (مراجعة 2026-12-18): اعتماد نسخة الخادم
 * الفائزة بعد merged/lost_race/duplicate/superseded، لا دفن بفشل
 * شبكة، جلب صف التسوية بفلتر كيان/UUID، وتحديث store() لصف قائم
 * حجوزات/مدفوعات بعد ABORT (تنسيق مسار المالية).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ServerWinnerAdoptionTest {

    private lateinit var db: AppDatabase
    private lateinit var registry: SyncIngestorRegistry
    private lateinit var preferences: SyncPreferences
    private lateinit var context: Context

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        registry = SyncIngestorRegistry(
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
        preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        preferences.saveDeviceId("device-a")
        preferences.saveAuthToken("synthetic-jwt")
    }

    @After
    fun tearDown() {
        db.close()
    }

    /** API وهمي: المعالج يعيد Response أو يرمي (شبكة). */
    private fun outboxWith(handler: (String, Array<out Any?>?) -> Response<*>): OutboxRepository {
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, args ->
            Proxy.newProxyInstance(
                Call::class.java.classLoader, arrayOf(Call::class.java)
            ) { _, call, _ ->
                check(call.name == "execute") { "Unexpected call ${method.name}.${call.name}" }
                handler(method.name, args)
            }
        } as CloudflareWorkerApi
        return OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = CloudflareSyncService(api, CloudflareConfig(context), preferences),
            preferences = preferences,
            syncIngestorRegistry = registry,
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    private fun pushResponse(result: WorkerPushResult): Response<WorkerPushResponse> =
        Response.success(
            WorkerPushResponse(
                results = listOf(result),
                summary = WorkerPushSummary(1, 1, 0, 0)
            )
        )

    private suspend fun seedRoomAndOutbox(
        uuid: String = "room-1",
        localPrice: Double = 100.0,
        localLastModified: Long = 2_000L,
        attempts: Int = 0
    ): Long {
        db.roomsDao().insert(
            RoomEntity(
                roomNumber = "101", type = "single", price = localPrice,
                status = "available", localUuid = uuid,
                lastModified = localLastModified, updatedAt = localLastModified,
                version = 3, vectorClock = "{\"device-a\":3}"
            )
        )
        return db.outboxDao().insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = uuid,
                payload = """{"local_uuid":"$uuid","price":$localPrice,"last_modified":$localLastModified}""",
                clientTs = 1L, attempts = attempts,
                idempotencyKey = "rooms_update_${uuid}_key"
            )
        )
    }

    private fun roomRecordJson(uuid: String, price: Double, lastModified: Long) =
        JsonParser.parseString(
            """{"_entity":"rooms","local_uuid":"$uuid","room_number":"101","type":"single",
               "price":$price,"status":"available","cleaning_status":"clean",
               "last_modified":$lastModified,"updated_at":$lastModified,"version":4,
               "vector_clock":"{\"device-b\":4}"}"""
        )

    @Test
    fun lostRaceEmbeddedWinnerRecordIsAdoptedOverNewerLocalStamp() = runBlocking {
        val outboxId = seedRoomAndOutbox()
        val outbox = outboxWith { method, _ ->
            check(method == "push") { "Unexpected $method" }
            pushResponse(
                WorkerPushResult(
                    idempotencyKey = "rooms_update_room-1_key", success = true,
                    entity = "rooms", entityId = "room-1", error = null,
                    skipped = false, status = "lost_race",
                    record = roomRecordJson("room-1", price = 150.0, lastModified = 1_500L)
                )
            )
        }

        // خسارة السباق تُحسب متجاوزة لا مطبَّقة (مراجعة زر الرفع #2).
        val drain = outbox.processPendingDetailed()
        assertEquals(0, drain.appliedCount)
        assertEquals(1, drain.supersededCount)
        assertEquals(1, drain.deliveredCount)

        // الفائز اعتُمد رغم طابع محلي أحدث ظاهرياً (تجاوز LWW).
        assertEquals(150.0, db.roomsDao().getByLocalUuid("room-1")!!.price, 0.001)
        assertTrue(db.outboxDao().getPendingPrimary().first().isEmpty())
        assertTrue(
            db.syncConflictsDao().getAllOnce().any { it.resolution.startsWith("lost_race") }
        )
        assertEquals(outboxId, db.syncConflictsDao().getAllOnce().first().logId)
    }

    @Test
    fun mergedWithoutEmbeddedRecordFetchesWinnerByRecordEndpoint() = runBlocking {
        seedRoomAndOutbox()
        val calls = mutableListOf<String>()
        val outbox = outboxWith { method, args ->
            calls += method
            when (method) {
                "push" -> pushResponse(
                    WorkerPushResult(
                        idempotencyKey = "rooms_update_room-1_key", success = true,
                        entity = "rooms", entityId = "room-1", error = null,
                        skipped = false, status = "merged",
                        mergeConflicts = listOf("price")
                    )
                )
                "record" -> {
                    assertEquals("rooms", args?.get(0))
                    assertEquals("room-1", args?.get(1))
                    Response.success(
                        JsonParser.parseString(
                            """{"record":${roomRecordJson("room-1", 175.0, 1_600L)}}"""
                        )
                    )
                }
                else -> error("Unexpected $method")
            }
        }

        assertEquals(1, outbox.processPending())
        assertEquals(listOf("push", "record"), calls)
        assertEquals(175.0, db.roomsDao().getByLocalUuid("room-1")!!.price, 0.001)
    }

    @Test
    fun supersededFallsBackToFilteredPullPagingUntilRowFound() = runBlocking {
        seedRoomAndOutbox()
        var pullPages = 0
        val outbox = outboxWith { method, args ->
            when (method) {
                "push" -> pushResponse(
                    WorkerPushResult(
                        idempotencyKey = "rooms_update_room-1_key", success = true,
                        entity = "rooms", entityId = "room-1", error = null,
                        skipped = false, status = "superseded",
                        superseded = JsonParser.parseString("true")
                    )
                )
                // Worker أقدم بلا نقطة record.
                "record" -> Response.error<Any>(
                    404, "".toResponseBody("application/json".toMediaType())
                )
                "pull" -> {
                    pullPages++
                    // فلترا الكيان/UUID يصلان السلك.
                    assertEquals("rooms", args?.get(6))
                    assertEquals("room-1", args?.get(7))
                    if (pullPages == 1) {
                        Response.success(
                            WorkerPullResponse(
                                changes = listOf(
                                    mapOf(
                                        "_entity" to "rooms", "local_uuid" to "other-room",
                                        "room_number" to "102", "type" to "single",
                                        "price" to 90.0, "status" to "available"
                                    )
                                ),
                                cursor = "1000", epoch = null, hasMore = true,
                                remaining = null, errors = null, serverTime = null
                            )
                        )
                    } else {
                        Response.success(
                            WorkerPullResponse(
                                changes = listOf(
                                    mapOf(
                                        "_entity" to "rooms", "local_uuid" to "room-1",
                                        "room_number" to "101", "type" to "single",
                                        "price" to 180.0, "status" to "available",
                                        "cleaning_status" to "clean",
                                        "last_modified" to 1_700L, "updated_at" to 1_700L,
                                        "version" to 5, "vector_clock" to "{\"device-b\":5}"
                                    )
                                ),
                                cursor = "2000", epoch = null, hasMore = false,
                                remaining = null, errors = null, serverTime = null
                            )
                        )
                    }
                }
                else -> error("Unexpected $method")
            }
        }

        assertEquals(1, outbox.processPending())
        assertEquals(2, pullPages)
        assertEquals(180.0, db.roomsDao().getByLocalUuid("room-1")!!.price, 0.001)
        assertTrue(
            db.syncConflictsDao().getAllOnce().any { it.resolution == "superseded:lww" }
        )
    }

    @Test
    fun networkAndServerErrorsNeverCountAttemptsOrBury() = runBlocking {
        val id = seedRoomAndOutbox(attempts = 4)
        var mode = "io"
        val outbox = outboxWith { method, _ ->
            check(method == "push")
            when (mode) {
                "io" -> throw IOException("blocked")
                else -> Response.error<Any>(
                    503, "".toResponseBody("application/json".toMediaType())
                )
            }
        }

        repeat(3) { assertEquals(0, outbox.processPending()) }
        mode = "503"
        repeat(2) { assertEquals(0, outbox.processPending()) }

        val row = db.outboxDao().getById(id)!!
        assertEquals("pending", row.processingStatus)
        assertEquals(4, row.attempts)
        assertEquals(5, row.primaryAttempts)
        assertTrue(outbox.lastDrainHadTransientFailure)
        assertTrue(db.outboxDao().getDeadLetterPrimary().first().isEmpty())
    }

    @Test
    fun httpClientErrorNeverBuriesBatch() = runBlocking {
        // فشل دفعة كاملة عابر لأغراض الدفن (بند 8): 400 قد يسمّمه
        // صف واحد، فلا تُدفن الدفعة ولا تُحرق محاولة مهما تكرر —
        // الرفض الدائم يصل نتيجةً لكل عملية على حدة فيُدفن وحده.
        val id = seedRoomAndOutbox(attempts = 4)
        val outbox = outboxWith { method, _ ->
            check(method == "push")
            Response.error<Any>(400, "".toResponseBody("application/json".toMediaType()))
        }

        assertEquals(0, outbox.processPending())

        val row = db.outboxDao().getById(id)!!
        assertEquals("pending", row.processingStatus)
        assertEquals(4, row.attempts)
        assertTrue(outbox.lastDrainHadTransientFailure)
        assertTrue(db.outboxDao().getDeadLetterPrimary().first().isEmpty())
        assertTrue(
            db.syncConflictsDao().getAllOnce()
                .none { it.resolution.startsWith("dead_letter") }
        )
    }

    @Test
    fun internalErrorResultNeverBuries() = runBlocking {
        // internal_error عطل خادمي عابر (بند 8): لا حرق محاولة ولا
        // دفن مهما تكرر — يبقى pending مع تصعيد backoff.
        val id = seedRoomAndOutbox(attempts = 4)
        val outbox = outboxWith { method, _ ->
            check(method == "push")
            pushResponse(
                WorkerPushResult(
                    idempotencyKey = "rooms_update_room-1_key", success = false,
                    entity = "rooms", entityId = "room-1", error = "boom",
                    skipped = false, status = "internal_error"
                )
            )
        }

        assertEquals(0, outbox.processPending())
        val row = db.outboxDao().getById(id)!!
        assertEquals("pending", row.processingStatus)
        assertEquals(4, row.attempts)
        assertTrue(outbox.lastDrainHadTransientFailure)
        assertTrue(db.outboxDao().getDeadLetterPrimary().first().isEmpty())
    }

    @Test
    fun cleanSuccessNeedsNoAdoptionFetch() = runBlocking {
        seedRoomAndOutbox()
        val calls = mutableListOf<String>()
        val outbox = outboxWith { method, _ ->
            calls += method
            pushResponse(
                WorkerPushResult(
                    idempotencyKey = "rooms_update_room-1_key", success = true,
                    entity = "rooms", entityId = "room-1", error = null,
                    skipped = false, status = null
                )
            )
        }
        assertEquals(1, outbox.processPending())
        assertEquals(listOf("push"), calls)
        assertEquals(100.0, db.roomsDao().getByLocalUuid("room-1")!!.price, 0.001)
    }

    /**
     * تنسيق المالية: insert الحجوزات/المدفوعات ABORT — تحديث وارد
     * لصف قائم عبر store() يجب أن يكون update في المكان لا إدراجاً
     * يرمي قيداً فيُحجر، ولا يطمس صفاً آخر ولا يكرر الصف.
     */
    @Test
    fun ingestUpdateOfExistingBookingAndPaymentUpdatesInPlace() = runBlocking {
        val bookingId = db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "101", guestName = "قبل", guestPhone = "700",
                guestNationality = "يمني", checkinDate = "2026-09-01 14:01",
                status = "نشط", localUuid = "booking-store-1",
                lastModified = 1_000L, updatedAt = 1_000L, version = 1
            )
        )
        val paymentId = db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId, bookingUuidCache = "booking-store-1",
                amount = 100.0, paymentDate = "2026-09-01", paymentMethod = "cash",
                revenueType = "room",
                localUuid = "payment-store-1",
                lastModified = 1_000L, updatedAt = 1_000L, version = 1
            )
        )

        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "bookings", "local_uuid" to "booking-store-1",
                    "room_number" to "101", "guest_name" to "بعد", "guest_phone" to "700",
                    "guest_nationality" to "يمني", "checkin_date" to "2026-09-01 14:01",
                    "status" to "نشط", "last_modified" to 2_000L, "updated_at" to 2_000L,
                    "version" to 2
                ),
                mapOf(
                    "_entity" to "payments", "local_uuid" to "payment-store-1",
                    "booking_uuid_cache" to "booking-store-1", "amount" to 250.0,
                    "payment_date" to "2026-09-01", "payment_method" to "cash",
                    "revenue_type" to "room",
                    "last_modified" to 2_000L, "updated_at" to 2_000L, "version" to 2
                )
            )
        )

        assertEquals(2, report.applied)
        assertEquals(0, report.failed)
        assertTrue(db.syncQuarantineDao().getAll().isEmpty())
        val booking = db.bookingsDao().getByLocalUuid("booking-store-1")!!
        assertEquals(bookingId, booking.id)
        assertEquals("بعد", booking.guestName)
        val payment = db.paymentsDao().getByLocalUuid("payment-store-1")!!
        assertEquals(paymentId, payment.id)
        assertEquals(250.0, payment.amount, 0.001)
        assertEquals(bookingId, payment.bookingLocalId)
    }

    @Test
    fun ingestNewBookingAndPaymentStillInserts() = runBlocking {
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "bookings", "local_uuid" to "booking-store-new",
                    "room_number" to "102", "guest_name" to "جديد", "guest_phone" to "701",
                    "guest_nationality" to "يمني", "checkin_date" to "2026-09-02 14:01",
                    "status" to "نشط", "last_modified" to 2_000L, "updated_at" to 2_000L,
                    "version" to 1
                )
            )
        )
        assertEquals(1, report.applied)
        assertEquals(0, report.failed)
        val booking = db.bookingsDao().getByLocalUuid("booking-store-new")!!
        assertTrue(booking.id != 0L)
    }
}
