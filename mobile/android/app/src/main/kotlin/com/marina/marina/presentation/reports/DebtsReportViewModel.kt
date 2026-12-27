package com.marina.marina.presentation.reports

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.repository.EnhancedBookingCalculationService
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * تقرير الديون — 1:1 port of `debts_report_screen.dart`:
 * all debts loaded then filtered **in-memory on paymentDate** against the
 * 14:01/14:00:59 range (bug-compatible with Dart — NOT hotelDayKey based),
 * guest summaries sorted by remaining desc, totals chips.
 */
data class DebtsReportUiState(
    val isLoading: Boolean = false,
    /** فشل آخر جلب — لا يُبتلع؛ أي صفوف سابقة موسومة قديمة ولا تُصدَّر. */
    val error: String? = null,
    val isStale: Boolean = false,
    val range: ReportDateRange = ReportDateRange.defaultHotelDay(),
    val rows: List<Debt> = emptyList(),
    val guestSummaries: List<DebtGuestSummary> = emptyList(),
    val totalDebt: Double = 0.0,
    val totalPaid: Double = 0.0,
    val totalRemaining: Double = 0.0,
    /** سعر الغرفة لكل حجز (totalDueCached / totalNightsCached) — نظير
     *  `_roomPriceMap` في Dart (l.128-136) لعمود سعر الغرفة. */
    val roomPriceByBookingId: Map<Long, Double> = emptyMap()
) {
    /** التصدير فقط من جلب ناجح مطابق للنطاق الحالي. */
    val canExport: Boolean get() = !isLoading && error == null && !isStale
    val settledCount: Int get() = rows.count { it.isSettled }
    val unsettledCount: Int get() = rows.count { !it.isSettled }
}

data class DebtGuestSummary(
    val guestName: String,
    val totalDebt: Double,
    val paid: Double,
    val remaining: Double,
    val count: Int
)

@HiltViewModel
class DebtsReportViewModel @Inject constructor(
    private val debtsRepository: DebtsRepository,
    private val bookingsRepository: BookingsRepository,
    private val enhancedCalculation: EnhancedBookingCalculationService? = null,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(DebtsReportUiState())
    val state: StateFlow<DebtsReportUiState> = _state.asStateFlow()

    init {
        fetch()
        hotelDayClock.followReportRange(
            viewModelScope, { _state.value.range }
        ) { setRange(it) }
    }

    fun setRange(range: ReportDateRange) {
        _state.value = _state.value.copy(range = range)
        fetch()
    }

    fun fetch() {
        // قراءة الجداول الكاملة وتجميع التقرير على Default لا Main
        // (نظير IncomeExpenseReportViewModel)؛ StateFlow آمن عبر الخيوط.
        viewModelScope.launch(Dispatchers.Default) {
            try {
                _state.value = _state.value.copy(
                    isLoading = true,
                    error = null,
                    isStale = _state.value.rows.isNotEmpty()
                )
                val range = _state.value.range
                val all = debtsRepository.getAll().firstOrNull() ?: emptyList()

                // مفتاح اليوم الفندقي لا منتصف الليل: paymentDate تاريخ
                // فقط هو مفتاح يومه الفندقي، والطابع الكامل يُحلّ بحدّ
                // 14:01 — دين صباحي لا يسقط من تقرير يومه.
                fun debtHotelDay(debt: Debt): String? =
                    // مفتاح الإغلاق المخزّن يغلب؛ وبدونه paymentDate:
                    // تاريخ فقط = يومه نفسه، وطابع كامل بحدّ 14:01.
                    HotelTimeEngine.resolvePaymentHotelDayKey(
                        debt.hotelDayClosed, debt.paymentDate
                    )
                val rows = all.filter { debt ->
                    val key = debtHotelDay(debt) ?: return@filter false
                    key >= range.fromHotelDayKey && key <= range.toHotelDayKey
                }.sortedByDescending { debtHotelDay(it) ?: "" }

                // التجميع بهوية الحجز/الهاتف لا الاسم وحده: نزيلان بنفس
                // الاسم لا يندمجان في ملخص واحد.
                val guests = rows.groupBy { debt ->
                    debt.bookingUuidCache?.takeIf { it.isNotBlank() }
                        ?: debt.bookingLocalId?.let { "booking:$it" }
                        ?: debt.guestPhone?.takeIf { it.isNotBlank() }
                        ?: debt.guestName
                }.map { (_, list) ->
                    DebtGuestSummary(
                        guestName = list.first().guestName,
                        totalDebt = list.sumOf { BookingFinancials.wholeAmount(it.totalAmount) },
                        paid = list.sumOf { BookingFinancials.wholeAmount(it.paidAmount) },
                        remaining = list.sumOf { BookingFinancials.wholeAmount(it.remainingAmount) },
                        count = list.size
                    )
                }.sortedByDescending { it.remaining }

                // نظير Dart l.127-136: خريطة سعر الغرفة من كل الحجوزات.
                val roomPrices = (enhancedCalculation
                    ?.withRecomputedBalances(
                        bookingsRepository.getAll().firstOrNull()
                            ?: emptyList()
                    )
                    ?: (bookingsRepository.getAll().firstOrNull()
                        ?: emptyList()))
                    .filter { it.totalNightsCached > 0 }
                    .associate { it.id to BookingFinancials.wholeAverage(it.totalDueCached, it.totalNightsCached) }

                _state.value = _state.value.copy(
                    isLoading = false,
                    error = null,
                    isStale = false,
                    rows = rows,
                    guestSummaries = guests,
                    totalDebt = rows.sumOf { BookingFinancials.wholeAmount(it.totalAmount) },
                    totalPaid = rows.sumOf { BookingFinancials.wholeAmount(it.paidAmount) },
                    totalRemaining = rows.sumOf { BookingFinancials.wholeAmount(it.remainingAmount) },
                    roomPriceByBookingId = roomPrices
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = REPORT_LOAD_ERROR,
                    isStale = _state.value.rows.isNotEmpty()
                )
            }
        }
    }
}
