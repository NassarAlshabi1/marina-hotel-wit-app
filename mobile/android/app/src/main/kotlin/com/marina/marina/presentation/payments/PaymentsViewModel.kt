package com.marina.marina.presentation.payments

import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update

data class PaymentsMessage(val text: String, val tone: MsgTone = MsgTone.INFO)

data class PaymentsUiState(
    val isLoading: Boolean = false,
    val payments: List<Payment> = emptyList(),
    /** كل الحجوزات (للتفريق بين «لا حجوزات» و«كل الحجوزات مكتملة» في Dart). */
    val allBookings: List<Booking> = emptyList(),
    /** Active bookings — Dart tab 3 (الحجوزات النشطة). */
    val activeBookings: List<Booking> = emptyList(),
    val isSaving: Boolean = false,
    val events: UiEventQueue<PaymentsMessage> = UiEventQueue()
) {
    /**
     * مدفوعات اليوم الفندقي الحالي بالمفتاح المحلول (المخزّن يغلب،
     * والغائب/الفارغ يُشتق من وقت التسجيل بحدّ 14:01) — لا بادئة
     * التاريخ التقويمي. «اليوم» يُحسب عند كل قراءة فلا يعلق عند
     * انقلاب 14:01. الملغاة والمعلّقة خارج الاحتساب.
     */
    val todayPayments: List<Payment>
        get() {
            val todayKey = HotelTimeEngine.currentHotelDayKey()
            return payments.filter {
                !it.isVoided && !it.isPendingBalance &&
                    HotelTimeEngine.resolvePaymentHotelDayKey(
                        it.hotelDayKey, it.paymentDate
                    ) == todayKey
            }
        }

    val todayTotal: Double get() = todayPayments.sumOf { it.amount }

    /** Dart l.328-338: today's payments sorted desc by paymentDate, take(10). */
    val recentTodayPayments: List<Payment>
        get() = todayPayments.sortedByDescending { it.paymentDate }.take(10)
}

@HiltViewModel
class PaymentsViewModel @Inject constructor(
    private val paymentsRepository: PaymentsRepository,
    private val bookingsRepository: BookingsRepository,
    private val syncRepository: SyncRepository
) : ViewModel() {

    private val _state = MutableStateFlow(PaymentsUiState(isLoading = true))
    val state: StateFlow<PaymentsUiState> = _state.asStateFlow()

    init {
        // Dart payments_main: watchAll() (voided included) + watchList() filtered to active.
        combine(
            paymentsRepository.getAllIncludingVoided(),
            bookingsRepository.getAll()
        ) { payments, bookings ->
            payments to bookings
        }.onEach { (payments, bookings) ->
            _state.value = _state.value.copy(
                isLoading = false,
                payments = payments,
                allBookings = bookings,
                activeBookings = bookings.filter { StatusUtils.isBookingActive(it.status) },
            )
        }.catch { e ->
            _state.update {
                it.copy(
                    isLoading = false,
                    events = it.events.enqueue(
                        PaymentsMessage(e.message ?: "تعذر تحميل المدفوعات", MsgTone.ERROR)
                    )
                )
            }
        }.launchIn(viewModelScope)
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    /**
     * Dart `_saveStandalonePayment` (l.831-913) — revenueType 'other', no booking.
     * رقم المرجع يُجمع في الحوار لكن Dart لا يخزّنه في الدفعة المستقلة —
     * المعامل محفوظ توافقيّاً لتوقيع الـAPI (المستدعون يمرّره موضعياً).
     */
    @Suppress("UNUSED_PARAMETER")
    fun addStandalonePayment(amount: Double, method: String, notes: String?, reference: String?) {
        if (amount <= 0) {
            _state.update { it.copy(events = it.events.enqueue(PaymentsMessage("يرجى إدخال مبلغ صحيح", MsgTone.ERROR))) }
            return
        }
        viewModelScope.launch {
            _state.value = _state.value.copy(isSaving = true)
            try {
                paymentsRepository.insert(
                    Payment(
                        amount = amount,
                        paymentMethod = method,
                        revenueType = "other",
                        notes = notes
                    )
                )
                viewModelScope.launch { runCatching { syncRepository.syncNow(silent = true) }
                        .onFailure { if (it !is kotlinx.coroutines.CancellationException) Log.w("Payments", "فشلت المزامنة بعد تسجيل دفعة؛ تبقى في outbox", it) } } // أوفلاين: لا انتظار شبكة بعد الحفظ المحلي
                _state.update { it.copy(isSaving = false, events = it.events.enqueue(PaymentsMessage("تم تسجيل الدفعة ${CurrencyFormatter.formatAmount(amount)} بنجاح",
                    tone = MsgTone.SUCCESS))) }
            } catch (e: Exception) {
                _state.update { it.copy(isSaving = false, events = it.events.enqueue(PaymentsMessage("فشل تسجيل الدفعة: ${e.message}",
                    tone = MsgTone.ERROR))) }
            }
        }
    }
}
