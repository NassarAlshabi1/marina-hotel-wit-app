package com.marina.marina.data.local

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.remote.WorkerPullResponse
import com.marina.marina.data.repository.BookingDerivedRefreshService
import com.marina.marina.data.repository.EnhancedBookingCalculationService
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.repository.SyncIngestorRegistry
import com.marina.marina.data.repository.SyncManager
import com.marina.marina.data.sync.PullCursorPosition
import com.marina.marina.data.sync.SyncOperationRunner
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import java.lang.reflect.Proxy
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import retrofit2.Call
import retrofit2.Response

/**
 * ✅ (مراجعة UUID والمزامنة 2026-12-30 — W7) المؤشر المركّب على العميل.
 *
 * العقد القديم كان يرفض أي صفحة سجلاتها لا تقدّم المؤشر الرقمي
 * («سجلات بلا تقدّم» / «تصفّح متوقف») — وهذا صحيح حصراً للمؤشر
 * الرقمي، لأن الخادم لا يقطع صفحة داخل مجموعة طابع واحد. مع
 * `cursor_uuid` يجوز لصفحتين متتاليتين أن تتشاركا الطابع ويفرقا
 * بالـUUID فقط؛ المثبتات هنا:
 *
 * 1. صفحات داخل مجموعة واحدة تُقبل، ويُرسل المكوّن الثاني كما سُلِّم.
 * 2. المكوّنان يُحفظان معاً بعد الدورة.
 * 3. خادم أقدم (بلا علم keyset_cursor) لا يُعتمد لديه المكوّن الثاني
 *    ولا يُرسَل إليه — فيبقى العقد الرقمي وحراسه كما هي تماماً.
 * 4. تراجع الموضع المركّب مرفوض ولا يُحفظ.
 * 5. تصفير المؤشر (سمّ/epoch/سحب كامل) يمسح المكوّن الثاني معه.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncPullKeysetCursorTest {

    private lateinit var db: AppDatabase
    private lateinit var registry: SyncIngestorRegistry

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        registry = SyncIngestorRegistry(
            db = db,
            roomsDao = db.roomsDao(),
            bookingsDao = db.bookingsDao(),
            paymentsDao = db.paymentsDao(),
            expensesDao = db.expensesDao(),
            employeesDao = db.employeesDao(),
            debtsDao = db.debtsDao(),
            bookingNotesDao = db.bookingNotesDao(),
            bookingNightsDao = db.bookingNightsDao(),
            bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
            guestInfosDao = db.guestInfosDao(),
            shiftNotesDao = db.shiftNotesDao(),
            salaryCyclesDao = db.salaryCyclesDao(),
            salaryPaymentsDao = db.salaryPaymentsDao(),
            salaryWithdrawalsDao = db.salaryWithdrawalsDao(),
            salaryCarryOverLogsDao = db.salaryCarryOverLogsDao(),
            appUsersDao = db.appUsersDao(),
            devicesDao = db.devicesDao(),
            cashTransactionsDao = db.cashTransactionsDao(),
            auditLogsDao = db.auditLogsDao(),
            paymentVoidsDao = db.paymentVoidsDao(),
            priceAdjustmentsDao = db.priceAdjustmentsDao(),
            inventoryDao = db.inventoryDao(),
            blacklistEntriesDao = db.blacklistEntriesDao(),
            hotelDayLedgerDao = db.hotelDayLedgerDao(),
            outboxDao = db.outboxDao(),
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private fun preferences(): SyncPreferences {
        val context = ApplicationProvider.getApplicationContext<Context>()
        return SyncPreferences(EncryptedSharedPreferencesManager(context))
    }

    private fun callOf(response: Response<*>): Call<*> =
        Proxy.newProxyInstance(Call::class.java.classLoader, arrayOf(Call::class.java)) { _, method, _ ->
            check(method.name == "execute")
            response
        } as Call<*>

    /** حجج طلب السحب: المؤشر الرقمي + المكوّن الثاني (إن أُرسل). */
    private data class PullRequest(val cursor: Long, val cursorUuid: String?)

    /** ترتيب معاملات CloudflareWorkerApi.pull: cursor(0) … cursor_uuid(8). */
    private fun recordedRequest(args: Array<Any?>): PullRequest =
        PullRequest(cursor = args[0] as Long, cursorUuid = args[8] as String?)

    private fun manager(prefs: SyncPreferences, api: CloudflareWorkerApi, scope: CoroutineScope): SyncManager {
        val service = CloudflareSyncService(api, CloudflareConfig(ApplicationProvider.getApplicationContext()), prefs)
        val outbox = OutboxRepository(db.outboxDao(), service, prefs, registry, db.syncConflictsDao())
        return SyncManager(
            outbox, service, prefs, registry, SyncOperationRunner(scope, Dispatchers.Unconfined),
            BookingDerivedRefreshService(
                db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(), db.bookingNightsDao(),
                EnhancedBookingCalculationService(
                    db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(),
                    db.paymentsDao(), db.bookingPriceAdjustmentsDao(), outbox
                ),
                outbox
            )
        )
    }

    private fun roomPayload(uuid: String, number: String, updatedAt: Long): Map<String, Any> = mapOf(
        "_entity" to "rooms", "local_uuid" to uuid, "room_number" to number,
        "type" to "single", "price" to 100.0, "status" to "available",
        "cleaning_status" to "clean", "updated_at" to updatedAt
    )

    private fun page(
        rows: List<Map<String, Any>>,
        cursor: Long,
        cursorUuid: String?,
        hasMore: Boolean,
        keyset: Boolean? = true
    ): WorkerPullResponse = WorkerPullResponse(
        changes = rows, cursor = cursor.toString(), cursorUuid = cursorUuid, keysetCursor = keyset,
        epoch = "keyset", hasMore = hasMore, remaining = null, errors = emptyList(), serverTime = null
    )

    private fun readyPrefs(cursor: Long): SyncPreferences = preferences().also {
        it.saveAuthToken("test-worker-token")
        it.saveDeviceId("keyset-device")
        it.saveLastPullCursor(cursor)
        it.saveSyncEpoch("keyset")
        it.setFullReplayPending(false)
        it.setTombstoneSweepDone(true)
    }

    // ─── 1 + 2) صفحات داخل مجموعة طابع واحد ───────────────────────

    @Test
    fun pagesInsideOneTimestampGroupAreAcceptedAndBothComponentsPersistTogether() = runBlocking {
        val prefs = readyPrefs(cursor = 1_000L)
        val t = 2_000L
        val requests = mutableListOf<PullRequest>()
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, args ->
            check(method.name == "pull") { "مسار السحب لا يدفع: ${method.name}" }
            val request = recordedRequest(args!!)
            requests.add(request)
            callOf(Response.success(
                when (request.cursorUuid) {
                    null -> page(listOf(roomPayload("r-a", "A", t)), t, "a", hasMore = true)
                    "a" -> page(listOf(roomPayload("r-b", "B", t)), t, "b", hasMore = true)
                    "b" -> page(emptyList(), t, "b", hasMore = false)
                    else -> error("unexpected cursor_uuid ${request.cursorUuid}")
                }
            ))
        } as CloudflareWorkerApi

        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val pulled = manager(prefs, api, scope).pullOnly()
            assertEquals(2, pulled)
            assertEquals(
                listOf(PullRequest(1_000L, null), PullRequest(2_000L, "a"), PullRequest(2_000L, "b")),
                requests
            )
            // الصفان طُبّقا، والمكوّنان حُفظا معاً.
            assertEquals("A", db.roomsDao().getByLocalUuid("r-a")!!.roomNumber)
            assertEquals("B", db.roomsDao().getByLocalUuid("r-b")!!.roomNumber)
            assertEquals(2_000L, prefs.getLastPullCursor())
            assertEquals("b", prefs.getLastPullCursorUuid())

            // دورة تالية تبدأ من الموضع المركّب المحفوظ.
            assertEquals(0, manager(prefs, api, scope).pullOnly())
            assertEquals(PullRequest(2_000L, "b"), requests.last())
        } finally {
            scope.coroutineContext[Job]!!.cancelAndJoin()
        }
    }

    // ─── 3) خادم أقدم بلا العلم ───────────────────────────────────

    @Test
    fun olderWorkerWithoutTheFlagNeverLendsItsUuidAndKeepsTheNumericContract() = runBlocking {
        val prefs = readyPrefs(cursor = 1_000L)
        val requests = mutableListOf<PullRequest>()
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, args ->
            check(method.name == "pull")
            val request = recordedRequest(args!!)
            requests.add(request)
            // خادم قديم: يرسل سجلات بمؤشر يساوي المؤشر الحالي (المكوّن
            // الثاني الذي يرسله ليس دليلاً على دعمه العقد المركّب).
            callOf(Response.success(
                page(listOf(roomPayload("r-x", "X", 1_000L)), 1_000L, "x", hasMore = false, keyset = null)
            ))
        } as CloudflareWorkerApi

        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            // الحراس الرقمية كما هي: سجلات بلا تقدّم = دورة فاشلة.
            assertEquals(-1, manager(prefs, api, scope).pullOnly())
            assertNull(requests.single().cursorUuid)
            assertEquals(1_000L, prefs.getLastPullCursor())
            assertNull(prefs.getLastPullCursorUuid())
        } finally {
            scope.coroutineContext[Job]!!.cancelAndJoin()
        }
    }

    // ─── 4) تراجع الموضع ───────────────────────────────────────────

    @Test
    fun regressingCompositePositionIsRejectedAndNotPersisted() = runBlocking {
        val prefs = readyPrefs(cursor = 2_000L)
        prefs.saveLastPullCursor(2_000L, "b")
        val api = Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader, arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, args ->
            check(method.name == "pull")
            callOf(Response.success(
                page(listOf(roomPayload("r-a", "A", 2_000L)), 2_000L, "a", hasMore = false)
            ))
        } as CloudflareWorkerApi

        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            assertEquals(-1, manager(prefs, api, scope).pullOnly())
            assertEquals(2_000L, prefs.getLastPullCursor())
            assertEquals("b", prefs.getLastPullCursorUuid())
        } finally {
            scope.coroutineContext[Job]!!.cancelAndJoin()
        }
    }

    // ─── 5) تصفير المؤشر يمسح المكوّن الثاني ───────────────────────

    @Test
    fun resettingTheNumericCursorClearsTheSecondComponentWithIt() {
        val prefs = preferences()
        prefs.saveLastPullCursor(2_000L, "b")
        assertEquals("b", prefs.getLastPullCursorUuid())

        prefs.saveLastPullCursor(0L)
        assertEquals(0L, prefs.getLastPullCursor())
        assertNull(prefs.getLastPullCursorUuid())

        prefs.saveLastPullCursor(2_000L, "b")
        prefs.resetPullCursorForFreshReplay()
        assertNull(prefs.getLastPullCursorUuid())

        prefs.saveLastPullCursor(2_000L, "b")
        prefs.prepareForLocalRestore()
        assertNull(prefs.getLastPullCursorUuid())

        // قيمة قديمة/فارغة = لا مكوّن ثانٍ
        prefs.saveLastPullCursor(2_000L, "   ")
        assertNull(prefs.getLastPullCursorUuid())
    }

    // ─── المقارنة تطابق ترتيب SQLite (BINARY) ─────────────────────

    @Test
    fun compositeOrderingFollowsSqlBinaryOrderNotLocaleOrder() {
        val upper = PullCursorPosition.of(10L, "B-2")
        val lower = PullCursorPosition.of(10L, "a-1")
        // بايتياً 'B' (0x42) < 'a' (0x61)؛ لغوياً العكس — والمطلوب الأول.
        assertTrue(upper.isBefore(lower))
        assertTrue(lower.isAfter(upper))
        assertTrue(PullCursorPosition.of(9L, "z").isBefore(PullCursorPosition.of(10L, "A")))
        // null والفارغ موضع واحد: حدّ الطابق (قبل كل UUID في الطابق نفسه).
        assertEquals(0, PullCursorPosition.of(10L, null).compare(PullCursorPosition.of(10L, "")))
        assertTrue(PullCursorPosition.of(10L, "").isBefore(PullCursorPosition.of(10L, "A")))
        assertTrue(PullCursorPosition.of(10L, null).isAfter(PullCursorPosition.of(10L, null)).not())
    }
}
