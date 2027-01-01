package com.marina.marina.presentation.payments

import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.isCheckoutRefund
import com.marina.marina.domain.model.isVoidedOrMarked
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update
import androidx.lifecycle.SavedStateHandle
import com.marina.marina.presentation.common.PendingRecordUuid

data class PaymentsMessage(val text: String, val tone: MsgTone = MsgTone.INFO)

data class PaymentsUiState(
    val isLoading: Boolean = false,
    val payments: List<Payment> = emptyList(),
    /** كل الحجوزات (للتفريق بين «لا حجوزات» و«كل الحجوزات مكتملة» في Dart). */
    val allBookings: List<Booking> = emptyList(),
    /** Active bookings — Dart tab 3 (الحجوزات النشطة). */
    val activeBookings: List<Booking> = emptyList(),
    val isSaving: Boolean = false,
    val events: UiEventQueue<PaymentsMessage> = UiEventQueue(),
    /**
     * مدفوعات اليوم الفندقي الحالي بالمفتاح المحلول (المخزّن يغلب،
     * والغائب/الفارغ يُشتق من وقت التسجيل بحدّ 14:01) — لا بادئة
     * التاريخ التقويمي. تُحسب مسبقًا على Dispatchers.Default في
     * ViewModel (مع نبضة انقلاب 14:01 فلا تعلق) بدل فلترة الجدول
     * كاملًا على الخيط الرئيسي عند كل قراءة في التركيب. الملغاة
     * والمعلّقة خارج الاحتساب.
     */
    val todayPayments: List<Payment> = emptyList(),
    val todayTotal: Double = 0.0,
    /** Dart l.328-338: today's payments sorted desc by paymentDate, take(10). */
    val recentTodayPayments: List<Payment> = emptyList()
)

/** فلترة مدفوعات اليوم الفندقي — نقية وقابلة للاختبار، تُستدعى على Default. */
internal fun todayHotelDayPayments(
    payments: List<Payment>,
    todayKey: String,
    bookings: List<Booking> = emptyList()
): List<Payment> {
    val activeBookingUuids = bookings
        .filter { it.deletedAt == null && it.actualCheckout.isNullOrBlank() }
        .mapNotNull { it.localUuid.trim().takeIf { uuid -> uuid.isNotEmpty() } }
        .toSet()
    val activeBookingIds = bookings
        .filter { it.deletedAt == null && it.actualCheckout.isNullOrBlank() }
        .map { it.id }
        .toSet()
    return payments.filter {
        !it.isVoidedOrMarked && !it.isPendingBalance &&
            !(it.isCheckoutRefund && (
                it.bookingUuidCache?.trim() in activeBookingUuids ||
                    (it.bookingUuidCache.isNullOrBlank() && it.bookingLocalId in activeBookingIds)
                )) &&
            HotelTimeEngine.resolvePaymentHotelDayKey(
                it.hotelDayKey, it.paymentDate
            ) == todayKey
    }
}

@HiltViewModel
class PaymentsViewModel @Inject constructor(
    private val paymentsRepository: PaymentsRepository,
    private val bookingsRepository: BookingsRepository,
    private val syncRepository: SyncRepository,
    private val hotelDayClock: HotelDayClock,
    savedStateHandle: SavedStateHandle = SavedStateHandle()
) : ViewModel() {

    /** هوية دفعة الشاشة قيد التسجيل — ثابتة عبر إعادات المحاولة. */
    private val pendingPaymentUuid = PendingRecordUuid(savedStateHandle, "pendingStandalonePaymentLocalUuid")

    private val _state = MutableStateFlow(PaymentsUiState(isLoading = true))
    private var observeJob: Job? = null
    val state: StateFlow<PaymentsUiState> = _state.asStateFlow()

    /** اليوم الفندقي من المصدر التفاعلي الواحد — يعيد حساب بطاقة اليوم. */
    private val hotelDayKeyFlow = hotelDayClock.hotelDayKey

    init {
        observe()
    }

    /** سحب-للتحديث: إعادة اشتراك مصادر القائمة الحية. */
    fun refresh() {
        _state.value = _state.value.copy(isLoading = true)
        observe()
    }

    private fun observe() {
        observeJob?.cancel()
        observeJob =         // Dart payments_main: watchAll() (voided included) + watchList() filtered to active.
        // التجميع كله (نشطة + مدفوعات اليوم ومجاميعها) على Default.
        combine(
            paymentsRepository.getAllIncludingVoided(),
            bookingsRepository.getAll(),
            hotelDayKeyFlow
        ) { payments, bookings, todayKey ->
            val today = todayHotelDayPayments(payments, todayKey, bookings)
            PaymentsUiState(
                isLoading = false,
                payments = payments,
                allBookings = bookings,
                activeBookings = bookings.filter { StatusUtils.isBookingActive(it.status) },
                todayPayments = today,
                todayTotal = today.sumOf { it.amount },
                recentTodayPayments = today.sortedByDescending { it.paymentDate }.take(10)
            )
        }.flowOn(Dispatchers.Default).onEach { computed ->
            // الحفاظ على حالة الحفظ/الأحداث الحية فوق لقطة البيانات.
            _state.value = computed.copy(
                isSaving = _state.value.isSaving,
                events = _state.value.events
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
                        notes = notes,
                        // هوية ثابتة: إعادة المحاولة/النقرة المزدوجة لا تنشئ دفعة ثانية.
                        localUuid = pendingPaymentUuid.get()
                    )
                )
                pendingPaymentUuid.consume()
                viewModelScope.launch { runCatching { syncRepository.syncNow(silent = true) }
                        .onFailure { if (it !is kotlinx.coroutines.CancellationException) Log.w("Payments", "فشلت المزامنة بعد تسجيل دفعة؛ تبقى في outbox", it) } } // أوفلاين: لا انتظار شبكة بعد الحفظ المحلي
                _state.update { it.copy(isSaving = false, events = it.events.enqueue(PaymentsMessage("تم تسجيل الدفعة ${CurrencyFormatter.formatAmount(amount)} بنجاح",
                    tone = MsgTone.SUCCESS))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(isSaving = false, events = it.events.enqueue(PaymentsMessage("فشل تسجيل الدفعة: ${e.message}",
                    tone = MsgTone.ERROR))) }
            }
        }
    }
}
