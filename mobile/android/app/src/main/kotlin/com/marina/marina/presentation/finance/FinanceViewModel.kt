package com.marina.marina.presentation.finance

import androidx.compose.runtime.Immutable
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.ExpensesRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.util.HotelTimeEngine
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.UiMessage
import com.marina.marina.presentation.common.consumeUiEvent
import com.marina.marina.presentation.common.enqueueUiEvent

/**
 * مجموعة مدفوعات اليوم الفندقي — نظير تجميع `_buildTodayPayments` في Dart:
 * `roomNumber` فارغ يعني «مدفوعات عامة» (`__other__` في Dart) وتُعرض آخراً.
 */
@Immutable
data class RoomPaymentGroup(
    val roomNumber: String?,
    val payments: List<Payment>,
    val total: Double
)

@Immutable
data class FinanceUiState(
    val isLoading: Boolean = false,
    val hotelDayKey: String = "",
    val isAfterCutoff: Boolean = false,
    val todayIncome: Double = 0.0,
    val todayExpenses: Double = 0.0,
    val paymentGroups: List<RoomPaymentGroup> = emptyList(),
    val paymentsCount: Int = 0,
    val activeBookings: List<Booking> = emptyList(),
    val events: UiEventQueue<UiMessage> = UiEventQueue()
) {
    val balance: Double get() = todayIncome - todayExpenses
    val isDeficit: Boolean get() = balance < 0
}

/**
 * شاشة الصندوق والمالية — نفس عقود `finance_screen.dart` (فرع
 * refactor/performance-fixes-v2):
 *  • الايراد = مدفوعات اليوم الفندقي غير الملغاة وغير المعلّقة (`is_voided = 0
 *    AND is_pending_balance = 0` مع حلّ مفتاح اليوم من المفتاح المخزن أو من
 *    تاريخ الدفعة — نظير `watchTotalByHotelDayKey` الدارتي).
 *  • المصروفات = غير المحذوفة بيومها الفندقي المحلول (المخزّن يغلب،
 *    والغائب يُشتق من وقت التسجيل بحدّ 14:01).
 *  • تفاصيل المدفوعات مجمّعة حسب الغرفة (الغرف تصاعدياً ثم المدفوعات العامة).
 *  • بلا دفعات سريعة من الصندوق: المرجع الدارتي لا يوفّر مساراً للدفع
 *    المستقل خارج الحجز (أُزيل زر الدفع السريع بتوجيه المالك 2026-12-13).
 */
@OptIn(ExperimentalCoroutinesApi::class)
@HiltViewModel
class FinanceViewModel @Inject constructor(
    private val paymentsRepository: PaymentsRepository,
    private val expensesRepository: ExpensesRepository,
    private val bookingsRepository: BookingsRepository
) : ViewModel() {

    private val _state = MutableStateFlow(FinanceUiState(isLoading = true))
    val state: StateFlow<FinanceUiState> = _state.asStateFlow()

    /** يُصدر مفتاح اليوم الفندقي الآن ثم عند كل انقلاب 14:01 (نظير hotelDayTickerProvider). */
    private val hotelDayKeyFlow = flow {
        var last = HotelTimeEngine.currentHotelDayKey()
        emit(last)
        while (true) {
            delay(HOTEL_DAY_TICK_MS)
            val current = HotelTimeEngine.currentHotelDayKey()
            if (current != last) {
                last = current
                emit(current)
            }
        }
    }

    init {
        // بند 7/16: لا جداول كاملة — مدفوعات اليوم ومجموع مصروفاته
        // والحجوزات النشطة فقط من DAO مقيد، والتجميع على Default.
        // flatMapLatest يبدّل استعلامي اليوم عند انقلاب 14:01.
        hotelDayKeyFlow.flatMapLatest { todayKey ->
            combine(
                paymentsRepository.watchByHotelDay(todayKey),
                expensesRepository.watchFinanceTotalByHotelDay(todayKey),
                bookingsRepository.watchActive()
            ) { todayPayments, todayExpenses, activeBookings ->

                // ترتيب الدارتي: الغرف تصاعدياً، ثم «مدفوعات عامة» آخراً؛
                // وداخل المجموعة الدفعات بتسلسل تسجيلها الزمني.
                val byDate = compareBy<Payment>(
                    { HotelTimeEngine.parseDate(it.paymentDate) ?: Long.MAX_VALUE },
                    { it.id }
                )
                val roomGroups = todayPayments
                    .filter { !it.roomNumber.isNullOrBlank() }
                    .groupBy { it.roomNumber.orEmpty().trim() }
                    .map { (room, list) -> RoomPaymentGroup(room, list.sortedWith(byDate), list.sumOf { it.amount }) }
                    .sortedBy { it.roomNumber.orEmpty() }
                val general = todayPayments.filter { it.roomNumber.isNullOrBlank() }
                val groups = if (general.isEmpty()) roomGroups else roomGroups +
                    RoomPaymentGroup(null, general.sortedWith(byDate), general.sumOf { it.amount })

                FinanceUiState(
                    isLoading = false,
                    hotelDayKey = todayKey,
                    isAfterCutoff = HotelTimeEngine.isAfterCutoff(System.currentTimeMillis()),
                    todayIncome = todayPayments.sumOf { it.amount },
                    todayExpenses = todayExpenses,
                    paymentGroups = groups,
                    paymentsCount = todayPayments.size,
                    activeBookings = activeBookings.sortedBy { it.roomNumber }
                )
            }
        }.flowOn(Dispatchers.Default).catch { e ->
            // كان خطأ التحميل يرمي في نطاق ViewModel بلا عرض؛ الآن حدث مرئي.
            _state.enqueueUiEvent(
                { it.events }, { state, queue -> state.copy(events = queue) },
                UiMessage(e.message ?: "تعذر تحميل بيانات المالية", isError = true)
            )
            _state.value = _state.value.copy(isLoading = false)
        }.onEach { newState ->
            // الطابور يبقى فوق لقطة البيانات الجديدة فلا تضيع رسالة معلّقة.
            _state.value = newState.copy(events = _state.value.events)
        }.launchIn(viewModelScope)
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    private companion object {
        /** نفس إيقاع DashboardViewModel — إعادة بناء عند عبور بداية اليوم الفندقي. */
        const val HOTEL_DAY_TICK_MS = 30_000L
    }
}
