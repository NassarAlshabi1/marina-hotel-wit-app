package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.local.entity.CashTransactionEntity
import com.marina.marina.data.local.entity.CustomListItemEntity
import com.marina.marina.data.local.entity.ExpenseEntity
import com.marina.marina.data.local.entity.EmployeeEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.di.DatabaseModule
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Room as RoomModel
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
 * فجوات مزامنة نطاق المستودعات/الكيانات/الواجهة (2026-12-15):
 * #6 custom_list_items، #28 حذف غرفة op=delete، #5 checkout ذرّي،
 * #23 افتراضيات، وتجاهل dead-letter من شاشة الصحة.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class RepositorySyncGapsTest {

    private lateinit var db: AppDatabase
    private lateinit var outbox: OutboxRepository

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        outbox = outboxRepository(context)
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    /** بناء OutboxRepository بلا شبكة — نفس نمط BookingDerivedRefreshFrozenTest. */
    private fun outboxRepository(context: Context): OutboxRepository {
        val syncPreferences = com.marina.marina.data.remote.SyncPreferences(
            com.marina.marina.di.EncryptedSharedPreferencesManager(context)
        )
        val workerApi = java.lang.reflect.Proxy.newProxyInstance(
            com.marina.marina.data.remote.CloudflareWorkerApi::class.java.classLoader,
            arrayOf(com.marina.marina.data.remote.CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in repository sync test: ${method.name}")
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
                paymentsDao = db.paymentsDao(), expensesDao = db.expensesDao(),
                employeesDao = db.employeesDao(), debtsDao = db.debtsDao(),
                bookingNotesDao = db.bookingNotesDao(), bookingNightsDao = db.bookingNightsDao(),
                bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
                guestInfosDao = db.guestInfosDao(), shiftNotesDao = db.shiftNotesDao(),
                salaryCyclesDao = db.salaryCyclesDao(), salaryPaymentsDao = db.salaryPaymentsDao(),
                salaryWithdrawalsDao = db.salaryWithdrawalsDao(),
                salaryCarryOverLogsDao = db.salaryCarryOverLogsDao(),
                appUsersDao = db.appUsersDao(), devicesDao = db.devicesDao(),
                cashTransactionsDao = db.cashTransactionsDao(), auditLogsDao = db.auditLogsDao(),
                paymentVoidsDao = db.paymentVoidsDao(), priceAdjustmentsDao = db.priceAdjustmentsDao(),
                inventoryDao = db.inventoryDao(), blacklistEntriesDao = db.blacklistEntriesDao(),
                hotelDayLedgerDao = db.hotelDayLedgerDao(),
                outboxDao = db.outboxDao(), syncConflictsDao = db.syncConflictsDao()
            ),
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    private suspend fun pending(entity: String): List<OutboxEntity> =
        db.outboxDao().getPendingPrimary().first().filter { it.entity == entity }

    @Test
    fun customListItemsSyncLifecycle() = runBlocking {
        val repo = CustomListsRepositoryImpl(db.customListsDao(), db, outbox)
        val id = repo.insert(CustomListItemEntity(listKey = "expense_type", name = "صيانة"))
        val inserted = requireNotNull(repo.getAllByListKey("expense_type").singleOrNull())
        assertTrue(inserted.localUuid.isNotBlank())

        repo.update(inserted.copy(name = "صيانة عامة"))
        assertEquals(1, repo.deleteById(id))
        // القبر لا يظهر في القراءات.
        assertTrue(repo.getAllByListKey("expense_type").isEmpty())
        assertTrue(repo.getActiveNamesOnce("expense_type").isEmpty())

        // #17 coalescing: إنشاء+تحديث+حذف قبل أي إرسال تندمج في صف
        // واحد op=delete بالحمولة الأحدث — لا ثلاثة صفوف.
        val rows = pending("custom_list_items")
        assertEquals(listOf("delete"), rows.map { it.op })
        assertTrue(rows.all { it.localUuid == inserted.localUuid })

        // إعادة إضافة الاسم نفسه تُحيي الصف المحلي نفسه بهوية UUID
        // جديدة + insert (عقد delete-wins خادمياً؛ نفس الـUUID كان
        // سيُقبر من جديد) لا صفاً محلياً ثانياً.
        val revivedId = repo.insert(
            CustomListItemEntity(listKey = "expense_type", name = "صيانة عامة")
        )
        assertEquals(id, revivedId)
        val revived = repo.getAllByListKey("expense_type").single()
        assertTrue(revived.localUuid.isNotBlank())
        assertTrue(revived.localUuid != inserted.localUuid)
        assertTrue(
            pending("custom_list_items").any {
                it.op == "insert" && it.localUuid == revived.localUuid
            }
        )
    }

    @Test
    fun roomSoftDeleteUsesDeleteOp() = runBlocking {
        val rooms = RoomsRepositoryImpl(db.roomsDao(), db.bookingsDao(), outbox, db)
        val id = rooms.insert(
            RoomModel(roomNumber = "201", type = "double", price = 100.0, status = "vacant")
        )
        rooms.softDelete(id)
        // #17: الحذف قبل إرسال الإنشاء يُجمَّع في صف delete واحد.
        assertEquals(listOf("delete"), pending("rooms").map { it.op })
    }

    @Test
    fun bookingCheckoutEnqueuesAtomically() = runBlocking {
        val derived = BookingDerivedRefreshService(
            db, db.bookingsDao(), db.roomsDao(), db.paymentsDao(), db.bookingNightsDao(),
            EnhancedBookingCalculationService(
                db.bookingsDao(), db.bookingNightsDao(), db.roomsDao(), db.paymentsDao(),
                db.bookingPriceAdjustmentsDao(), outbox, db
            ),
            outbox
        )
        val bookings = BookingsRepositoryImpl(db, db.bookingsDao(), outbox, derived)
        val bookingId = bookings.insert(
            Booking(
                roomNumber = "301", guestName = "ضيف",
                checkinDate = "2026-12-10 12:00", status = "active"
            )
        )
        bookings.checkout(bookingId, "checked_out", "2026-12-13 11:00")
        val stored = requireNotNull(db.bookingsDao().getById(bookingId))
        assertEquals("checked_out", stored.status)
        // #17: checkout قبل إرسال الإنشاء يُجمَّع في صف insert واحد
        // بحمولة checked_out الأحدث.
        assertTrue(
            pending("bookings").any {
                it.op == "insert" && it.localUuid == stored.localUuid &&
                    it.payload.contains("checked_out")
            }
        )
    }

    @Test
    fun enqueuePersistsUuidCompanionIntoLocalRow() = runBlocking {
        // تكامل #14: الرفيق المملوء للحمولة يُحفظ في عمود الصف المحلي
        // نفسه — لا يبقى NULL على جهاز المنشئ رغم وصوله D1.
        val cashId = db.cashTransactionsDao().insert(
            CashTransactionEntity(
                transactionType = "out", amount = 5.0,
                transactionTime = "2026-12-01", localUuid = "cash-uuid-local"
            )
        )
        val expense = ExpenseEntity(
            expenseType = "صيانة", description = "x", amount = 5.0,
            date = "2026-12-01", cashTransactionId = cashId,
            localUuid = "expense-uuid-local"
        )
        val expenseId = db.expensesDao().insert(expense)
        outbox.enqueueObject("expenses", "insert", expense.localUuid, expense.copy(id = expenseId))
        val stored = db.expensesDao().getById(expenseId)!!
        assertEquals("cash-uuid-local", stored.cashTransactionUuid)
        assertTrue(
            pending("expenses").single().payload.contains("cash-uuid-local")
        )
    }

    @Test
    fun discardDeadLetterOnlyDeletesFailedRows() = runBlocking {
        val failedId = db.outboxDao().insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "uuid-failed",
                payload = "{}", clientTs = 1L, idempotencyKey = "k-failed",
                primaryProcessingStatus = "failed", deliveredToPrimary = true
            )
        )
        val pendingId = db.outboxDao().insert(
            OutboxEntity(
                entity = "rooms", op = "update", localUuid = "uuid-pending",
                payload = "{}", clientTs = 2L, idempotencyKey = "k-pending"
            )
        )
        assertEquals(0, outbox.discardDeadLetter(pendingId))
        assertEquals(1, outbox.discardDeadLetter(failedId))
        assertEquals(listOf("uuid-pending"), pending("rooms").map { it.localUuid })
    }

    @Test
    fun enqueuePayloadIsFullSavedEntityAndInventoryMovementCarriesBase() = runBlocking {
        // حمولة نموذج المجال كانت تفقد last_modified/version/id المحفوظة.
        val rooms = RoomsRepositoryImpl(db.roomsDao(), db.bookingsDao(), outbox, db)
        rooms.insert(
            RoomModel(roomNumber = "401", type = "double", price = 100.0, status = "vacant")
        )
        val roomPayload = pending("rooms").single().payload
        assertTrue(roomPayload, roomPayload.contains("\"last_modified\""))
        assertTrue(roomPayload, roomPayload.contains("\"version\""))

        // حركة مخزون: حمولة الصنف كيان كامل + __base بصورة ما قبل الحركة.
        val itemId = db.inventoryDao().insertItem(
            com.marina.marina.data.local.entity.InventoryItemEntity(
                name = "منشفة", currentQuantity = 10.0, localUuid = "inv-item-1",
                createdAt = 1_700_000_000L, updatedAt = 1_700_000_000L,
                lastModified = 1_700_000_000L
            )
        )
        val inventory = InventoryRepositoryImpl(db.inventoryDao(), outbox, db)
        val result = inventory.recordMovement(itemId, "out", 3.0, null)
        assertTrue(result.isSuccess)
        val itemPayload = pending("inventory_items").single().payload
        assertTrue(itemPayload, itemPayload.contains("\"last_modified\""))
        assertTrue(itemPayload, itemPayload.contains("\"__base\""))
        // الأساس يحمل الكمية قبل الحركة (10) والحمولة بعدها (7).
        val baseJson = itemPayload.substringAfter("\"__base\"")
        assertTrue(baseJson, baseJson.contains("\"quantity\":10"))
        assertTrue(itemPayload, itemPayload.contains("\"quantity\":7"))
        val txPayload = pending("inventory_transactions").single().payload
        assertTrue(txPayload, txPayload.contains("\"last_modified\""))
    }

    @Test
    fun ownerDefaultsMatchD1() {
        assertEquals("موظف", EmployeeEntity(name = "أ", basicSalary = 0.0, status = "active").position)
        val adjustment = BookingPriceAdjustmentEntity(
            bookingLocalUuid = "b", amount = 1.0, effectiveHotelDay = "2026-12-10"
        )
        assertEquals(0, adjustment.adjustmentType)
        assertEquals("per_night", adjustment.adjustmentMode)
    }
}
