package com.marina.marina.presentation.reports

import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * تقرير مدفوعات النزلاء التفصيلي — port of `guest_payments_detail_report_screen.dart`:
 * live booking list with search / status filter (partial/unpaid/overpaid) /
 * sort (room/remaining/name), coverage-based auto-checkout estimate per
 * booking, summary bar and WhatsApp per-guest statement.
 */
data class GuestDetailRow(
    val booking: Booking,
    val nightlyRate: Double,
    val actualDays: Int,
    val paidNights: Int,
    val autoCheckoutMillis: Long?,
    val isAutoExtended: Boolean,
    val paidPercent: Double,
    /** نظير `isAutoOverdue && autoOverdueDays` في Dart (l.1044-1049). */
    val autoOverdueDays: Int = 0,
    /** نظير `nightsUntilPlanned`: ليالٍ متبقية حتى المغادرة المخططة. */
    val nightsUntilPlanned: Int = 0,
    /** تكلفة التمديد = الأيام الإضافية × سعر الليلة (نظير l.1171-1196). */
    val overdueCost: Double = 0.0,
    /** إجماليات موحدة من BookingFinancials بالتعديلات — الشاشة وPDF
     * والكشف منها لا من كاش الحجز. */
    val totalDue: Double = 0.0,
    val totalPaid: Double = 0.0,
    val remaining: Double = 0.0
)

data class GuestDetailUiState(
    val isLoading: Boolean = true,
    /** فشل آخر جلب — لا يُبتلع؛ أي صفوف سابقة موسومة قديمة ولا تُصدَّر. */
    val error: String? = null,
    val isStale: Boolean = false,
    val rows: List<GuestDetailRow> = emptyList(),
    val searchQuery: String = "",
    val filterStatus: String = "all", // all | partial | unpaid | overpaid
    val sortBy: String = "room", // room | remaining | name
    val showOnlyActive: Boolean = true,
    val totalDue: Double = 0.0,
    val totalPaid: Double = 0.0,
    val totalRemaining: Double = 0.0,
    val totalSurplus: Double = 0.0
) {
    /** التصدير فقط من جلب ناجح مطابق للنطاق الحالي. */
    val canExport: Boolean get() = !isLoading && error == null && !isStale
}

@HiltViewModel
class GuestDetailReportViewModel @Inject constructor(
    private val bookingsRepository: BookingsRepository,
    private val paymentsRepository: PaymentsRepository,
    private val roomsRepository: RoomsRepository,
    private val enhancedCalculation: com.marina.marina.data.repository.EnhancedBookingCalculationService,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(GuestDetailUiState())
    val state: StateFlow<GuestDetailUiState> = _state.asStateFlow()

    init {
        viewModelScope.launch {
            try {
                // عبور 14:01 يعيد بناء الصفوف (أيام فعلية/تأخر)
                // حتى بلا تغيير في الحجوزات نفسها.
                val dayFlow = hotelDayClock?.hotelDayKey
                    ?: kotlinx.coroutines.flow.flowOf(
                        HotelTimeEngine.currentHotelDayKey()
                    )
                kotlinx.coroutines.flow.combine(
                    bookingsRepository.getAll(), dayFlow
                ) { bookings, _ -> bookings }
                    .flowOn(Dispatchers.Default)
                    .collect { bookings -> rebuild(bookings) }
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

    /** إعادة محاولة صريحة بعد فشل — لا تصدير من بيانات قديمة قبل نجاحها. */
    fun retry() {
        _state.value = _state.value.copy(
            isLoading = true,
            error = null,
            isStale = _state.value.rows.isNotEmpty()
        )
        viewModelScope.launch {
            rebuild(bookingsRepository.getAll().firstOrNull() ?: emptyList())
        }
    }

    private suspend fun rebuild(bookings: List<Booking>) {
        try {
            val payments = paymentsRepository.getAllIncludingVoidedOnce()
            val current = _state.value
            // تجميع صفوف كل الحجوزات × مدفوعاتها على Default لا Main؛
            // نشر الحالة بعدها يبقى في سياق المستدعي.
            val rows = withContext(Dispatchers.Default) {
                bookings.filter { !current.showOnlyActive || StatusUtils.isBookingActive(it.status) }
                .map { booking ->
                    val bookingPayments = payments.filter {
                        (it.bookingLocalId == booking.id) ||
                            (it.bookingUuidCache?.trim()?.takeIf { u -> u.isNotEmpty() }
                                ?.let { u -> u.equals(booking.localUuid, true) ||
                                    u.replace("-", "").equals(booking.localUuid.replace("-", ""), true) }
                                == true)
                    }
                    val roomRate = roomsRepository.getByNumber(booking.roomNumber)?.price ?: 0.0
                    // ليالٍ وتعديلات موحدة الجلب: التقرير لا يتجاهل
                    // زيادة/تخفيض إدارة الضيوف ولا دفتر الليالي.
                    val (bookingNights, bookingAdjustments) = try {
                        enhancedCalculation.settlementInputs(booking)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        Log.w("GuestDetailReport", "فشل جلب ليالي/تعديلات الحجز ${booking.id}", e)
                        emptyList<com.marina.marina.domain.model.BookingNight>() to
                            emptyList<com.marina.marina.domain.model.BookingPriceAdjustment>()
                    }
                    val summary = BookingFinancials.calculate(
                        booking, roomRate, bookingPayments,
                        nights = bookingNights, adjustments = bookingAdjustments
                    )
                    val balance = BookingFinancials.stayBalance(
                        booking, roomRate, summary.paidAmount,
                        nights = bookingNights, adjustments = bookingAdjustments
                    )
                    // التكلفة المستهلكة هي مستحق الأفق المنقضي
                    // الموحد نفسه، لا جمع finalRate المقصوص عند صفر
                    // الذي يخفي فائض خصم قائماً.
                    @Suppress("UNUSED_VARIABLE")
                    val consumedCost = summary.totalAmount
                    // نظير `_buildDaysSection` (Dart l.1044-1053): إما ليالٍ
                    // إضافية (تجاوز المغادرة المخططة مع دفعات) أو ليالٍ متبقية.
                    val now = System.currentTimeMillis()
                    val planned = balance.autoCheckoutMillis
                    val isAutoOverdue = planned != null && now > planned && summary.paidAmount > 0
                    val autoOverdueDays = if (isAutoOverdue && planned != null) {
                        HotelTimeEngine.nightsWithCutoff(planned, now)
                    } else 0
                    val nightsUntilPlanned = if (!isAutoOverdue && planned != null && planned > now) {
                        HotelTimeEngine.nightsWithCutoff(now, planned)
                    } else 0
                    val effectiveNightly = if (roomRate > 0) {
                        BookingFinancials.wholeAmount(roomRate)
                    } else {
                        BookingFinancials.wholeAverage(
                            summary.totalAmount, summary.nightsCount
                        )
                    }
                    GuestDetailRow(
                        booking = booking,
                        nightlyRate = effectiveNightly,
                        actualDays = summary.nightsCount,
                        paidNights = balance.totalPaidNights,
                        autoCheckoutMillis = balance.autoCheckoutMillis,
                        isAutoExtended = balance.isAutoExtended,
                        paidPercent = summary.paidPercentage,
                        autoOverdueDays = autoOverdueDays,
                        nightsUntilPlanned = nightsUntilPlanned,
                        overdueCost = BookingFinancials.wholeAmount(autoOverdueDays * effectiveNightly),
                        totalDue = summary.totalAmount,
                        totalPaid = summary.paidAmount,
                        remaining = summary.remainingAmount
                    )
                }
            }
            _state.value = current.copy(
                isLoading = false,
                error = null,
                isStale = false,
                rows = rows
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

    fun setSearch(query: String) { _state.value = _state.value.copy(searchQuery = CurrencyFormatter.normalizeDigits(query)) }
    fun setFilterStatus(status: String) { _state.value = _state.value.copy(filterStatus = status) }
    fun setSortBy(sort: String) { _state.value = _state.value.copy(sortBy = sort) }
    fun setShowOnlyActive(active: Boolean) {
        _state.value = _state.value.copy(showOnlyActive = active)
        viewModelScope.launch { rebuild(bookingsRepository.getAll().firstOrNull() ?: emptyList()) }
    }

    /** Applies search/status/sort (Dart _filterAndSort l.268-303). */
    fun filteredRows(): List<GuestDetailRow> {
        val state = _state.value
        var list = state.rows
        val q = state.searchQuery.trim().lowercase()
        if (q.isNotBlank()) {
            list = list.filter {
                it.booking.guestName.lowercase().contains(q) ||
                    it.booking.roomNumber.lowercase().contains(q) ||
                    it.booking.guestPhone.lowercase().contains(q)
            }
        }
        list = when (state.filterStatus) {
            "partial" -> list.filter { it.totalPaid > 0 && it.remaining > 0 }
            "unpaid" -> list.filter { it.totalPaid <= 0 }
            "overpaid" -> list.filter { it.remaining < 0 }
            else -> list
        }
        return when (state.sortBy) {
            "remaining" -> list.sortedByDescending { it.remaining }
            "name" -> list.sortedBy { it.booking.guestName }
            else -> list.sortedBy { it.booking.roomNumber }
        }
    }

    fun recalcTotals(rows: List<GuestDetailRow>) {
        _state.value = _state.value.copy(
            totalDue = rows.sumOf { BookingFinancials.wholeAmount(it.totalDue) },
            totalPaid = rows.sumOf { BookingFinancials.wholeAmount(it.totalPaid) },
            totalRemaining = rows.sumOf {
                BookingFinancials.wholeAmount(it.remaining)
                    .coerceAtLeast(0.0)
            },
            totalSurplus = rows.sumOf {
                (-BookingFinancials.wholeAmount(it.remaining))
                    .coerceAtLeast(0.0)
            }
        )
    }

    /** Per-guest statement message (WhatsApp). */
    fun buildGuestStatement(row: GuestDetailRow): String {
        val b = row.booking
        val checkin = HotelTimeEngine.parseDate(b.checkinDate)
        val sb = StringBuilder()
        sb.append("كشف حساب نزيل - MARINA HOTEL\n━━━━━━━━━━━\n")
        sb.append("النزيل: ${b.guestName}\nغرفة: ${b.roomNumber}\n")
        sb.append("الوصول: ${checkin?.let { HotelTimeEngine.formatDisplayDateOnly(it) } ?: "—"}\n")
        sb.append("الأيام المقضية: ${row.actualDays} يوم\n")
        sb.append("سعر الليلة: ${CurrencyFormatter.formatAmount(row.nightlyRate)} ريال\n")
        sb.append("إجمالي العقد: ${CurrencyFormatter.formatAmount(row.totalDue)} ريال\n")
        sb.append("إجمالي المدفوع: ${CurrencyFormatter.formatAmount(row.totalPaid)} ريال\n")
        if (row.remaining >= 0) {
            sb.append("المتبقي (عليه): ${CurrencyFormatter.formatAmount(row.remaining)} ريال\n")
        } else {
            sb.append("المتبقي (له): ${CurrencyFormatter.formatAmount(-row.remaining)} ريال\n")
        }
        row.autoCheckoutMillis?.let {
            sb.append("المغادرة التلقائية: ${HotelTimeEngine.formatDisplayDateOnly(it)} (${row.paidNights} ليلة مدفوعة)\n")
        }
        sb.append("━━━━━━━━━━━\nمارينا هوتل | 9677734587456")
        return sb.toString()
    }
}
