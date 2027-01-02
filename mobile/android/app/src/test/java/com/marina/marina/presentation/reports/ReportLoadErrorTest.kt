package com.marina.marina.presentation.reports

import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.util.HotelTimeEngine
import java.lang.reflect.Proxy
import java.util.Calendar
import java.util.TimeZone
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * بند 5: خطأ تقرير لا يُبتلع — حالة خطأ صريحة، صفوف سابقة موسومة قديمة،
 * وتصدير معطّل حتى تنجح إعادة المحاولة (لا PDF من نطاق سابق).
 */
@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class ReportLoadErrorTest {

    @Before
    fun setUp() {
        Dispatchers.setMain(UnconfinedTestDispatcher())
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    @Test
    fun exportOnlyFromSuccessfulCurrentFetch() {
        assertTrue(DebtsReportUiState().canExport)
        assertFalse(DebtsReportUiState(isLoading = true).canExport)
        assertFalse(DebtsReportUiState(error = REPORT_LOAD_ERROR, isStale = true).canExport)
        assertFalse(PaymentsReportUiState(error = REPORT_LOAD_ERROR).canExport)
        assertFalse(ExpensesReportUiState(isStale = true).canExport)
        assertFalse(IncomeExpenseReportUiState(error = REPORT_LOAD_ERROR, isStale = true).canExport)
        assertFalse(InventoryReportUiState(error = REPORT_LOAD_ERROR).canExport)
        assertFalse(SalaryReportUiState(isStale = true).canExport)
        assertFalse(GuestDetailUiState(isLoading = false, error = REPORT_LOAD_ERROR).canExport)
        assertTrue(GuestDetailUiState(isLoading = false).canExport)
    }

    @Test
    fun failedRefetchKeepsRowsMarkedStaleAndRetryClearsError() = runBlocking {
        // fetch() يعمل على Dispatchers.Default (تجميع الجدول الكامل خارج
        // Main) فالنتائج غير متزامنة: ننتظر الحالة المستقرة بدل افتراض
        // اكتمالها فور عودة fetch كما كان مع Main غير المحصور.
        var fail = false
        val debt = Debt(
            id = 1,
            guestName = "نزيل",
            totalAmount = 10_000.0,
            remainingAmount = 10_000.0,
            paymentDate = "2026-01-15"
        )
        val debtsRepository = proxy<DebtsRepository> { method ->
            when (method) {
                "getAll" -> (if (fail) {
                    flow<List<Debt>> { throw IllegalStateException("db down") }
                } else {
                    flowOf(listOf(debt))
                })
                else -> null
            }
        }
        val bookingsRepository = proxy<BookingsRepository> { method ->
            if (method == "getAll") flowOf(emptyList<Any>()) else null
        }
        val viewModel = DebtsReportViewModel(debtsRepository, bookingsRepository)

        // نطاق ثابت حول 2026-01-15 بتوقيت الفندق — لا اعتماد على ساعة التشغيل.
        val fixed = Calendar.getInstance(TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID))
            .apply {
                set(2026, Calendar.JANUARY, 15, 15, 0, 0)
                set(Calendar.MILLISECOND, 0)
            }.timeInMillis
        viewModel.setRange(
            ReportDateRange(HotelTimeEngine.hotelDayStart(fixed), HotelTimeEngine.hotelDayEnd(fixed) - 1)
        )
        val loaded = withTimeout(15_000) {
            viewModel.state.first { !it.isLoading && it.rows.size == 1 }
        }
        assertEquals(1, loaded.rows.size)
        assertNull(loaded.error)
        assertTrue(loaded.canExport)

        fail = true
        viewModel.fetch()
        val failed = withTimeout(15_000) {
            viewModel.state.first { !it.isLoading && it.error != null }
        }
        assertEquals(REPORT_LOAD_ERROR, failed.error)
        assertTrue(failed.isStale)
        assertFalse(failed.canExport)
        // الصفوف باقية للعرض موسومة قديمة — لا تُصدَّر ولا تختفي بصمت.
        assertEquals(1, failed.rows.size)
        assertFalse(failed.isLoading)

        fail = false
        viewModel.fetch()
        val recovered = withTimeout(15_000) {
            viewModel.state.first { !it.isLoading && it.error == null && !it.isStale }
        }
        assertNull(recovered.error)
        assertFalse(recovered.isStale)
        assertTrue(recovered.canExport)
        assertEquals(1, recovered.rows.size)
    }

    @Test
    fun supersededFetchDoesNotOverwriteNewerRangeRows() = runBlocking {
        // سباق "من كتب آخراً": جلب init يعمل بنطاق اليوم الافتراضي (لا يشمل
        // 2026-01-15 فصفوفه فارغة). نعلّقه داخل المستودع حتى ينتهي جلب
        // setRange، ثم نطلقه. إن كتب نتيجته الفارغة فوق صفوف النطاق الأحدث
        // فلن يتحقق شرط الصفوف أبداً — وهو ما أفشل التشغيل #347 بمهلة 15 ثانية.
        val initFetchSuspended = CompletableDeferred<Unit>()
        val releaseInitFetch = CompletableDeferred<Unit>()
        val getAllCalls = AtomicInteger()
        val debt = Debt(
            id = 1,
            guestName = "نزيل",
            totalAmount = 10_000.0,
            remainingAmount = 10_000.0,
            paymentDate = "2026-01-15"
        )
        val debtsRepository = proxy<DebtsRepository> { method ->
            when (method) {
                "getAll" -> if (getAllCalls.incrementAndGet() == 1) {
                    flow<List<Debt>> {
                        initFetchSuspended.complete(Unit)
                        releaseInitFetch.await()
                        emit(emptyList())
                    }
                } else {
                    flowOf(listOf(debt))
                }
                else -> null
            }
        }
        val bookingsRepository = proxy<BookingsRepository> { method ->
            if (method == "getAll") flowOf(emptyList<Any>()) else null
        }
        val viewModel = DebtsReportViewModel(debtsRepository, bookingsRepository)

        // الجلب الأول معلّق بعد قراءة النطاق الافتراضي.
        initFetchSuspended.await()
        val fixed = Calendar.getInstance(TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID))
            .apply {
                set(2026, Calendar.JANUARY, 15, 15, 0, 0)
                set(Calendar.MILLISECOND, 0)
            }.timeInMillis
        viewModel.setRange(
            ReportDateRange(HotelTimeEngine.hotelDayStart(fixed), HotelTimeEngine.hotelDayEnd(fixed) - 1)
        )
        withTimeout(15_000) {
            viewModel.state.first { !it.isLoading && it.rows.size == 1 }
        }

        releaseInitFetch.complete(Unit)
        // الجلب السابق يجب ألا يغيّر الحالة، فلا حدث ننتظره: نمنحه فرصة
        // الكتابة ثم نتأكد أن صفوف النطاق الأحدث باقية.
        delay(500)

        assertEquals(1, viewModel.state.value.rows.size)
        assertFalse(viewModel.state.value.isLoading)
    }

    /** واجهة مستودع بلا تنفيذ كامل: فقط الطرق التي يستدعيها الـViewModel. */
    private inline fun <reified T> proxy(crossinline handler: (String) -> Any?): T {
        val instance = Proxy.newProxyInstance(
            T::class.java.classLoader,
            arrayOf(T::class.java)
        ) { _, method, _ ->
            when (method.name) {
                "toString" -> "fake-${T::class.java.simpleName}"
                "hashCode" -> 0
                "equals" -> false
                else -> handler(method.name)
            }
        }
        @Suppress("UNCHECKED_CAST")
        return instance as T
    }
}
