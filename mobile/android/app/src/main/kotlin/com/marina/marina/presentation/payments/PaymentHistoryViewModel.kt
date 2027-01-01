package com.marina.marina.presentation.payments

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch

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
    val error: String? = null,
    val message: String? = null,
    /** حسم المعلّقة (تأكيد/إلغاء) ببوابة canVoidPayments نفسها. */
    val canResolvePending: Boolean = false,
    /** إلغاء دفعة اليوم الفندقي الحالي فقط بصلاحية payments.void. */
    val canVoidPayments: Boolean = false,
    /** اليوم الفندقي التفاعلي — زر الإلغاء يتبعه عند عبور 14:01. */
    val hotelDayKey: String = HotelTimeEngine.currentHotelDayKey()
) {
    /** زر الإلغاء لدفعة محتسبة من اليوم الفندقي الحالي فقط. */
    fun canVoidPayment(
        payment: Payment,
        currentHotelDayKey: String = hotelDayKey
    ): Boolean = canVoidPayments && !payment.isVoided && !payment.isPendingBalance &&
        HotelTimeEngine.resolvePaymentHotelDayKey(
            payment.hotelDayKey, payment.paymentDate
        ) == currentHotelDayKey

    val visible: List<Payment>
        get() {
            // Dart payment_history_screen.dart:152 — الملغاة لا تُعرض أصلًا،
            // وتُستبعد قبل فلاتر المستخدم فلا تدخل القائمة ولا الإجمالي.
            var list = payments.filterNot { it.isVoided }
            selectedRevenueType?.let { type -> list = list.filter { it.revenueType == type } }
            selectedPaymentMethod?.let { method -> list = list.filter { it.paymentMethod == method } }
            // نطاق أيام فندقية بالمفتاح المحلول (المخزّن يغلب): حدّا
            // المنتقي لحظتا بداية/نهاية يوم فندقي، فمفتاحاهما هما
            // النطاق — دفعة 01:00 صباحاً تُحسب ليومها الفندقي السابق
            // لا لتاريخها التقويمي، ودفعة بمفتاح مخزّن داخل النطاق
            // لا تسقط لخروج وقت تسجيلها عنه.
            val fromKey = fromDate?.let { HotelTimeEngine.hotelDayKey(it) }
            val toKey = toDate?.let { HotelTimeEngine.hotelDayKey(it) }
            if (fromKey != null || toKey != null) {
                list = list.filter { p ->
                    val key = HotelTimeEngine.resolvePaymentHotelDayKey(
                        p.hotelDayKey, p.paymentDate
                    ) ?: return@filter false
                    (fromKey == null || key >= fromKey) &&
                        (toKey == null || key <= toKey)
                }
            }
            return list.sortedByDescending { it.paymentDate }
        }

    /** visible نفسها بلا ملغاة أصلًا (Dart)؛ يبقى الاسم لمستهلكي الإجمالي. */
    val nonVoidedVisible: List<Payment> get() = visible

    /** الإجمالي للمقبوض فعلياً: المعلّقة تظهر موسومة للحسم اليدوي
     *  لكنها لا تدخل الإجمالي ولا العدد (قرار المالك 2026-12-18). */
    val totalAmount: Double
        get() = BookingFinancials.wholeAmount(
            nonVoidedVisible.filterNot { it.isPendingBalance }
                .sumOf { BookingFinancials.wholeAmount(it.amount) }
        )
    val paymentCount: Int get() = nonVoidedVisible.count { !it.isPendingBalance }
    val pendingCount: Int get() = nonVoidedVisible.count { it.isPendingBalance }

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
    private val userSessionManager: UserSessionManager,
    savedStateHandle: SavedStateHandle,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val initialBookingId = savedStateHandle.get<Long>("bookingId")?.takeIf { it > 0L }
    private val bookingFilter = MutableStateFlow(initialBookingId)
    private val refreshTick = MutableStateFlow(0L)
    private val _state = MutableStateFlow(
        PaymentHistoryUiState(
            bookingFilter = initialBookingId,
            canVoidPayments = userSessionManager.currentUser.value?.canVoidPayments == true
        )
    )
    val state: StateFlow<PaymentHistoryUiState> = _state.asStateFlow()

    init {
        combine(bookingFilter, refreshTick) { bookingId, _ -> bookingId }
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
                    canVoidPayments =
                        userSessionManager.currentUser.value?.canVoidPayments == true
                )
            }
            .launchIn(viewModelScope)
        userSessionManager.currentUser
            .onEach { user ->
                _state.value = _state.value.copy(
                    canResolvePending = user?.canVoidPayments == true,
                    canVoidPayments = user?.canVoidPayments == true
                )
            }
            .launchIn(viewModelScope)
        hotelDayClock?.hotelDayKey?.onEach { key ->
            if (_state.value.hotelDayKey != key) {
                _state.value = _state.value.copy(hotelDayKey = key)
            }
        }?.launchIn(viewModelScope)
    }

    /** حسم يدوي: تأكيد المعلّقة مدفوعة فتدخل الاحتساب من الآن. */
    fun confirmPending(payment: Payment) {
        if (!payment.isPendingBalance || payment.isVoided) return
        viewModelScope.launch {
            try {
                paymentsRepository.confirmPendingBalance(payment.id)
                _state.value = _state.value.copy(
                    message = "تم تأكيد الدفعة المعلّقة مدفوعة", error = null
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.value = _state.value.copy(error = e.message ?: "فشل تأكيد الدفعة")
            }
        }
    }

    /** حسم يدوي: إلغاء المعلّقة نهائياً (void بأثر تدقيق). */
    fun voidPending(payment: Payment) {
        if (!payment.isPendingBalance || payment.isVoided) return
        viewModelScope.launch {
            try {
                paymentsRepository.softDelete(
                    payment.id, "إلغاء دفعة معلّقة عند الحسم اليدوي",
                    allowPendingResolution = true
                )
                _state.value = _state.value.copy(
                    message = "تم إلغاء الدفعة المعلّقة", error = null
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.value = _state.value.copy(error = e.message ?: "فشل إلغاء الدفعة")
            }
        }
    }

    /** سحب-للتحديث: إعادة اشتراك مصدر المدفوعات مع بقاء الفلاتر. */
    fun refresh() {
        _state.value = _state.value.copy(isLoading = true)
        refreshTick.update { it + 1 }
    }

    fun consumeMessage() {
        _state.value = _state.value.copy(message = null)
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

    /**
     * إلغاء دفعة فردية من اليوم الفندقي الحالي فقط (قرار المالك
     * الأحدث 2026-12-18، حدّ 14:01 Asia/Aden) — ببوابة
     * canVoidPayments (payments.void الصريح أو الدور الإداري أو
     * المدير)، نفس حارس المستودع في softDelete. الملغاة والمعلقة
     * ودفعة أي يوم آخر لا تُلغى؛ حسم المعلّقة اليدوي مسار مستقل.
     */
    fun voidPayment(payment: Payment, reason: String) {
        if (userSessionManager.currentUser.value?.canVoidPayments != true) {
            _state.value = _state.value.copy(
                error = "ليست لديك صلاحية إلغاء دفعة — راجع مدير النظام"
            )
            return
        }
        if (payment.isVoided) {
            _state.value = _state.value.copy(error = "الدفعة ملغاة أصلاً")
            return
        }
        if (payment.isPendingBalance) {
            _state.value = _state.value.copy(
                error = "الدفعة المعلقة لا تُلغى — احسمها يدوياً أولاً"
            )
            return
        }
        if (HotelTimeEngine.resolvePaymentHotelDayKey(
                payment.hotelDayKey, payment.paymentDate
            ) != (hotelDayClock?.refresh()
                ?: HotelTimeEngine.currentHotelDayKey())
        ) {
            _state.value = _state.value.copy(
                error = "إلغاء الدفعات مسموح لليوم الفندقي الحالي فقط"
            )
            return
        }
        val trimmed = reason.trim()
        if (trimmed.isBlank()) {
            _state.value = _state.value.copy(error = "أدخل سبب الإلغاء")
            return
        }
        viewModelScope.launch {
            try {
                paymentsRepository.softDelete(payment.id, trimmed)
                _state.value = _state.value.copy(
                    message = "تم إلغاء الدفعة بنجاح", error = null
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.value = _state.value.copy(
                    error = "فشل إلغاء الدفعة: ${e.message}"
                )
            }
        }
    }

    fun consumeError() {
        _state.value = _state.value.copy(error = null)
    }
}
