package com.marina.marina.data.local

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.DebtEntity
import com.marina.marina.data.local.entity.EmployeeEntity
import com.marina.marina.data.local.entity.ExpenseEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.local.entity.SalaryWithdrawalEntity
import com.marina.marina.data.search.GlobalSearchQuery
import com.marina.marina.data.search.GlobalSearchService
import com.marina.marina.data.search.SearchEntityKind
import com.marina.marina.di.DatabaseModule
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * مطابقة أرقام الاستعلامات المقيدة (تدقيق 2026-12-20 بنود 7/16):
 * كل استعلام DAO جديد يقارَن بالفلترة الذاكرية القديمة حرفياً على
 * نفس الصفوف المزروعة — بما فيها المفاتيح الفارغة/المبطّنة والتواريخ
 * الإرثية قبل حدّ 14:01 والمحذوف والملغي والمعلّق.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class BoundedQueriesParityTest {

    private lateinit var db: AppDatabase

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private fun payment(
        uuid: String,
        amount: Double,
        paymentDate: String,
        hotelDayKey: String? = null,
        isVoided: Boolean = false,
        isPendingBalance: Boolean = false,
        deletedAt: Long? = null,
        roomNumber: String? = "101"
    ) = PaymentEntity(
        amount = amount,
        paymentDate = paymentDate,
        paymentMethod = "cash",
        revenueType = "room",
        roomNumber = roomNumber,
        hotelDayKey = hotelDayKey,
        isVoided = isVoided,
        isPendingBalance = isPendingBalance,
        localUuid = uuid,
        deletedAt = deletedAt
    )

    @Test
    fun financePaymentCandidatesMatchLegacyFullTableFilter() = runBlocking {
        val today = "2026-12-20"
        val rows = listOf(
            payment("p-key", 10_000.0, "2026-12-20T15:00:00", hotelDayKey = today),
            payment("p-key-spaces", 20_000.0, "2026-12-19T15:00:00", hotelDayKey = " $today "),
            payment("p-legacy-afternoon", 30_000.0, "2026-12-20T15:00:00"),
            // صباح اليوم التالي قبل 14:01 = يوم فندقي سابق (اليوم).
            payment("p-legacy-next-morning", 40_000.0, "2026-12-21T10:00:00"),
            payment("p-legacy-date-only", 50_000.0, today),
            payment("p-other-day", 60_000.0, "2026-12-19T15:00:00", hotelDayKey = "2026-12-19"),
            payment("p-legacy-old", 70_000.0, "2026-12-18T15:00:00"),
            payment("p-voided", 80_000.0, "2026-12-20T15:00:00", hotelDayKey = today, isVoided = true),
            payment("p-pending", 90_000.0, "2026-12-20T15:00:00", hotelDayKey = today, isPendingBalance = true),
            payment("p-deleted", 100_000.0, "2026-12-20T15:00:00", hotelDayKey = today, deletedAt = 1L)
        )
        rows.forEach { db.paymentsDao().insert(it) }

        // الفلترة القديمة على الجدول كاملاً (getAll يستبعد المحذوف/الملغي).
        val legacy = rows.filter { it.deletedAt == null && !it.isVoided }
            .filter {
                !it.isPendingBalance &&
                    HotelTimeEngine.resolvePaymentHotelDayKey(it.hotelDayKey, it.paymentDate) == today
            }
        val bounded = db.paymentsDao().watchByHotelDayCandidates(today).first()
            .filter {
                !it.isPendingBalance &&
                    HotelTimeEngine.resolvePaymentHotelDayKey(it.hotelDayKey, it.paymentDate) == today
            }

        assertEquals(legacy.map { it.localUuid }.toSet(), bounded.map { it.localUuid }.toSet())
        assertEquals(legacy.sumOf { it.amount }, bounded.sumOf { it.amount }, 0.0)
        assertEquals(150_000.0, bounded.sumOf { it.amount }, 0.0)
    }

    @Test
    fun financeExpenseCandidatesResolveHotelDayNotCalendarPrefix() = runBlocking {
        // اليوم الفندقي 2026-12-20 = [20 ديسمبر 14:01، 21 ديسمبر 14:01):
        // مصروف 09:00 صباح 20 بلا مفتاح ليوم 19، وصباح 21 ليوم 20،
        // والمفتاح المخزّن (حتى مبطّناً) يغلب وقت التسجيل.
        val today = "2026-12-20"
        fun expense(uuid: String, amount: Double, date: String, key: String?, deletedAt: Long? = null) =
            ExpenseEntity(
                expenseType = "تشغيل",
                description = uuid,
                amount = amount,
                date = date,
                hotelDayKey = key,
                localUuid = uuid,
                deletedAt = deletedAt
            )
        val rows = listOf(
            expense("e-key", 1_000.0, "2026-12-20T15:00:00", today),
            expense("e-morning-same-calendar", 2_000.0, "2026-12-20T09:00:00", null),
            expense("e-blank-morning", 4_000.0, "2026-12-20T09:00:00", ""),
            expense("e-next-morning", 8_000.0, "2026-12-21T09:00:00", " "),
            expense("e-padded-key", 16_000.0, "2026-12-20T09:00:00", " $today "),
            expense("e-date-only", 32_000.0, today, null),
            expense("e-other", 64_000.0, "2026-12-19T09:00:00", "2026-12-19"),
            expense("e-deleted", 128_000.0, "2026-12-20T15:00:00", today, deletedAt = 1L)
        )
        rows.forEach { db.expensesDao().insert(it) }

        val bounded = db.expensesDao().watchByHotelDayCandidates(today).first()
            .filter {
                HotelTimeEngine.resolvePaymentHotelDayKey(it.hotelDayKey, it.date) == today
            }

        assertEquals(
            setOf("e-key", "e-next-morning", "e-padded-key", "e-date-only"),
            bounded.map { it.localUuid }.toSet()
        )
        assertEquals(57_000.0, bounded.sumOf { it.amount }, 0.0)
        assertEquals(
            listOf("تشغيل"),
            db.expensesDao().listDistinctExpenseTypes()
        )
    }

    @Test
    fun activeBookingCandidatesMatchStatusUtilsFilter() = runBlocking {
        fun booking(uuid: String, room: String, status: String, deletedAt: Long? = null) =
            BookingEntity(
                roomNumber = room,
                guestName = "نزيل $uuid",
                guestPhone = "",
                guestNationality = "يمني",
                checkinDate = "2026-12-20",
                status = status,
                localUuid = uuid,
                deletedAt = deletedAt
            )
        val rows = listOf(
            booking("b-active", "101", "نشط"),
            booking("b-padded", "102", " Active "),
            booking("b-provisional", "103", "مؤقت"),
            booking("b-completed", "104", "مكتمل"),
            booking("b-vacant", "105", "شاغرة"),
            booking("b-deleted", "106", "نشط", deletedAt = 1L)
        )
        rows.forEach { db.bookingsDao().insert(it) }

        val legacy = rows.filter { it.deletedAt == null && StatusUtils.isBookingActive(it.status) }
        val bounded = db.bookingsDao().watchActiveCandidates().first()
            .filter { StatusUtils.isBookingActive(it.status) }

        assertEquals(legacy.map { it.localUuid }.toSet(), bounded.map { it.localUuid }.toSet())
        assertEquals(listOf("101", "102", "103", "104", "105"), db.bookingsDao().listDistinctRoomNumbers())
    }

    @Test
    fun reportDaoAggregatesMatchLegacyFilters() = runBlocking {
        fun debt(uuid: String, remaining: Double, settled: Int, paymentDate: String, deletedAt: Long? = null) =
            DebtEntity(
                guestName = "مدين $uuid",
                checkinDate = "2026-12-18",
                checkoutDate = "2026-12-20",
                totalAmount = remaining,
                paidAmount = 0.0,
                remainingAmount = remaining,
                paymentDate = paymentDate,
                isSettled = settled,
                localUuid = uuid,
                deletedAt = deletedAt
            )
        listOf(
            debt("d-open", 5_000.0, 0, "2026-12-20"),
            // isSettled في النطاق = is_settled == 1، فـ 2 غير مسدد.
            debt("d-weird", 7_000.0, 2, "2026-12-21T10:00:00"),
            debt("d-settled", 11_000.0, 1, "2026-12-20"),
            debt("d-deleted", 13_000.0, 0, "2026-12-20", deletedAt = 1L),
            debt("d-old", 17_000.0, 0, "2026-11-01")
        ).forEach { db.debtsDao().insert(it) }

        val summary = db.debtsDao().watchUnsettledSummary().first()
        assertEquals(3, summary.debtCount)
        assertEquals(29_000.0, summary.totalRemaining, 0.0)

        val cushion = db.debtsDao()
            .listByPaymentDateCushion("2026-12-20", "2026-12-20")
            .map { it.localUuid }.toSet()
        assertEquals(setOf("d-open", "d-weird", "d-settled"), cushion)

        listOf(
            RoomEntity(roomNumber = "101", type = "مفردة", price = 10_000.0, status = "محجوزة", localUuid = "r1"),
            RoomEntity(roomNumber = "102", type = "مفردة", price = 10_000.0, status = "مكتملة", localUuid = "r2"),
            RoomEntity(roomNumber = "103", type = "مفردة", price = 10_000.0, status = "شاغرة", localUuid = "r3"),
            RoomEntity(
                roomNumber = "104", type = "مفردة", price = 10_000.0,
                status = "محجوزة", localUuid = "r4", deletedAt = 1L
            )
        ).forEach { db.roomsDao().insert(it) }
        val occupancy = db.roomsDao().watchOccupancyCounts().first()
        assertEquals(3, occupancy.totalRooms)
        assertEquals(1, occupancy.busyRooms)
    }

    @Test
    fun withdrawalRangeAndEmployeeLinksAreBounded() = runBlocking {
        val employeeId = db.employeesDao().insert(
            EmployeeEntity(
                name = "سالم الموظف",
                basicSalary = 100_000.0,
                status = "نشط",
                localUuid = "emp-1"
            )
        )
        val inRange = HotelTimeEngine.atHotelTime(2026, 12, 20, 15, 0)
        listOf(
            SalaryWithdrawalEntity(
                employeeId = employeeId, amount = 3_000.0, withdrawDate = inRange,
                hotelDayKey = "2026-12-20", localUuid = "w-key"
            ),
            SalaryWithdrawalEntity(
                employeeId = employeeId, amount = 5_000.0, withdrawDate = inRange,
                hotelDayKey = null, localUuid = "w-legacy"
            ),
            SalaryWithdrawalEntity(
                employeeId = employeeId, amount = 9_000.0, withdrawDate = inRange,
                hotelDayKey = "2026-12-19", localUuid = "w-other"
            )
        ).forEach { db.salaryWithdrawalsDao().insert(it) }

        val rows = db.salaryWithdrawalsDao().listByHotelDayRange(
            fromHotelDay = "2026-12-20",
            toHotelDay = "2026-12-20",
            fromMillis = HotelTimeEngine.atHotelTime(2026, 12, 19, 14, 1),
            toMillisExclusive = HotelTimeEngine.atHotelTime(2026, 12, 21, 14, 1)
        )
        assertEquals(setOf("w-key", "w-legacy"), rows.map { it.localUuid }.toSet())
        assertEquals(
            listOf("سالم الموظف"),
            db.employeesDao().listEmployeeLinks().map { it.name }
        )
    }

    @Test
    fun globalSearchPagesKeepTotalsTop15AndArabicVariants() = runBlocking {
        // 20 حجزاً مطابقاً: العرض 15 والإجمالي 20 بترتيب تاريخ الدخول تنازلياً.
        for (i in 1..20) {
            db.bookingsDao().insert(
                BookingEntity(
                    roomNumber = "1%02d".format(i),
                    guestName = "نزيل رقم $i",
                    guestPhone = "",
                    guestNationality = "يمني",
                    checkinDate = "2026-12-%02d".format(i),
                    status = "نشط",
                    localUuid = "search-booking-$i"
                )
            )
        }
        db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "201",
                guestName = "أحمد الحداد",
                guestPhone = "",
                guestNationality = "يمني",
                checkinDate = "2026-12-20",
                status = "نشط",
                localUuid = "search-ahmad"
            )
        )
        db.bookingsDao().insert(
            BookingEntity(
                roomNumber = "202",
                guestName = "أحمد محذوف",
                guestPhone = "",
                guestNationality = "يمني",
                checkinDate = "2026-12-20",
                status = "نشط",
                localUuid = "search-deleted",
                deletedAt = 1L
            )
        )
        db.paymentsDao().insert(
            payment("search-payment", 40_000.0, "2026-12-20T15:00:00", hotelDayKey = "2026-12-20")
        )

        val service = GlobalSearchService(
            bookingsDao = db.bookingsDao(),
            guestInfosDao = db.guestInfosDao(),
            paymentsDao = db.paymentsDao(),
            expensesDao = db.expensesDao(),
            salaryWithdrawalsDao = db.salaryWithdrawalsDao(),
            debtsDao = db.debtsDao(),
            employeesDao = db.employeesDao(),
            roomsDao = db.roomsDao(),
            inventoryDao = db.inventoryDao(),
            blacklistDao = db.blacklistEntriesDao()
        )

        val guests = service.search(
            GlobalSearchQuery(text = "نزيل", kinds = setOf(SearchEntityKind.BOOKING))
        )
        assertEquals(20, guests.totals[SearchEntityKind.BOOKING])
        assertEquals(15, guests.hits[SearchEntityKind.BOOKING]?.size)
        assertEquals("نزيل رقم 20", guests.hits[SearchEntityKind.BOOKING]?.first()?.title)

        // همزة مختلفة: «احمد» تجد «أحمد»، والمحذوف لا يظهر افتراضياً.
        val ahmad = service.search(
            GlobalSearchQuery(text = "احمد", kinds = setOf(SearchEntityKind.BOOKING))
        )
        assertEquals(1, ahmad.totals[SearchEntityKind.BOOKING])
        val ahmadWithDeleted = service.search(
            GlobalSearchQuery(
                text = "احمد",
                includeDeleted = true,
                kinds = setOf(SearchEntityKind.BOOKING)
            )
        )
        assertEquals(2, ahmadWithDeleted.totals[SearchEntityKind.BOOKING])

        val byAmount = service.search(
            GlobalSearchQuery(text = "40000", kinds = setOf(SearchEntityKind.PAYMENT))
        )
        assertEquals(1, byAmount.totals[SearchEntityKind.PAYMENT])
        assertEquals(40_000.0, byAmount.hits[SearchEntityKind.PAYMENT]?.first()?.amount ?: 0.0, 0.0)
    }
}
