package com.marina.marina.presentation.debts

import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelDayCommitGuard
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.common.UiEventQueue
import dagger.hilt.android.lifecycle.HiltViewModel
import java.util.concurrent.TimeUnit
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import androidx.lifecycle.SavedStateHandle
import com.marina.marina.presentation.common.PendingRecordUuid

/** Dart _DebtData (create_debt_from_booking.dart l.554-567). */
data class DebtComputation(
    val nights: Int,
    val roomRate: Double,
    val total: Double,
    val paid: Double,
    /** سقف الدين الجديد: متبقي الحجز بعد تغطية ديونه القائمة. */
    val cap: Double = Double.MAX_VALUE
) {
    /** المتبقي بريالات صحيحة وبسقف تغطية الحجز — لا دين فوق المستحق. */
    val remaining: Double
        get() = BookingFinancials.wholeAmount(total - paid)
            .coerceIn(0.0, cap.coerceAtLeast(0.0))
}

sealed interface CreateDebtEvent {
    data class Error(val text: String) : CreateDebtEvent
    data class SavedMessage(val amount: Double) : CreateDebtEvent
    data object Saved : CreateDebtEvent
}

/**
 * Dart create_debt_from_booking.dart — the user picks an active booking,
 * a debt period, computes the amount from the booking's cached nightly
 * rate, then creates the debt. No booking is selected initially (Dart
 * l.24: `_selectedBooking = null`).
 */
data class CreateDebtUiState(
    val isLoading: Boolean = true,
    val isComputing: Boolean = false,
    val isProcessing: Boolean = false,
    /** حجوزات نشطة (غير مكتملة/ملغاة) — Dart l.101-169. */
    val selectableBookings: List<Booking> = emptyList(),
    val selectedBooking: Booking? = null,
    val fromDate: String = "",
    val toDate: String = "",
    val computation: DebtComputation? = null,
    /** يوم حساب المعاينة — عبور 14:01 يفرض إقرار إعادة المعاينة. */
    val computationHotelDayKey: String? = null,
    val amountText: String = "",
    val notes: String = "",
    /** للرجوع دون حفظ عند وجود تغييرات — Dart _hasUnsavedChanges l.519-523. */
    val saved: Boolean = false,
    val events: UiEventQueue<CreateDebtEvent> = UiEventQueue()
) {
    val hasUnsavedChanges: Boolean
        get() = selectedBooking != null || computation != null ||
            amountText.isNotEmpty() || notes.isNotEmpty()
}

@HiltViewModel
class CreateDebtFromBookingViewModel @Inject constructor(
    private val bookingsRepository: BookingsRepository,
    private val debtsRepository: DebtsRepository,
    private val syncRepository: SyncRepository,
    private val userSessionManager: UserSessionManager,
    private val hotelDayClock: HotelDayClock? = null,
    savedStateHandle: SavedStateHandle = SavedStateHandle()
) : ViewModel() {

    /** هوية الدين الجديد — ثابتة عبر إعادات المحاولة (لا دين ثانٍ). */
    private val pendingDebtUuid = PendingRecordUuid(savedStateHandle, "pendingDebtFromBookingLocalUuid")

    private val _state = MutableStateFlow(CreateDebtUiState())
    val state: StateFlow<CreateDebtUiState> = _state.asStateFlow()

    /** إعادة التركيب/التدوير لا تعيد تحميل النموذج ولا تمسح أحداثه. */
    private var loadedBookingId: Long? = null
    private var loadingBookingId: Long? = null

    fun load(preselectedBookingId: Long) {
        if (loadedBookingId == preselectedBookingId ||
            loadingBookingId == preselectedBookingId
        ) return
        loadingBookingId = preselectedBookingId
        viewModelScope.launch {
            try {
                // Dart l.101-169 — كل حجز ليس checked_out أو cancelled.
                val all = bookingsRepository.getAll().firstOrNull() ?: emptyList()
                // فلترة الجدول الكامل على Default؛ نشر الحالة يبقى على Main.
                val selectable = withContext(Dispatchers.Default) {
                    // نشطة فعلاً فقط: مكتمل/ملغى بأي لغة حالة لا يُنشأ منه
                    // دين يدوي جديد (كان «مكتمل» العربية يمرّ).
                    all.filter { b ->
                        b.deletedAt == null &&
                            (StatusUtils.isBookingActive(b.status) ||
                                b.status.trim().lowercase() in
                                setOf("مؤكد", "مسجل دخول", "checked_in", "checked-in")) &&
                            HotelTimeEngine.parseDate(b.actualCheckout) == null
                    }
                }
                // التطابق الافتراضي مع Dart: لا اختيار مبدئي. يُختار الحجز فقط
                // إذا وصل عبر المسار create_debt/{bookingId} بقيمة صريحة.
                val selected = if (preselectedBookingId > 0) {
                    selectable.find { it.id == preselectedBookingId }
                } else {
                    null
                }
                _state.value = CreateDebtUiState(
                    isLoading = false,
                    selectableBookings = selectable,
                    selectedBooking = selected,
                    fromDate = selected?.let { hotelPeriod(it).first } ?: "",
                    toDate = selected?.let { hotelPeriod(it).second } ?: "",
                    events = _state.value.events
                )
                loadedBookingId = preselectedBookingId
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.value = CreateDebtUiState(
                    isLoading = false,
                    events = _state.value.events
                )
                e.message?.let { enqueueError(it) }
            } finally {
                if (loadingBookingId == preselectedBookingId) {
                    loadingBookingId = null
                }
            }
        }
    }

    /** Dart l.151-162 — اختيار الحجز يملأ فترة الدين من تاريخ الدخول/الخروج. */
    fun selectBooking(bookingId: Long) {
        val booking = _state.value.selectableBookings.find { it.id == bookingId } ?: return
        _state.value = _state.value.copy(
            selectedBooking = booking,
            fromDate = hotelPeriod(booking).first,
            toDate = hotelPeriod(booking).second,
            computation = null
        )
    }

    fun setFromDate(date: String) {
        _state.value = _state.value.copy(fromDate = date, computation = null)
    }

    fun setToDate(date: String) {
        _state.value = _state.value.copy(toDate = date, computation = null)
    }

    fun setAmountText(text: String) {
        _state.value = _state.value.copy(amountText = text)
    }

    fun setNotes(text: String) {
        _state.value = _state.value.copy(notes = text)
    }

    /**
     * Dart _computeDebt (l.314-350): nights = to - from (أيام)؛ سعر الليلة
     * = totalDueCached / totalNightsCached؛ الإجمالي = السعر × الليالي؛
     * المدفوع = totalPaidCached.
     */
    fun computeDebt() {
        val booking = _state.value.selectedBooking ?: return
        _state.value = _state.value.copy(isComputing = true)
        viewModelScope.launch {
            try {
                val from = HotelTimeEngine.parseDate(_state.value.fromDate)
                val to = HotelTimeEngine.parseDate(_state.value.toDate)
                if (from == null || to == null) {
                    enqueueError("فترة غير صالحة") { it.copy(isComputing = false) }
                    return@launch
                }
                val nights = TimeUnit.MILLISECONDS.toDays(to - from).toInt()
                if (nights <= 0) {
                    enqueueError("فترة غير صالحة") { it.copy(isComputing = false) }
                    return@launch
                }
                // ريالات صحيحة: متوسط مقتطع وإجمالي مقتطع، وسقف بمتبقي
                // الحجز الفعلي ناقص تغطية ديونه غير المسددة القائمة
                // فلا تكرار ولا دين فوق المستحق.
                val dueWhole = BookingFinancials.wholeAmount(booking.totalDueCached)
                    .coerceAtLeast(0.0)
                val paidWhole = BookingFinancials.wholeAmount(booking.totalPaidCached)
                    .coerceAtLeast(0.0)
                val nightlyRate = BookingFinancials.wholeAverage(
                    dueWhole, booking.totalNightsCached
                )
                val total = if (booking.totalNightsCached > 0) {
                    BookingFinancials.wholeAmount(
                        dueWhole * nights / booking.totalNightsCached
                    )
                } else {
                    0.0
                }
                val existingDebts = debtsRepository.getByBookingOnce(
                    booking.id, booking.localUuid.ifBlank { null }
                )
                val covered = existingDebts
                    .filter { !it.isSettled && it.remainingAmount > 0 }
                    .sumOf { BookingFinancials.wholeAmount(it.remainingAmount) }
                val liveRemaining = if (total > 0.0) {
                    (total - paidWhole).coerceAtLeast(0.0)
                } else {
                    BookingFinancials.wholeAmount(
                        booking.remainingBalanceCached
                    ).coerceAtLeast(0.0)
                }
                val cap = (liveRemaining - covered).coerceAtLeast(0.0)
                val computation = DebtComputation(
                    nights = nights,
                    roomRate = nightlyRate,
                    total = total,
                    paid = paidWhole,
                    cap = cap
                )
                _state.update { current ->
                    val updated = current.copy(
                        isComputing = false,
                        computation = computation,
                        computationHotelDayKey = hotelDayClock?.refresh()
                            ?: HotelTimeEngine.currentHotelDayKey(),
                        amountText = CurrencyFormatter.formatAmount(computation.remaining)
                    )
                    if (cap <= 0.0) {
                        updated.copy(
                            events = current.events.enqueue(
                                CreateDebtEvent.Error(
                                    "متبقي هذا الحجز مغطى بدين قائم أو لا متبقي عليه"
                                )
                            )
                        )
                    } else {
                        updated
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(isComputing = false) }
                e.message?.let { enqueueError(it) }
            }
        }
    }

    /**
     * Dart _createDebt (l.442-495) — ينشئ الدين ويُرجع للقائمة،
     * ببوابة `debts.create` نفسها في شاشة الديون والمدفوعات.
     */
    fun createDebt(
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (userSessionManager.currentUser.value?.canPerform("debts", "create") != true) {
            enqueueError("ليست لديك صلاحية إنشاء دين — راجع مدير النظام")
            return
        }
        val booking = _state.value.selectedBooking ?: return
        val computation = _state.value.computation ?: return
        if (_state.value.isProcessing || _state.value.saved) return

        val amount = CurrencyFormatter.parseAmount(_state.value.amountText)
        if (amount == null || amount <= 0 || !BookingFinancials.isWholeAmount(amount)) {
            enqueueError("يرجى إدخال مبلغ صحيح بريالات كاملة")
            return
        }
        if (amount > computation.remaining) {
            enqueueError(
                "المبلغ يتجاوز متبقي الحجز غير المغطى بدين قائم " +
                    "(${CurrencyFormatter.formatAmount(computation.remaining)} ريال)"
            )
            return
        }

        _state.value = _state.value.copy(isProcessing = true)
        viewModelScope.launch {
            try {
                // لحظة التزام واحدة: يوم المعاينة مقابل اليوم
                // الحالي وصلاحية إنشاء الدين من الجلسة الآن.
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey
                        ?: _state.value.computationHotelDayKey,
                    hotelDayClock?.refresh()
                        ?: HotelTimeEngine.currentHotelDayKey(),
                    crossingAcknowledged
                )
                check(
                    userSessionManager.currentUser.value
                        ?.canPerform("debts", "create") == true
                ) { "ليست لديك صلاحية إنشاء دين — راجع مدير النظام" }
                // إعادة فحص التغطية لحظة الإنشاء: دين أُنشئ بعد الحساب
                // (أو نقرة مكررة) لا يكرر الدين.
                val coveredNow = debtsRepository.getByBookingOnce(
                    booking.id, booking.localUuid.ifBlank { null }
                ).filter { !it.isSettled && it.remainingAmount > 0 }
                    .sumOf { BookingFinancials.wholeAmount(it.remainingAmount) }
                val liveRemainingNow = if (computation.total > 0.0) {
                    (computation.total - computation.paid).coerceAtLeast(0.0)
                } else {
                    BookingFinancials.wholeAmount(booking.remainingBalanceCached)
                        .coerceAtLeast(0.0)
                }
                val capNow = (liveRemainingNow - coveredNow).coerceAtLeast(0.0)
                if (amount > capNow) {
                    enqueueError("متبقي الحجز صار مغطى بدين قائم — أعد الحساب") {
                        it.copy(isProcessing = false)
                    }
                    return@launch
                }
                val today = hotelDayClock?.refresh()
                    ?: HotelTimeEngine.currentHotelDayKey()
                val from = _state.value.fromDate
                val to = _state.value.toDate
                debtsRepository.insert(
                    Debt(
                        bookingLocalId = booking.id,
                        localUuid = pendingDebtUuid.get(),
                        guestName = booking.guestName,
                        guestPhone = booking.guestPhone,
                        checkinDate = from,
                        checkoutDate = to,
                        dateRecorded = today,
                        debtReason = "دين من حجز الغرفة ${booking.roomNumber} للفترة $from - $to",
                        totalAmount = amount,
                        paidAmount = 0.0,
                        remainingAmount = amount,
                        paymentDate = today,
                        note = _state.value.notes.ifEmpty { null }
                    )
                )
                pendingDebtUuid.consume()
                // رفع خلفي صامت: الدين حُفظ محلياً ولا انتظار شبكة.
                viewModelScope.launch {
                    runCatching { syncRepository.pushOnly(silent = true) }
                        .onFailure { if (it !is kotlinx.coroutines.CancellationException) Log.w("CreateDebt", "فشل رفع الدين الجديد؛ يبقى في outbox", it) }
                }
                _state.update {
                    it.copy(
                        isProcessing = false,
                        saved = true,
                        events = it.events.enqueueAll(
                            listOf(
                                CreateDebtEvent.SavedMessage(amount),
                                CreateDebtEvent.Saved
                            )
                        )
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                enqueueError("حدث خطأ: ${e.message}") {
                    it.copy(isProcessing = false)
                }
            }
        }
    }

    private fun enqueueError(
        text: String,
        transform: (CreateDebtUiState) -> CreateDebtUiState = { it }
    ) {
        _state.update { current ->
            transform(current).copy(
                events = current.events.enqueue(CreateDebtEvent.Error(text))
            )
        }
    }

    /** استهلاك بالهوية عند بدء المعالجة؛ لا يمسح حدثًا أحدث. */
    fun consumeEvent(id: Long): Boolean {
        var consumed = false
        _state.update { current ->
            if (current.events.pending.any { it.id == id }) {
                consumed = true
                current.copy(events = current.events.consume(id))
            } else {
                consumed = false
                current
            }
        }
        return consumed
    }

    /**
     * فترة الدين بأيام فندقية: من = يوم الدخول الفندقي المحلول
     * (المخزّن يغلب؛ دخول 01:00 صباحاً ليومه السابق)، إلى = من +
     * ليالي الإقامة بحدّ 14:01 — فرق التواريخ التقويمية كان ينقص
     * ليلة عند دخول صباحي أو خروج بعد القطع فينقص مبلغ الدين.
     */
    private fun hotelPeriod(booking: Booking): Pair<String, String> {
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate)
        val fromKey = HotelTimeEngine.resolvePaymentHotelDayKey(
            booking.hotelDayCheckin, booking.checkinDate
        ) ?: HotelTimeEngine.currentHotelDayKey()
        val checkoutMillis = booking.actualCheckout?.takeIf { it.isNotEmpty() }
            ?.let { HotelTimeEngine.parseDate(it) }
            ?: booking.checkoutDate?.takeIf { it.isNotEmpty() }
                ?.let { HotelTimeEngine.parseDate(it) }
            ?: System.currentTimeMillis()
        val nights = if (checkinMillis != null) {
            HotelTimeEngine.nightsWithCutoff(checkinMillis, checkoutMillis)
        } else {
            1
        }
        val toKey = HotelTimeEngine.shiftCalendarDateKey(fromKey, nights) ?: fromKey
        return fromKey to toKey
    }
}
