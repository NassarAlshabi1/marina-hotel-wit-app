package com.marina.marina.presentation.payments

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.util.HotelTimeEngine
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach

/**
 * تاريخ المدفوعات — 1:1 port of `payment_history_screen.dart`:
 * voided payments are excluded from the list, total and count
 * (Dart l.150-152, before user filters), filters = revenueType (4)
 * + method (نقدي/تحويل) + date range, total banner sums the filtered list.
 */
data class PaymentHistoryUiState(
    val isLoading: Boolean = true,
    val payments: List<Payment> = emptyList(),
    val bookingFilter: Long? = null,
    val selectedRevenueType: String? = null,
    val selectedPaymentMethod: String? = null,
    val fromDate: Long? = null,
    val toDate: Long? = null,
    val error: String? = null
) {
    val visible: List<Payment>
        get() {
            // Dart payment_history_screen.dart:152 — الملغاة لا تُعرض أصلًا،
            // وتُستبعد قبل فلاتر المستخدم فلا تدخل القائمة ولا الإجمالي.
            var list = payments.filterNot { it.isVoided }
            selectedRevenueType?.let { type -> list = list.filter { it.revenueType == type } }
            selectedPaymentMethod?.let { method -> list = list.filter { it.paymentMethod == method } }
            fromDate?.let { from ->
                list = list.filter { p ->
                    val t = HotelTimeEngine.parseDate(p.paymentDate)
                    t == null || t >= from
                }
            }
            toDate?.let { to ->
                list = list.filter { p ->
                    val t = HotelTimeEngine.parseDate(p.paymentDate)
                    t == null || t <= to
                }
            }
            return list.sortedByDescending { it.paymentDate }
        }

    /** visible نفسها بلا ملغاة أصلًا (Dart)؛ يبقى الاسم لمستهلكي الإجمالي. */
    val nonVoidedVisible: List<Payment> get() = visible

    val totalAmount: Double get() = nonVoidedVisible.sumOf { it.amount }
    val paymentCount: Int get() = nonVoidedVisible.size

    val hasActiveFilters: Boolean
        get() = selectedRevenueType != null || selectedPaymentMethod != null ||
            fromDate != null || toDate != null
}

@HiltViewModel
// flatMapLatest (لا يزال تجريبياً في coroutines 1.8.1) مستخدم في init —
// opt-in صريح على مستوى الصنف بدل تحذيرين منفصلين.
@OptIn(ExperimentalCoroutinesApi::class)
class PaymentHistoryViewModel @Inject constructor(
    private val paymentsRepository: PaymentsRepository,
    private val bookingsRepository: BookingsRepository,
    savedStateHandle: SavedStateHandle
) : ViewModel() {

    private val initialBookingId = savedStateHandle.get<Long>("bookingId")?.takeIf { it > 0L }
    private val bookingFilter = MutableStateFlow(initialBookingId)
    private val _state = MutableStateFlow(PaymentHistoryUiState(bookingFilter = initialBookingId))
    val state: StateFlow<PaymentHistoryUiState> = _state.asStateFlow()

    init {
        bookingFilter
            .flatMapLatest { bookingId ->
                if (bookingId == null) {
                    // Dart watchAll يجلب الكل ثم تستبعد الشاشة الملغاة (l.152).
                    paymentsRepository.getAllIncludingVoided()
                } else {
                    bookingsRepository.watchById(bookingId).flatMapLatest { booking ->
                        paymentsRepository.getByBookingOrUuid(
                            bookingId = bookingId,
                            bookingUuid = booking?.localUuid?.takeIf { it.isNotBlank() }
                        )
                    }
                }
            }
            .onEach { payments ->
                _state.value = _state.value.copy(
                    isLoading = false,
                    payments = payments,
                    bookingFilter = bookingFilter.value,
                    error = null
                )
            }
            .launchIn(viewModelScope)
    }

    fun filterBooking(id: Long?) {
        val normalizedId = id?.takeIf { it > 0L }
        if (bookingFilter.value == normalizedId) return
        _state.value = _state.value.copy(
            bookingFilter = normalizedId,
            isLoading = true,
            payments = emptyList()
        )
        bookingFilter.value = normalizedId
    }

    fun setRevenueType(type: String?) {
        _state.value = _state.value.copy(selectedRevenueType = type)
    }

    fun setMethod(method: String?) {
        _state.value = _state.value.copy(selectedPaymentMethod = method)
    }

    fun setDateRange(from: Long?, to: Long?) {
        _state.value = _state.value.copy(fromDate = from, toDate = to)
    }

    fun clearFilters() {
        _state.value = _state.value.copy(
            selectedRevenueType = null,
            selectedPaymentMethod = null,
            fromDate = null,
            toDate = null
        )
    }

    fun consumeError() {
        _state.value = _state.value.copy(error = null)
    }
}
