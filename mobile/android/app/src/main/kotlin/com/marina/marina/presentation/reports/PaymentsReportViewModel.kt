package com.marina.marina.presentation.reports

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.repository.EnhancedBookingCalculationService
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.CountedPaymentPredicate
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.util.CurrencyFormatter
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
 * تقرير دفوعات النزلاء — 1:1 port of `payments_report_screen.dart`:
 * hotel-day range query (excludeVoided + excludePendingBalance), optional
 * room filter, room vs other totals, per-booking totalDue/remaining sums,
 * 4-tile summary + rows + PDF export.
 */
data class PaymentReportRow(
    val payment: Payment,
    val booking: Booking?,
    val roomNumber: String,
    val payerName: String,
    val bookingCode: String?
)

data class PaymentsReportUiState(
    val isLoading: Boolean = false,
    /** فشل آخر جلب — لا يُبتلع؛ أي صفوف سابقة موسومة قديمة ولا تُصدَّر. */
    val error: String? = null,
    val isStale: Boolean = false,
    val range: ReportDateRange = ReportDateRange.defaultHotelDay(),
    val rooms: List<String> = emptyList(),
    val selectedRoom: String? = null,
    val rows: List<PaymentReportRow> = emptyList(),
    val totalRoomPaid: Double = 0.0,
    val totalOtherPaid: Double = 0.0,
    val totalDue: Double = 0.0,
    /** متبقي من عليهم فقط — لا يقاصّ فائض نزيل بمتبقي آخر. */
    val totalRemaining: Double = 0.0,
    /** فائض/رصيد دائن لمن دفعوا زيادة، إجمالي مستقل. */
    val totalSurplus: Double = 0.0,
    /** دفعات بلا حجز قابل للحل — سجل الاستثناء (نظير banner Dart l.442-491). */
    val unattributedCount: Int = 0,
    val unattributedTotal: Double = 0.0
) {
    /** التصدير فقط من جلب ناجح مطابق للنطاق الحالي. */
    val canExport: Boolean get() = !isLoading && error == null && !isStale
    val totalAll: Double get() = totalRoomPaid + totalOtherPaid

    val isRoomPayment: (Payment) -> Boolean = { p ->
        val rt = p.revenueType.trim().lowercase()
        rt.isEmpty() || rt == "room" || rt == "غرفة" || rt == "إقامة"
    }
}

@HiltViewModel
class PaymentsReportViewModel @Inject constructor(
    private val paymentsRepository: PaymentsRepository,
    private val bookingsRepository: BookingsRepository,
    private val roomsRepository: RoomsRepository,
    private val enhancedCalculation: EnhancedBookingCalculationService? = null,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(PaymentsReportUiState())
    val state: StateFlow<PaymentsReportUiState> = _state.asStateFlow()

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

    fun setRoom(room: String?) {
        _state.value = _state.value.copy(selectedRoom = room)
        fetch()
    }

    fun fetch() {
        val current = _state.value
        // قراءة الجداول الكاملة وتجميع التقرير على Default لا Main.
        viewModelScope.launch(Dispatchers.Default) {
            try {
                _state.value = current.copy(
                    isLoading = true,
                    error = null,
                    isStale = current.rows.isNotEmpty()
                )
                val range = _state.value.range
                val payments = paymentsRepository.listFilteredByHotelDay(
                    fromHotelDay = range.fromHotelDayKey,
                    toHotelDay = range.toHotelDayKey,
                    roomNumber = _state.value.selectedRoom,
                    excludeVoided = true,
                    excludePendingBalance = true
                )
                val bookings = bookingsRepository.getAll().firstOrNull() ?: emptyList()
                // مسند محسوب موحّد فوق فلتر DAO: ملغاة بعلامة
                // voided_at/void_reason ورد مغادرة حجز نشط لا تظهر
                // في الصفوف ولا الإجماليات ولا سجل الاستثناء.
                val countedPredicate = CountedPaymentPredicate(bookings)
                val countedPayments = payments.filter { countedPredicate(it) }
                // نظير Dart l.85-99: القائمة المنسدلة من جدول الغرف مرتبة.
                val rooms = (roomsRepository.getAllOnce().map { it.roomNumber }
                    .filter { it.isNotBlank() }.distinct() + bookings.map { it.roomNumber }
                    .filter { it.isNotBlank() }).distinct().sorted()

                // خريطة الحل المزدوج — نظير Dart l.182-216 و l.241-248:
                // localId أولاً، وإلا bookingUuidCache بصيغتيه (مع شرطات /
                // مضغوط) — دفعة عبر جهاز آخر تحمل UUID فقط تُنسب لحجزها.
                val bookingByLocalId = bookings.associateBy { it.id }
                val byDashed = bookings.filter { it.localUuid.isNotBlank() }
                    .associateBy { it.localUuid.trim().lowercase() }
                val byCompact = bookings.filter { it.localUuid.isNotBlank() }
                    .associateBy { it.localUuid.trim().replace("-", "").lowercase() }
                fun resolveBooking(p: Payment): Booking? {
                    p.bookingLocalId?.let { bookingByLocalId[it]?.let { b -> return b } }
                    val uuid = p.bookingUuidCache?.trim()?.takeIf { it.isNotEmpty() }
                        ?: return null
                    return byDashed[uuid.lowercase()]
                        ?: byCompact[uuid.replace("-", "").lowercase()]
                }

                var unattributedCount = 0
                var unattributedTotal = 0.0
                val rows = countedPayments.mapNotNull { p ->
                    val booking = resolveBooking(p)
                    // دفعة بمفتاح فندقي مخزّن صالح لا تسقط من التقرير
                    // لتعذر تحليل تاريخ تسجيلها؛ تسقط فقط بلا يوم محسوم.
                    if (HotelTimeEngine.resolvePaymentHotelDayKey(
                            p.hotelDayKey, p.paymentDate
                        ) == null
                    ) return@mapNotNull null
                    if (booking == null) {
                        // سجل الاستثناء: دفعة بلا حجز قابل للحل (Dart l.442-457).
                        unattributedCount++
                        unattributedTotal += CurrencyFormatter.truncate(p.amount)
                    }
                    PaymentReportRow(
                        payment = p,
                        booking = booking,
                        roomNumber = booking?.roomNumber ?: p.roomNumber ?: "غير محدد",
                        payerName = booking?.guestName ?: p.revenueType,
                        bookingCode = booking?.id?.let { it.toString().padStart(6, '0') }
                    )
                }

                var totalRoomPaid = 0.0
                var totalOtherPaid = 0.0
                val bookingsWithPayments = mutableSetOf<Long>()
                rows.forEach { row ->
                    val rt = row.payment.revenueType.trim().lowercase()
                    val isRoom = rt.isEmpty() || rt == "room" || rt == "غرفة" || rt == "إقامة"
                    // ريالات كاملة فقط.
                    val wholeAmount = CurrencyFormatter.truncate(row.payment.amount)
                    if (isRoom) totalRoomPaid += wholeAmount else totalOtherPaid += wholeAmount
                    row.booking?.let { bookingsWithPayments.add(it.id) }
                }
                // مستحق/متبقٍ/فائض معاد حسابها لا كاش: أفق منقضٍ واحد.
                val reportBookings = enhancedCalculation
                    ?.withRecomputedBalances(
                        bookings.filter { it.id in bookingsWithPayments }
                    )
                    ?: bookings.filter { it.id in bookingsWithPayments }
                val totalDue = reportBookings.sumOf { CurrencyFormatter.truncate(it.totalDueCached) }
                val (totalRemaining, totalSurplus) = paymentsReportBalanceTotals(reportBookings)

                _state.value = _state.value.copy(
                    isLoading = false,
                    error = null,
                    isStale = false,
                    rooms = rooms,
                    rows = rows,
                    totalRoomPaid = totalRoomPaid,
                    totalOtherPaid = totalOtherPaid,
                    totalDue = totalDue,
                    totalRemaining = totalRemaining,
                    totalSurplus = totalSurplus,
                    unattributedCount = unattributedCount,
                    unattributedTotal = unattributedTotal
                )
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = REPORT_LOAD_ERROR,
                    isStale = _state.value.rows.isNotEmpty()
                )
            }
        }
    }
}

/**
 * إجماليا رصيد تقرير المدفوعات منفصلين بريالات كاملة: المتبقي مجموع
 * الأرصدة الموجبة فقط، والفائض مجموع مقادير الأرصدة السالبة — فائض
 * نزيل (مثلاً ‎-20,000) لا يقاصّ متبقي آخر (30,000) إلى 10,000.
 */
internal fun paymentsReportBalanceTotals(bookings: Collection<Booking>): Pair<Double, Double> {
    var remaining = 0.0
    var surplus = 0.0
    for (booking in bookings) {
        val balance = CurrencyFormatter.truncate(booking.remainingBalanceCached)
        if (balance > 0) remaining += balance else surplus += -balance
    }
    return remaining to surplus
}
