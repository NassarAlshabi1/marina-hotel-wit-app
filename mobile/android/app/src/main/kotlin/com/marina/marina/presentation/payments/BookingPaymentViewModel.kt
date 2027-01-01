package com.marina.marina.presentation.payments

import android.util.Log
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.repository.BookingDerivedRefreshService
import com.marina.marina.data.repository.BookingFinanceOperations
import com.marina.marina.data.repository.GuestPriceAdjustmentService
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.repository.BookingNightsRepository
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelDayCommitGuard
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.SingleFlightGuard
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.common.UiEventQueue
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import com.marina.marina.presentation.common.PendingRecordUuid

/**
 * إقتراح التمديد التلقائي المعروض على المستخدم للتأكيد
 * (Dart l.1615-1706: المبلغ يتجاوز المتبقي → حوار تسجيل دفعة مع تمديد).
 */
data class ExtensionProposal(
    val amount: Double,
    val remaining: Double,
    val surplus: Double,
    val extraNights: Int,
    val notes: String,
    val method: String = "نقدي",
    val revenueType: String = "room",
    /** يوم معاينة التمديد — عبور الحدّ يفرض إعادة معاينة. */
    val previewHotelDayKey: String = ""
)

/** Dart `_PaymentTotals` (l.4171-4175). */
data class PaymentTotals(val total: Double, val remaining: Double)

/**
 * المبلغ يتجاوز المتبقي — حوار اختيار المعالجة: تفاوض على سعر الغرفة،
 * تمديد الإقامة، أو إبقاؤه رصيداً تراكمياً (توجيه المالك: الدفع
 * التراكمي رصيد حقيقي دائن). يحمل كل ما يلزم لإعادة تشغيل الدفعة
 * بعد القرار. كل المبالغ ريالات صحيحة.
 */
data class SurplusChoice(
    val amount: Double,
    val remaining: Double,
    val surplus: Double,
    val method: String,
    val notes: String,
    val revenueType: String = "room",
    /** يوم معاينة الفائض — عبور الحدّ يفرض إعادة معاينة. */
    val previewHotelDayKey: String = ""
)

/**
 * بيانات معاينة «التفاوض على سعر الغرفة» — نظير مدخلات حوار Dart
 * `_promptNegotiatedRateIncrease` (l.2259-2396) قبل أن يكتب المستخدم قيمة
 * الزيادة. المعاينة الحسابية اللحظية (newNightlyRate/newStayTotal/
 * remainingAfter) تُحسب في الواجهة مباشرة من هذه القيم الثابتة — بلا
 * استدعاء ViewModel عند كل حرف، تماماً كما في StatefulBuilder في Dart.
 */
data class NegotiatedRatePrompt(
    val amount: Double,
    val method: String,
    val notes: String,
    val remaining: Double,
    val stayTotal: Double,
    val nightsCount: Int,
    /** السعر الفعلي الصافي لليلة (الإجمالي بعد الخصم/الزيادة ÷ الليالي، صحيح). */
    val effectiveNightlyRate: Double,
    /** يوم دخول النزيل الفندقي — حدّ أدنى ليوم سريان التفاوض. */
    val checkinHotelDay: String = "",
    /** اليوم الفندقي الحالي — افتراضي سريان التفاوض. */
    val todayHotelDay: String = "",
    /** خصم إرثي قائم يُعرض في الحوار قبل إقرار جمعه. */
    val hasLegacyDiscount: Boolean = false,
    /** فترات زيادة متداخلة قائمة تُعرض قبل إقرار جمعها. */
    val hasOverlappingSurcharge: Boolean = false,
    /** مسودة إدخال تُستعاد إن رُفض الالتزام (عبور/صلاحية). */
    val draftIncreaseText: String = "",
    val draftEffectiveDay: String = "",
    val draftReason: String = "",
    val draftOverlapAcknowledged: Boolean = false,
    val draftLegacyAcknowledged: Boolean = false
)

/** إيصال نجاح الدفعة — Dart `_showReceiptDialog` (l.1832-1864). */
data class PaymentReceiptUi(
    val amount: Double,
    val methodLabel: String,
    val remaining: Double,
    /** هوية الدفعة صاحبة الإيصال — لا «آخر دفعة بالتاريخ». */
    val paymentId: Long? = null,
    val notes: String? = null,
    val receivedBy: String? = null,
    val paymentDateText: String? = null
)

sealed interface BookingPaymentEvent {
    data class Message(
        val text: String,
        val tone: MsgTone,
        val action: String? = null
    ) : BookingPaymentEvent

    /** الهاتف يُلتقط مع الحدث حتى لا يعتمد على حجز تغيّر لاحقًا. */
    data class WhatsApp(val phone: String, val message: String) :
        BookingPaymentEvent

    data object Finished : BookingPaymentEvent
}

data class BookingPaymentUiState(
    val isLoading: Boolean = false,
    val booking: Booking? = null,
    val payments: List<Payment> = emptyList(),
    val nights: List<BookingNight> = emptyList(),
    /** تعديلات سعر مجدولة — سعر الليالي القادمة يأخذها بسريانها. */
    val adjustments: List<BookingPriceAdjustment> = emptyList(),
    val roomPrice: Double = 0.0,
    val debtRemaining: Double = 0.0,
    val isAdmin: Boolean = false,
    val isSaving: Boolean = false,
    /** حالة إتمام دائمة تمنع عملية مالية ثانية أثناء رسائل ما بعد المغادرة. */
    val finished: Boolean = false,
    val events: UiEventQueue<BookingPaymentEvent> = UiEventQueue(),
    /** إيصال الدفعة المنتظر عرضه (Dart receipt dialog). */
    val receipt: PaymentReceiptUi? = null,
    /** Pending auto-extension proposal awaiting user confirmation. */
    val extensionProposal: ExtensionProposal? = null,
    /** المبلغ تجاوز المتبقي — بانتظار قرار المستخدم (تفاوض/تمديد). */
    val surplusChoice: SurplusChoice? = null,
    /** حوار معاينة التفاوض على سعر الغرفة مفتوح حالياً بهذه القيم. */
    val negotiatedRatePrompt: NegotiatedRatePrompt? = null,
    /** آخر حدّ 14:01 بثّه HotelDayTicker — تغيّره يجبر إعادة العرض والحساب الحي. */
    val hotelDayBoundaryMillis: Long = 0L
) {
    val summary: BookingFinancials.Summary?
        get() = booking?.let { BookingFinancials.calculate(it, roomPrice, payments, nights, debtRemaining, adjustments = adjustments) }

    /** ليالٍ ماضية بلا أساس مخزن — رسالة تشغيل لا تسعير صامت. */
    val unknownBaseDays: List<java.time.LocalDate>
        get() {
            val b = booking ?: return emptyList()
            val checkin = HotelTimeEngine.parseDate(b.checkinDate)
                ?.let {
                    com.marina.marina.domain.util.GuestSettlementEngine
                        .parseDay(HotelTimeEngine.hotelDayKey(it))
                }
            val today = java.time.LocalDate.parse(
                HotelTimeEngine.currentHotelDayKey()
            )
            val horizon = HotelTimeEngine.parseDate(b.actualCheckout)
                ?.let {
                    com.marina.marina.domain.util.GuestSettlementEngine
                        .parseDay(HotelTimeEngine.hotelDayKey(it))
                } ?: today
            return com.marina.marina.domain.util.GuestSettlementEngine
                .unknownPastDays(
                    checkin, horizon,
                    nights.mapNotNull {
                        com.marina.marina.domain.util
                            .GuestSettlementEngine.parseDay(it.hotelDayKey)
                    },
                    today
                )
        }

    val stayBalance: BookingFinancials.StayBalance?
        get() = booking?.let {
            // الليالي المدفوعة بسعر كل ليلة الفعلي من الدفتر ثم الحدي
            // المستقبلي — لا قسمة على سعر الغرفة الخام.
            BookingFinancials.stayBalance(
                it, roomPrice, summary?.paidAmount ?: 0.0, nights = nights,
                adjustments = adjustments
            )
        }
}

/**
 * مساواة عرض الحجز: طوابع المزامنة (serverId/updatedAt/version) تتغير
 * عند اعتماد نسخة الخادم أثناء الرفع دون أي تغيير مرئي — تجاهلها
 * يمنع إعادة حساب/تركيب شاشة المدفوعات عند كل دورة مزامنة.
 */
internal fun bookingDisplayEquals(old: Booking?, new: Booking?): Boolean {
    if (old == null || new == null) return old == new
    return old.copy(serverId = null, serverBookingId = null, updatedAt = 0L, version = 0) ==
        new.copy(serverId = null, serverBookingId = null, updatedAt = 0L, version = 0)
}

/** مساواة عرض المدفوعات: نفس تجاهل طوابع المزامنة وحدها. */
internal fun paymentsDisplayEquals(old: List<Payment>, new: List<Payment>): Boolean {
    if (old.size != new.size) return false
    return old.zip(new).all { (a, b) ->
        a.copy(serverId = null, updatedAt = 0L, version = 0) ==
            b.copy(serverId = null, updatedAt = 0L, version = 0)
    }
}

@HiltViewModel
class BookingPaymentViewModel @Inject constructor(
    private val savedStateHandle: SavedStateHandle,
    private val bookingsRepository: BookingsRepository,
    private val paymentsRepository: PaymentsRepository,
    private val roomsRepository: RoomsRepository,
    private val nightsRepository: BookingNightsRepository,
    private val debtsRepository: DebtsRepository,
    private val userSessionManager: UserSessionManager,
    private val derivedRefresh: BookingDerivedRefreshService,
    private val financeOperations: BookingFinanceOperations,
    private val guestPriceAdjustmentService: GuestPriceAdjustmentService,
    private val hotelDayClock: HotelDayClock
) : ViewModel() {

    private val bookingId: Long = savedStateHandle.get<Long>("bookingId") ?: 0L

    private val pendingPaymentUuid = PendingRecordUuid(savedStateHandle, "pendingPaymentLocalUuid")

    /** هوية دفعة التفاوض الثابتة عبر موت العملية وإعادة المحاولة. */
    private val pendingNegotiatedPaymentUuid =
        PendingRecordUuid(savedStateHandle, "pendingNegotiatedPaymentLocalUuid")

    /** هوية دفعة التمديد الثابتة عبر موت العملية وإعادة المحاولة. */
    private val pendingExtensionPaymentUuid =
        PendingRecordUuid(savedStateHandle, "pendingExtensionPaymentLocalUuid")

    private val _state = MutableStateFlow(BookingPaymentUiState(isLoading = true))
    val state: StateFlow<BookingPaymentUiState> = _state.asStateFlow()

    /** UUID الحجز المفتوح في هذه الشاشة — هوية الربط الوحيدة للنبضات. */
    private var openBookingUuid: String? = null

    /**
     * حارس نقر مزدوج لكل العمليات المالية (دفع/تمديد/تفاوض/مغادرة/
     * دين/خصم): الاستحواذ متزامن قبل إطلاق coroutine فلا تمر نقرتان.
     */
    private val operationGuard = SingleFlightGuard()

    init {
        // التحميل المحلي لا ينتظر الرفع أبداً: أول انبعاث من Room يعرض
        // الشاشة فوراً، وانبعاثات المزامنة المتلاحقة تُدمج (conflate)
        // وتُعالج خارج الخيط الرئيسي، وتغيّر طوابع المزامنة وحده
        // (serverId/updatedAt/version عند اعتماد نسخة الخادم) لا يعيد
        // حساب الشاشة ولا تركيبها — كان ذلك اهتزازها وحجبها حتى
        // انتهاء الرفع عند التنقل لمدفوعات نزيل آخر.
        combine(
            bookingsRepository.watchById(bookingId)
                .distinctUntilChanged { old, new -> bookingDisplayEquals(old, new) },
            // ✅ (2026-12-13) توجيه المالك: الدفعة الملغاة (is_voided) لا تُعرض
            // ولا تُحتسب في شاشة معالجة المدفوعات — تُصفّى هنا مرة واحدة فلا تصل
            // إلى قسم سجل المدفوعات ولا كشوف الحساب (PDF/واتساب) ولا عدّاداتها.
            // الإجماليات كانت تستثنيها أصلاً داخل BookingFinancials.calculate.
            paymentsRepository.getByBooking(bookingId)
                .map { list -> list.filterNot { it.isVoided } }
                .distinctUntilChanged { old, new -> paymentsDisplayEquals(old, new) },
            // ديون هذا الحجز فقط بمجموعها المتبقي — لا جدول الديون كله،
            // فدين نزيل آخر أو مزامنته لا يعيد تركيب هذه الشاشة.
            debtsRepository.watchByBooking(bookingId)
                .map { debts ->
                    debts.filter { !it.isSettled && it.remainingAmount > 0 }
                        .sumOf { BookingFinancials.wholeAmount(it.remainingAmount) }
                }
                .distinctUntilChanged()
        ) { booking, payments, debtRemaining ->
            Triple(booking, payments, debtRemaining)
        }.conflate().onEach { (booking, payments, debtRemaining) ->
            if (booking == null) {
                _state.value = _state.value.copy(isLoading = false, booking = null)
                return@onEach
            }
            // عند فتح الشاشة: إعادة حساب الحجز الحالي مرة واحدة غير متزامن
            // (نظير Flutter refreshForBookingId(enqueueOutbox: false)) — عرض
            // فقط، لا Outbox. الربط بالـUUID حصراً: يُلتقط UUID الحجز
            // المفتوح هنا ويُتحقق منه عند كل نبضة لاحقة.
            if (openBookingUuid == null && booking.localUuid.isNotBlank()) {
                openBookingUuid = booking.localUuid
                refreshOpenBooking(booking.localUuid)
            }
            // ريال صحيح من المصدر: سعر غرفة كسري مخزّن لا يسرّب كسراً.
            val price = BookingFinancials.wholeAmount(
                roomsRepository.getByNumber(booking.roomNumber)?.price ?: 0.0
            ).coerceAtLeast(0.0)
            val nights = nightsRepository.getByBooking(booking.id)
            val adjustments = if (booking.localUuid.isNotBlank()) {
                nightsRepository.getActiveAdjustments(booking.localUuid)
            } else {
                emptyList()
            }
            // debtRemaining محسوب في التدفق أعلاه باتحاد الربطين.
            // Derived-fields refresh (Dart refreshForBookingId with
            // enqueueOutbox:false) — display-only, لا ينشئ Outbox.
            val summary = withContext(Dispatchers.Default) {
                BookingFinancials.calculate(booking, price, payments, nights, debtRemaining, adjustments = adjustments)
            }
            val checkin = HotelTimeEngine.parseDate(booking.checkinDate)
            val liveNights = if (checkin != null) {
                // Dart `_calculateStay`: خروج فعلي مستقبلي لا يوقف التراكم —
                // الفعّال هو الماضي فقط، وإلا الآن.
                val actualCheckout = HotelTimeEngine.parseDate(booking.actualCheckout)
                val now = System.currentTimeMillis()
                val effective = if (actualCheckout != null && actualCheckout <= now) {
                    actualCheckout
                } else {
                    now
                }
                BookingFinancials.billableNightCount(checkin, effective, nights)
            } else booking.calculatedNights
            val refreshed = booking.copy(
                calculatedNights = liveNights,
                totalDueCached = summary.totalAmount,
                totalPaidCached = summary.paidAmount,
                remainingBalanceCached = summary.remainingAmount,
                isFullyPaid = summary.isFullyPaid
            )
            if (refreshed != booking) {
                bookingsRepository.updateComputedFields(refreshed)
            }
            val next = _state.value.copy(
                isLoading = false,
                booking = refreshed,
                payments = payments,
                nights = nights,
                adjustments = adjustments,
                roomPrice = price,
                debtRemaining = debtRemaining
            )
            // حالة مطابقة لا تُنشر: لا إعادة تركيب بلا تغيير مرئي.
            if (next != _state.value) _state.value = next
        }.catch { error ->
            enqueueMessage(
                "تعذر تحميل بيانات الدفع: ${error.message}",
                MsgTone.INFO
            ) { it.copy(isLoading = false) }
        }.flowOn(Dispatchers.Default).launchIn(viewModelScope)

        // نبضة حدّ اليوم الفندقي 14:01 (HotelDayTicker — نظير
        // hotelDayTickerProvider): إعادة عرض/حساب الحجز المفتوح فقط عند
        // النبضة، بالحساب الحي — لا مسح شامل ولا enqueue.
        var lastHotelDayKey = hotelDayClock.hotelDayKey.value
        hotelDayClock.hotelDayKey.onEach { key ->
            if (key == lastHotelDayKey) return@onEach
            lastHotelDayKey = key
            val openUuid = openBookingUuid
            val current = _state.value.booking
            if (openUuid != null && current != null && current.localUuid == openUuid) {
                _state.value = _state.value.copy(hotelDayBoundaryMillis = HotelTimeEngine.parseDate("$key 14:01:00") ?: 0L)
                refreshOpenBooking(openUuid)
            }
        }.launchIn(viewModelScope)
    }

    /**
     * إعادة حساب الحجز المفتوح (المطابق بـ[uuid]) دون Outbox، غير متزامن.
     * كتابة الكاش/الليالي تُعيد إصدار watchById فيُعاد العرض بالحساب الحي.
     */
    private fun refreshOpenBooking(uuid: String) {
        val current = _state.value.booking
        val targetId = when {
            current != null && current.localUuid == uuid -> current.id
            openBookingUuid == uuid -> bookingId
            else -> return
        }
        viewModelScope.launch {
            try {
                derivedRefresh.refreshForBookingId(targetId, enqueueOutbox = false)
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                // إعادة حساب عرضية: فشلها لا يعطّل الشاشة (الحساب الحي قائم).
                Log.w("BookingPayment", "فشلت إعادة حساب الحقول المشتقة للحجز $targetId", e)
            }
        }
    }

    private fun enqueueMessage(
        text: String,
        tone: MsgTone,
        action: String? = null,
        transform: (BookingPaymentUiState) -> BookingPaymentUiState = { it }
    ) {
        enqueueEvents(
            listOf(BookingPaymentEvent.Message(text, tone, action)),
            transform
        )
    }

    private fun enqueueEvents(
        events: List<BookingPaymentEvent>,
        transform: (BookingPaymentUiState) -> BookingPaymentUiState = { it }
    ) {
        _state.update { current ->
            transform(current).copy(
                events = current.events.enqueueAll(events)
            )
        }
    }

    /** ترتيب ما بعد المغادرة ثابت: الرسالة، واتساب، ثم التنقل مرة واحدة. */
    private fun finishedEvents(
        message: String,
        booking: Booking,
        whatsappMessage: String?
    ): List<BookingPaymentEvent> {
        val phone = BookingFinancials.cleanAndFormatPhone(booking.guestPhone)
        return buildList {
            add(BookingPaymentEvent.Message(message, MsgTone.SUCCESS))
            if (phone.isNotBlank() && !whatsappMessage.isNullOrBlank()) {
                add(BookingPaymentEvent.WhatsApp(phone, whatsappMessage))
            }
            add(BookingPaymentEvent.Finished)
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

    fun consumeReceipt() {
        _state.value = _state.value.copy(receipt = null)
    }

    fun dismissExtensionProposal() {
        if (_state.value.isSaving) return
        _state.value = _state.value.copy(extensionProposal = null)
    }

    fun dismissSurplusChoice() {
        if (_state.value.isSaving) return
        _state.value = _state.value.copy(surplusChoice = null)
    }

    fun dismissNegotiatedRatePrompt() {
        if (_state.value.isSaving) return
        _state.value = _state.value.copy(negotiatedRatePrompt = null)
    }

    /**
     * بوابة كل مسار مالي: حارس أحادي + isSaving مضبوط قبل
     * الإطلاق ومصفَّر في finally دائماً (نجاح/فشل/إلغاء/عودة
     * مبكرة)، فلا حوار حفظ عالق ولا عملية ثانية أثناء الحفظ.
     */
    private fun launchFinancial(block: suspend () -> Unit) {
        if (!operationGuard.tryAcquire()) return
        _state.update { it.copy(isSaving = true) }
        viewModelScope.launch {
            try {
                block()
            } finally {
                _state.update { it.copy(isSaving = false) }
                operationGuard.release()
            }
        }
    }

    fun setAdmin(isAdmin: Boolean) {
        _state.value = _state.value.copy(isAdmin = isAdmin)
    }

    /**
     * Dart `_processPayment` (l.1571-1830). يتحقق من المبلغ ثم إما يعرض
     * إقتراح التمديد التلقائي (عند الفائض) أو يحفظ الدفعة مباشرة.
     * [isPendingBalance] يتخطى فرع التمديد (رصيد معلّق)، و[isCumulativeBalance]
     * الصريح من زر الرصيد التراكمي يتخطى الحوار ويُقبل دائناً حقيقياً.
     */
    fun processPayment(
        amount: Double,
        method: String,
        notes: String?,
        isPendingBalance: Boolean = false,
        revenueType: String = "room",
        isCumulativeBalance: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (_state.value.finished) return
        val booking = _state.value.booking ?: return
        if (amount <= 0) {
            enqueueMessage("يرجى إدخال مبلغ صحيح", MsgTone.INFO)
            return
        }
        if (!BookingFinancials.isWholeAmount(amount)) {
            enqueueMessage("المبلغ يجب أن يكون بدون كسور", MsgTone.INFO)
            return
        }
        launchFinancial {
            try {
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey, hotelDayClock.refresh(),
                    crossingAcknowledged
                )
                check(
                    userSessionManager.currentUser.value
                        ?.canPerform("payments", "create") == true
                ) { "سُحبت صلاحية تسجيل دفعة — راجع مدير النظام" }
                val totals = calculateCurrentTotals()
                if (BookingFinancials.shouldPromptForSurplus(
                        amount, totals.remaining, isPendingBalance, isCumulativeBalance
                    )
                ) {
                    // المبلغ يتجاوز متبقياً موجباً — المستخدم يختار: تفاوض،
                    // تمديد، أو إبقاؤه رصيداً تراكمياً. ما دام المتبقي
                    // صفراً/دائناً تُقبل الدفعة رصيداً بلا حوار مجدداً.
                    val surplus = BookingFinancials.wholeAmount(amount - totals.remaining)
                    _state.value = _state.value.copy(
                        surplusChoice = SurplusChoice(
                            amount, totals.remaining, surplus, method, notes ?: "",
                            revenueType,
                            previewHotelDayKey = hotelDayClock.refresh()
                        )
                    )
                } else {
                    val effectiveNotes = if (isCumulativeBalance) {
                        when {
                            notes.isNullOrBlank() -> "رصيد تراكمي للنزيل"
                            notes.contains("رصيد تراكمي") -> notes
                            else -> "$notes - رصيد تراكمي"
                        }
                    } else {
                        notes
                    }
                    savePayment(
                        booking, amount, method, effectiveNotes,
                        revenueType, isPendingBalance
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                enqueueMessage("تعذّر تسجيل الدفعة: ${e.message}", MsgTone.ERROR)
            }
        }
    }

    /**
     * اختيار «تمديد الإقامة» من حوار معالجة الفائض — الليالي
     * الإضافية بالسعر الحدي المستقبلي ليلةً ليلة لا بمتوسط الليالي
     * الماضية: دفتر [4000,10000] وفائض 8000 ← ليلة واحدة.
     */
    fun chooseExtendStay() {
        if (_state.value.finished) return
        val choice = _state.value.surplusChoice ?: return
        val booking = _state.value.booking ?: return
        // إعادة معاينة لحظة الاختيار بيوم اليوم الحالي: متبقٍّ
        // وفائض طازجان لا لقطة فتح حوار الفائض قبل العبور.
        val summary = _state.value.summary
        val freshRemaining = summary?.remainingAmount ?: choice.remaining
        val freshSurplus = BookingFinancials.wholeAmount(
            choice.amount - freshRemaining
        )
        val extraNights = BookingFinancials.extensionNightsForSurplus(
            booking = booking,
            roomRate = _state.value.roomPrice,
            nights = _state.value.nights,
            startNightIndex = maxOf(summary?.nightsCount ?: 0, summary?.actualNights ?: 0),
            surplus = freshSurplus,
            adjustments = _state.value.adjustments
        )
        if (extraNights == null || extraNights <= 0) {
            // سعر الليلة القادمة صفر (خصم 100% مستمر) أو غير محدد:
            // يبقى الحوار مفتوحاً ليختار الرصيد التراكمي بدل التمديد.
            enqueueMessage(
                "لا يمكن حساب ليالي التمديد بسعر الليلة القادمة — " +
                    "يمكن إبقاء الفائض رصيداً تراكمياً",
                MsgTone.WARN
            )
            return
        }
        _state.value = _state.value.copy(
            surplusChoice = null,
            extensionProposal = ExtensionProposal(
                choice.amount, freshRemaining, freshSurplus, extraNights,
                choice.notes, choice.method, choice.revenueType,
                previewHotelDayKey = hotelDayClock.refresh()
            )
        )
    }

    /**
     * اختيار «إبقاؤه رصيداً تراكمياً» — توجيه المالك: الدفع التراكمي
     * رصيد حقيقي. تُقبل الدفعة كاملة رصيداً دائناً (متبقٍّ سالب
     * موقّع) بلا تمديد ولا تفاوض، وليست رصيداً معلّقاً
     * (`isPendingBalance=false`) فيُحتسب فوراً، ولا يُفرض الحوار
     * مجدداً على دفعات لاحقة ما دام المتبقي دائناً/صفراً
     * ([BookingFinancials.shouldPromptForSurplus]).
     */
    fun chooseKeepAsCumulativeBalance() {
        if (_state.value.finished) return
        val choice = _state.value.surplusChoice ?: return
        val booking = _state.value.booking ?: return
        launchFinancial {
            try {
                val notes = when {
                    choice.notes.isBlank() -> "رصيد تراكمي للنزيل"
                    choice.notes.contains("رصيد تراكمي") -> choice.notes
                    else -> "${choice.notes} - رصيد تراكمي"
                }
                savePayment(
                    booking, choice.amount, choice.method, notes,
                    choice.revenueType, isPendingBalance = false
                )
                _state.update { it.copy(surplusChoice = null) }
            } catch (e: Exception) {
                enqueueMessage("تعذّر تسجيل الدفعة: ${e.message}", MsgTone.ERROR)
            }
        }
    }

    /**
     * اختيار «التفاوض على سعر الغرفة» — يفتح حوار إدخال الزيادة لكل ليلة
     * مع معاينة لحظية بالسعر الفعلي الصافي لليلة (بعد الخصم الكلي/
     * الليلي والزيادة) لا بسعر الغرفة الخام.
     */
    fun chooseNegotiateRate() {
        if (_state.value.finished) return
        if (userSessionManager.currentUser.value?.canDiscountPayments != true) {
            enqueueMessage(
                "ليست لديك صلاحية التفاوض على السعر — " +
                    "صلاحية الخصم أو المدير فقط",
                MsgTone.ERROR_DARK
            )
            return
        }
        val choice = _state.value.surplusChoice ?: return
        val booking = _state.value.booking ?: return
        val summary = _state.value.summary
        val nightsCount = summary?.nightsCount ?: 0
        if (summary == null || nightsCount <= 0) {
            enqueueMessage("لا يمكن التفاوض — الليالي غير محسوبة", MsgTone.WARN) {
                it.copy(surplusChoice = null)
            }
            return
        }
        viewModelScope.launch {
            // ✅ حرس الحالة: التفاوض للحجوزات النشطة غير المسجَّل مغادرتها فقط
            // (Dart l.2273-2283).
            if (!booking.actualCheckout.isNullOrBlank() || !StatusUtils.isBookingActive(booking.status)) {
                enqueueMessage(
                    "لا يمكن التفاوض على سعر الغرفة — الحجز غير نشط أو مسجّل مغادرته",
                    MsgTone.WARN
                ) { it.copy(surplusChoice = null) }
                return@launch
            }
            _state.value = _state.value.copy(
                surplusChoice = null,
                negotiatedRatePrompt = NegotiatedRatePrompt(
                    amount = choice.amount,
                    method = choice.method,
                    notes = choice.notes,
                    remaining = choice.remaining,
                    stayTotal = summary.totalAmount,
                    nightsCount = nightsCount,
                    // فعلي صافي صحيح: إجمالي 15000/ليلتين = 7500 لا 10000 خام.
                    effectiveNightlyRate = BookingFinancials.wholeAverage(
                        summary.totalAmount, nightsCount
                    ),
                    checkinHotelDay = HotelTimeEngine.parseDate(booking.checkinDate)
                        ?.let { HotelTimeEngine.hotelDayKey(it) }.orEmpty(),
                    todayHotelDay = hotelDayClock.refresh(),
                    hasLegacyDiscount = booking.discount > 0,
                    hasOverlappingSurcharge =
                        com.marina.marina.domain.util.GuestSettlementEngine
                            .overlaps(_state.value.adjustments)
                            .isNotEmpty()
                )
            )
        }
    }

    /**
     * تأكيد «اعتماد السعر الجديد والدفع» — يطبّق الزيادة التفاوضية ثم يسجّل
     * الدفعة بالمبلغ الأصلي (Dart l.1832-1847 → `GuestPriceAdjustmentService.negotiate`
     * قبل إنشاء الدفعة، كلاهما في معاملة واحدة منطقياً هنا أيضاً).
     */
    fun confirmNegotiatedRateAndPay(
        increasePerNight: Int,
        effectiveHotelDay: String? = null,
        reason: String? = null,
        overlapAcknowledged: Boolean = false,
        legacyAcknowledged: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (_state.value.finished) return
        val prompt = _state.value.negotiatedRatePrompt ?: return
        val booking = _state.value.booking ?: return
        launchFinancial {
            try {
                // ذرياً: الزيادة والدفعة معاً أو لا شيء — فشل الدفعة لا
                // يترك زيادة مطبقة تُضاعف عند إعادة المحاولة.
                financeOperations.negotiateAndPay(
                    bookingId = booking.id,
                    increasePerNight = increasePerNight,
                    user = userSessionManager.currentUser.value,
                    reason = reason,
                    payment = paymentFor(
                        booking, prompt.amount, prompt.method,
                        prompt.notes.ifBlank { null }, "room", false
                    ).copy(localUuid = pendingNegotiatedPaymentUuid.get()),
                    effectiveHotelDay = effectiveHotelDay,
                    overlapAcknowledged = overlapAcknowledged,
                    legacyAcknowledged = legacyAcknowledged,
                    previewHotelDayKey = previewHotelDayKey
                        ?: prompt.todayHotelDay,
                    crossingAcknowledged = crossingAcknowledged
                )
                pendingNegotiatedPaymentUuid.consume()
                _state.update { it.copy(negotiatedRatePrompt = null) }
                emitPaymentSuccess(booking, prompt.amount, prompt.method, notes = prompt.notes)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // رفض الالتزام (عبور/صلاحية) يعيد الحوار بإدخاله
                // محفوظاً في الشاشة عبر إعادة فتح المعاينة نفسها.
                enqueueMessage("تعذّر اعتماد السعر الجديد: ${e.message}", MsgTone.ERROR) {
                    it.copy(
                        negotiatedRatePrompt = prompt.copy(
                            todayHotelDay = hotelDayClock.refresh(),
                            draftIncreaseText = increasePerNight.toString(),
                            draftEffectiveDay = effectiveHotelDay ?: "",
                            draftReason = reason ?: "",
                            draftOverlapAcknowledged =
                                overlapAcknowledged,
                            draftLegacyAcknowledged = legacyAcknowledged
                        )
                    )
                }
            }
        }
    }

    /** تأكيد حوار «تسجيل دفعة مع تمديد» — تمديد + دفعة (Dart l.1698-1767). */
    fun confirmExtensionAndPay(
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (_state.value.finished) return
        val proposal = _state.value.extensionProposal ?: return
        val booking = _state.value.booking ?: return
        launchFinancial {
            try {
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey ?: proposal.previewHotelDayKey,
                    hotelDayClock.refresh(), crossingAcknowledged
                )
                check(
                    userSessionManager.currentUser.value
                        ?.canPerform("payments", "create") == true
                ) { "ليست لديك صلاحية تسجيل دفعة — راجع مدير النظام" }
                // إعادة معاينة الالتزام: ليالي التمديد بالمتبقي
                // الطازج؛ اختلافها عن المعروض يعيد الحوار محدثاً
                // بدل تنفيذ معاينة يوم سابق.
                val summary = _state.value.summary
                val freshRemaining = summary?.remainingAmount
                    ?: proposal.remaining
                val freshSurplus = BookingFinancials.wholeAmount(
                    proposal.amount - freshRemaining
                )
                val freshExtraNights =
                    BookingFinancials.extensionNightsForSurplus(
                        booking = booking,
                        roomRate = _state.value.roomPrice,
                        nights = _state.value.nights,
                        startNightIndex = maxOf(
                            summary?.nightsCount ?: 0,
                            summary?.actualNights ?: 0
                        ),
                        surplus = freshSurplus,
                        adjustments = _state.value.adjustments
                    )
                if (freshExtraNights == null ||
                    freshExtraNights != proposal.extraNights ||
                    freshRemaining != proposal.remaining
                ) {
                    _state.value = _state.value.copy(
                        extensionProposal = proposal.copy(
                            remaining = freshRemaining,
                            surplus = freshSurplus,
                            extraNights = freshExtraNights
                                ?: proposal.extraNights,
                            previewHotelDayKey = hotelDayClock.refresh()
                        )
                    )
                    enqueueMessage(
                        "تغيّرت معاينة التمديد باليوم الفندقي الحالي — " +
                            "راجع الليالي الجديدة وأعد التأكيد",
                        MsgTone.WARN
                    )
                    return@launchFinancial
                }
                val extraNights = proposal.extraNights
                val nightsWord = if (extraNights == 1) "ليلة" else "ليالي"
                // Dart l.1698-1704: (checkoutDate ?? now + 1 day) + extraNights.
                val baseCheckout = HotelTimeEngine.parseDate(booking.checkoutDate)
                    ?: (System.currentTimeMillis() + 24L * 3600 * 1000)
                // إضافة أيام بتوقيت عدن حصراً لا منطقة الجهاز.
                val newCheckout = HotelTimeEngine.addHotelDays(
                    baseCheckout, extraNights
                )
                val updated = booking.copy(
                    checkoutDate = HotelTimeEngine.formatIso(newCheckout),
                    expectedNights = booking.expectedNights + extraNights,
                    notes = (booking.notes?.let { "$it\n" } ?: "") +
                        "تمديد تلقائي: $extraNights $nightsWord"
                )
                // ذرياً: التمديد والدفعة معاً أو لا شيء.
                financeOperations.extendAndPay(
                    updated,
                    paymentFor(
                        updated, proposal.amount, proposal.method,
                        proposal.notes.ifBlank { null },
                        proposal.revenueType, false
                    ).copy(localUuid = pendingExtensionPaymentUuid.get()),
                    previewHotelDayKey = previewHotelDayKey
                        ?: proposal.previewHotelDayKey,
                    crossingAcknowledged = crossingAcknowledged
                )
                pendingExtensionPaymentUuid.consume()
                _state.update { it.copy(extensionProposal = null) }
                emitPaymentSuccess(updated, proposal.amount, proposal.method, notes = proposal.notes)
            } catch (e: Exception) {
                enqueueMessage("تعذّر تسجيل الدفعة: ${e.message}", MsgTone.ERROR) {
                    it.copy(
                        extensionProposal = proposal.copy(
                            previewHotelDayKey = hotelDayClock.refresh()
                        )
                    )
                }
            }
        }
    }

    /** حارس مغادرة: bookings.checkout الصريح أو bookings.update الفعلي أو المدير. */
    private fun rejectCheckout(): Boolean {
        if (userSessionManager.currentUser.value?.canCheckoutBookings == true) return false
        enqueueMessage(
            "ليست لديك صلاحية تسجيل المغادرة — راجع مدير النظام",
            MsgTone.ERROR_DARK
        )
        return true
    }

    /**
     * Dart `_processCheckout` (l.2715-2795) — ببوابة [rejectCheckout].
     * قرار المالك: الرصيد الدائن يُرد نقداً عند المغادرة — حركة سالبة
     * مرتبطة بالحجز تُصفّر الرصيد وتخصم من مقبوضات الصندوق، ذرياً مع
     * الإكمال وتحرير الغرفة، وبمنع رد مزدوج داخل المعاملة.
     */
    fun completeCheckout(
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false,
        checkoutAtMillis: Long? = null
    ) {
        if (_state.value.finished) return
        if (rejectCheckout()) return
        // مغادرة فعلية بتاريخ مستقبلي تُرفض لا تُقصّ صامتاً إلى الآن.
        if (checkoutAtMillis != null &&
            isFutureCheckoutMillis(checkoutAtMillis, hotelDayClock.nowMillis())
        ) {
            enqueueMessage(
                "لا يمكن تسجيل مغادرة بتاريخ مستقبلي — اختر وقت المغادرة الفعلي",
                MsgTone.ERROR_DARK
            )
            return
        }
        val booking = _state.value.booking ?: return
        launchFinancial {
            try {
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey, hotelDayClock.refresh(),
                    crossingAcknowledged
                )
                check(
                    userSessionManager.currentUser.value
                        ?.canCheckoutBookings == true
                ) { "سُحبت صلاحية تسجيل المغادرة — راجع مدير النظام" }
                val effectiveCheckout = checkoutAtMillis ?: hotelDayClock.nowMillis()
                val checkin = HotelTimeEngine.parseDate(booking.checkinDate) ?: effectiveCheckout
                val boundedCheckout = if (effectiveCheckout > checkin) {
                    effectiveCheckout
                } else {
                    checkin + 60_000L
                }
                val finalNights = BookingFinancials.billableNightCount(
                    checkin, boundedCheckout, _state.value.nights
                )
                val summary = _state.value.summary
                val credit = BookingFinancials.wholeAmount(summary?.creditAmount ?: 0.0)
                // قالب الرد والمستحق يُمرَّران دائماً ولو رصيد الشاشة
                // صفراً: مغادرة رجعية بعد دفع مسبق كامل تلغي ليلة
                // زائدة داخل المعاملة فيصير الرصيد دائناً هناك،
                // وإعادة الحساب داخلها تنشئ حركة الرد بالمبلغ
                // الطازج — حجب القالب عند صفر الشاشة كان يترك مال
                // النزيل بلا رد.
                val result = financeOperations.checkout(
                    updatedBooking = booking.copy(
                        status = "مكتمل",
                        actualCheckout = HotelTimeEngine.formatIso(boundedCheckout),
                        calculatedNights = finalNights
                    ),
                    refundPayment = paymentFor(
                        booking, -credit, "نقدي",
                        "رد نقدي عند المغادرة - رصيد دائن للنزيل",
                        "room", false
                    ),
                    totalDueAtCheckout = summary?.totalAmount
                )
                enqueueEvents(
                    finishedEvents(
                        message = if (result.refundAmount > 0) {
                            "تم تسجيل المغادرة ورد ${CurrencyFormatter.formatAmount(result.refundAmount)} " +
                                "ريال نقداً للنزيل وتحرير الغرفة"
                        } else {
                            "تم تسجيل المغادرة بنجاح وتحرير الغرفة"
                        },
                        booking = booking,
                        whatsappMessage = if (result.refundAmount > 0) {
                            buildRefundWhatsAppMessage(result.refundAmount, null)
                        } else null
                    )
                ) { it.copy(finished = true) }
            } catch (e: Exception) {
                enqueueMessage("فشل تسجيل المغادرة: ${e.message}", MsgTone.ERROR_DARK)
            }
        }
    }

    /**
     * Dart `_processEarlyCheckout` (l.2255-2358): الحجز → مكتمل، المردود
     * يُسجّل كدفعة سالبة، وتُحرَّر الغرفة.
     */
    fun processEarlyCheckout(
        refundAmount: Double, unusedNights: Int, actualNights: Int,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (_state.value.finished) return
        if (rejectCheckout()) return
        val booking = _state.value.booking ?: return
        launchFinancial {
            try {
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey, hotelDayClock.refresh(),
                    crossingAcknowledged
                )
                check(
                    userSessionManager.currentUser.value
                        ?.canCheckoutBookings == true
                ) { "سُحبت صلاحية تسجيل المغادرة — راجع مدير النظام" }
                val now = hotelDayClock.nowMillis()
                val nightsWord = if (unusedNights == 1) "ليلة" else "ليالي"
                val refund = if (refundAmount > 0) BookingFinancials.wholeAmount(refundAmount) else 0.0
                // ذرياً: الإكمال والمردود وتحرير الغرفة معاً أو لا شيء —
                // فشل المردود لا يترك مغادرة بلا مردود تُضاعف عند الإعادة.
                // القالب والمستحق دائماً ولو المردود المتوقع صفراً:
                // إعادة الحساب داخل المعاملة تنشئ الحركة متى صار
                // الرصيد دائناً بعد إلغاء الليالي الزائدة.
                val result = financeOperations.checkout(
                    updatedBooking = booking.copy(
                        status = "مكتمل",
                        actualCheckout = HotelTimeEngine.formatIso(now),
                        calculatedNights = actualNights
                    ),
                    refundPayment = paymentFor(
                        booking, -refund, "نقدي",
                        "مردود مغادرة مبكرة - $unusedNights $nightsWord غير مستخدمة",
                        "room", false
                    ),
                    // تكلفة الليالي المستخدمة = المدفوع − المردود؛ إعادة
                    // الحساب داخل المعاملة ترفض أي تقادم في المدفوعات.
                    totalDueAtCheckout = BookingFinancials.wholeAmount(
                        (_state.value.summary?.paidAmount ?: refund) - refund
                    )
                )
                enqueueEvents(
                    finishedEvents(
                        message = if (result.refundAmount > 0) {
                            "تم تسجيل مغادرة مبكرة — المردود: " +
                                "${CurrencyFormatter.formatAmount(result.refundAmount)} ($unusedNights $nightsWord)"
                        } else {
                            "تم تسجيل المغادرة بنجاح وتحرير الغرفة"
                        },
                        booking = booking,
                        whatsappMessage = if (result.refundAmount > 0) {
                            buildRefundWhatsAppMessage(result.refundAmount, unusedNights)
                        } else null
                    )
                ) { it.copy(finished = true) }
            } catch (e: Exception) {
                enqueueMessage(
                    "فشل تسجيل المغادرة المبكرة: ${e.message}",
                    MsgTone.ERROR_DARK
                )
            }
        }
    }

    /** Dart `_processCancelTodayPayments` — إلغاء (void) جماعي لمدفوعات
     *  اليوم الفندقي الحالي فقط (حدّ 14:01 Asia/Aden)، ببوابة
     *  [AuthUser.canVoidPayments]: مفتاح payments.void الصريح أو الدور
     *  الإداري القديم أو المدير (نفس حارس الشاشة والمستودع). */
    fun cancelTodayPayments(
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (_state.value.finished) return
        launchFinancial {
            try {
                if (userSessionManager.currentUser.value?.canVoidPayments != true) {
                    enqueueMessage(
                        "ليست لديك صلاحية إلغاء دفعة — راجع مدير النظام",
                        MsgTone.ERROR_DARK
                    )
                    return@launchFinancial
                }
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey, hotelDayClock.refresh(),
                    crossingAcknowledged
                )
                val hotelDay = hotelDayClock.refresh()
                // بمفتاح اليوم الفندقي المحلول لا ببادئة التاريخ التقويمي:
                // دفعة 10:00 صباحاً بلا مفتاح ليومها الفندقي السابق.
                val todays = BookingFinancials.paymentsForHotelDay(
                    _state.value.payments, hotelDay
                ).filter { it.amount > 0 }
                if (todays.isEmpty()) {
                    enqueueMessage("لا توجد دفعات اليوم", MsgTone.INFO)
                    return@launchFinancial
                }
                todays.forEach {
                    paymentsRepository.softDelete(it.id, "دفعة يوم فندقي محتسبة بالخطأ")
                }
                enqueueMessage("تم إلغاء ${todays.size} دفعة بنجاح", MsgTone.SUCCESS)
            } catch (e: Exception) {
                enqueueMessage("فشل إلغاء الدفعات: ${e.message}", MsgTone.ERROR_DARK)
            }
        }
    }

    /**
     * Dart `_createDebtFromRemainingBalance` (l.2400-2511) — ببوابة
     * `debts.create` نفسها التي تحكم إضافة دين من شاشة الديون، فلا
     * إنشاء دين من المدفوعات لمن لا يملك دخول الديون/إضافتها.
     */
    fun createDebtFromRemainingBalance(
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (_state.value.finished) return
        if (userSessionManager.currentUser.value?.canPerform("debts", "create") != true) {
            enqueueMessage(
                "ليست لديك صلاحية إنشاء دين — راجع مدير النظام",
                MsgTone.ERROR_DARK
            )
            return
        }
        val booking = _state.value.booking ?: return
        launchFinancial {
            try {
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey, hotelDayClock.refresh(),
                    crossingAcknowledged
                )
                check(
                    userSessionManager.currentUser.value
                        ?.canPerform("debts", "create") == true
                ) { "ليست لديك صلاحية إنشاء دين — راجع مدير النظام" }
                // متبقٍّ طازج من قاعدة البيانات لا من حالة الشاشة،
                // وإنشاء بلا تكرار داخل معاملة المستودع.
                val remaining = calculateCurrentTotals().remaining
                if (remaining <= 0) {
                    enqueueMessage("لا يوجد مبلغ متبقٍّ لإنشاء دين", MsgTone.INFO)
                    return@launchFinancial
                }
                val nowIso = HotelTimeEngine.formatIso(hotelDayClock.nowMillis())
                val result = debtsRepository.insertFromRemaining(
                    Debt(
                        bookingLocalId = booking.id,
                        bookingUuidCache = booking.localUuid.ifBlank { null },
                        guestName = booking.guestName,
                        checkinDate = booking.checkinDate,
                        checkoutDate = booking.actualCheckout ?: booking.checkoutDate ?: nowIso,
                        dateRecorded = nowIso,
                        debtReason = "مبلغ متبقي من إقامة - غرفة ${booking.roomNumber}",
                        totalAmount = remaining,
                        paidAmount = 0.0,
                        remainingAmount = remaining,
                        paymentDate = nowIso,
                        isSettled = false,
                        note = "تم إنشاء هذا الدين تلقائياً من شاشة المدفوعات " +
                            "عند وجود مبلغ متبقي لدى النزيل."
                    ),
                    bookingRemaining = remaining
                )
                if (result.created) {
                    enqueueMessage(
                        "✅ تم إنشاء دين بقيمة ${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(result.createdAmount))} " +
                            "وإضافته إلى قائمة الديون",
                        MsgTone.WARN,
                        action = "عرض الديون"
                    )
                } else {
                    enqueueMessage(
                        "يوجد دين قائم يغطي المتبقي (${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(result.alreadyCoveredAmount))}) — لم يُنشأ دين مكرر",
                        MsgTone.INFO,
                        action = "عرض الديون"
                    )
                }
            } catch (e: Exception) {
                enqueueMessage("فشل إنشاء الدين: ${e.message}", MsgTone.ERROR)
            }
        }
    }

    /**
     * خصم مبلغ من شاشة الدفع كتعديل مؤرخ عبر خدمة التسوية نفسها
     * لا خصم إرثي جديد ولا تحويل صامت لقائم: صلاحية خصم أو مدير
     * كامل، سبب إلزامي، معاينة في الحوار، تدقيق قبل/بعد وحارس
     * لا ليلة مجانية داخل الخدمة.
     */
    fun applyAdminDiscount(
        amount: Double,
        reason: String? = null,
        overlapAcknowledged: Boolean = false,
        legacyAcknowledged: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (_state.value.finished) return
        val user = userSessionManager.currentUser.value
        if (user?.canDiscountPayments != true) {
            enqueueMessage(
                "ليست لديك صلاحية الخصم — راجع مدير النظام",
                MsgTone.ERROR_DARK
            )
            return
        }
        if (reason.isNullOrBlank()) {
            enqueueMessage("⚠️ سبب الخصم إلزامي", MsgTone.ERROR)
            return
        }
        val booking = _state.value.booking ?: return
        val summary = _state.value.summary ?: return
        if (!BookingFinancials.isWholeAmount(amount)) {
            enqueueMessage("⚠️ مبلغ الخصم يجب أن يكون بدون كسور", MsgTone.ERROR)
            return
        }
        if (amount <= 0) {
            enqueueMessage("⚠️ المبلغ غير صالح", MsgTone.ERROR)
            return
        }
        if (amount > summary.remainingAmount) {
            enqueueMessage(
                "⚠️ مبلغ الخصم يتجاوز المتبقي (${CurrencyFormatter.formatAmount(summary.displayRemainingAmount)})",
                MsgTone.ERROR
            )
            return
        }
        val maxDiscount = BookingFinancials.maxAdditionalAdminDiscount(
            summary, _state.value.nights
        )
        if (amount > maxDiscount) {
            enqueueMessage(
                "⚠️ قاعدة الفندق: لا ليالٍ مجانية — أقصى خصم إضافي " +
                    "${CurrencyFormatter.formatAmount(maxDiscount)} ريال " +
                    "(يبقى ريال واحد على الأقل لكل ليلة)",
                MsgTone.ERROR
            )
            return
        }
        launchFinancial {
            try {
                guestPriceAdjustmentService.addSettlementDiscount(
                    bookingId = booking.id,
                    amount = amount.toLong(),
                    reason = reason,
                    user = user,
                    overlapAcknowledged = overlapAcknowledged,
                    legacyAcknowledged = legacyAcknowledged,
                    previewHotelDayKey = previewHotelDayKey,
                    crossingAcknowledged = crossingAcknowledged
                )
                enqueueMessage(
                    "✅ تم خصم ${CurrencyFormatter.formatAmount(amount)} " +
                        "كتعديل مؤرخ على الليالي المنقضية. المتبقي " +
                        "الجديد: ${CurrencyFormatter.formatAmount(BookingFinancials.remainingAfterPayment(summary.remainingAmount, amount).coerceAtLeast(0.0))}",
                    MsgTone.SUCCESS
                )
            } catch (e: Exception) {
                enqueueMessage("فشل تطبيق الخصم: ${e.message}", MsgTone.ERROR)
            }
        }
    }

    /** Dart `_buildAccountStatementMessage` (l.3607-3702) — WhatsApp كشف حساب. */
    fun buildAccountStatement(): String? {
        val booking = _state.value.booking ?: return null
        val summary = _state.value.summary ?: return null
        val sb = StringBuilder()
        sb.append("كشف حساب - MARINA HOTEL\n")
        sb.append("━━━━━━━━━━━\n")
        sb.append("العميل: ${booking.guestName}\n")
        val checkinDate = HotelTimeEngine.parseDate(booking.checkinDate)
        sb.append(
            "الغرفة: ${booking.roomNumber} | ${summary.nightsCount} ليلة | الوصول: " +
                (checkinDate?.let { HotelTimeEngine.formatDisplayDateOnly(it) } ?: "—") + "\n"
        )
        val checkoutText = HotelTimeEngine.parseDate(booking.actualCheckout ?: booking.checkoutDate)
            ?.let { HotelTimeEngine.formatDisplayDateOnly(it) } ?: "لم يحدد"
        sb.append("المغادرة: $checkoutText\n")
        sb.append("━━━━━━━━━━━\n")
        sb.append("الإجمالي: ${CurrencyFormatter.formatAmount(summary.totalAmount)} ريال\n")
        // التخفيض/الزيادة لكل المستخدمين بلا استثناء.
        if (booking.discount > 0) {
            val unit = if (booking.discountType == "per_night") "/ليلة" else ""
            sb.append("الخصم: -${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(booking.discount))} ريال$unit\n")
        }
        if (summary.totalDiscount > 0) {
            sb.append("إجمالي التخفيض: -${CurrencyFormatter.formatAmount(summary.totalDiscount)} ريال\n")
        }
        if (summary.totalSurcharge > 0) {
            sb.append("إجمالي الزيادة: +${CurrencyFormatter.formatAmount(summary.totalSurcharge)} ريال\n")
        }
        sb.append("المدفوع: ${CurrencyFormatter.formatAmount(summary.paidAmount)} ريال\n")
        sb.append("المتبقي: ${CurrencyFormatter.formatAmount(summary.displayRemainingAmount)} ريال\n")
        if (summary.creditAmount > 0) {
            sb.append("رصيد دائن للنزيل: ${CurrencyFormatter.formatAmount(summary.creditAmount)} ريال\n")
        }
        sb.append("الحالة: ${if (summary.isFullyPaid) "مكتمل ✓" else "دفع جزئي"}\n")
        sb.append("━━━━━━━━━━━\n")
        val sorted = _state.value.payments.sortedBy { it.paymentDate }
        if (sorted.isNotEmpty()) {
            sb.append("سجل المدفوعات المفصّل (${sorted.size}):\n")
            sorted.forEachIndexed { index, p ->
                if (sb.length > 950) {
                    val remainingCount = sorted.size - index
                    if (remainingCount > 0) sb.append("+ $remainingCount دفعات أخرى...\n")
                    return@forEachIndexed
                }
                sb.append(
                    "${index + 1}. ${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(p.amount))} ريال | " +
                        "${p.paymentMethod} | ${p.paymentDate.take(16).replace("T", " ")}\n"
                )
            }
            if (sb.length < 970) {
                sb.append("إجمالي المدفوع: ${CurrencyFormatter.formatAmount(summary.paidAmount)} ريال\n")
            }
        }
        if (_state.value.debtRemaining > 0 && sb.length < 960) {
            sb.append("━━━━━━━━━━━\n")
            sb.append("ديون سابقة: ${CurrencyFormatter.formatAmount(_state.value.debtRemaining)} ريال\n")
        }
        if (sb.length < 980) {
            sb.append("━━━━━━━━━━━\n")
            sb.append("مارينا هوتل | 9677734587456\n")
        }
        var msg = sb.toString()
        if (msg.length > 1000) msg = msg.substring(0, 997) + "..."
        return msg
    }

    fun buildPaymentWhatsAppMessage(amount: Double, remaining: Double): String? {
        val booking = _state.value.booking ?: return null
        val remainingWhole = BookingFinancials.wholeAmount(remaining)
        val balanceLine = if (remainingWhole < 0) {
            "رصيدك الدائن لدينا: ${CurrencyFormatter.formatAmount(-remainingWhole)} ريال"
        } else {
            "المبلغ المتبقي: ${CurrencyFormatter.formatAmount(remainingWhole)} ريال"
        }
        return "عزيزي ${booking.guestName}\n" +
            "تم استلام دفعتك بقيمة ${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(amount))} ريال\n" +
            "رقم الغرفة: ${booking.roomNumber}\n" +
            "$balanceLine\n" +
            "شكراً لاختيارك فندق مارينا\n" +
            "للاستفسار: 9677734587456"
    }

    // -------------------------------------------------------------------------

    /** رسالة واتساب تأكيد المردود — Dart `_sendRefundConfirmation` (l.2361-2398). */
    private fun buildRefundWhatsAppMessage(refundAmount: Double, unusedNights: Int?): String? {
        val booking = _state.value.booking ?: return null
        val nightsWord = if (unusedNights == 1) "ليلة" else "ليالي"
        val opening = if (unusedNights != null) {
            "عزيزي ${booking.guestName}، تم تسجيل مغادرتكم المبكرة\n"
        } else {
            "عزيزي ${booking.guestName}، تم تسجيل مغادرتكم ورد رصيدكم الدائن نقداً\n"
        }
        val unusedLine = if (unusedNights != null) {
            "عدد الليالي غير المستخدمة: $unusedNights $nightsWord\n"
        } else ""
        return opening +
            "رقم الغرفة: ${booking.roomNumber}\n" +
            "مبلغ المردود: ${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(refundAmount))} ريال\n" +
            unusedLine +
            "شكراً لاختيارك فندق مارينا\n" +
            "للاستفسار: 9677734587456"
    }

    /**
     * يُدرج الدفعة ويثبّت الإيصال والرسائل — Dart نهاية `_processPayment`
     * (l.1768-1825): سناك-بار + إيصال + رسالة واتساب.
     */
    private fun paymentFor(
        booking: Booking,
        amount: Double,
        method: String,
        notes: String?,
        revenueType: String,
        isPendingBalance: Boolean
    ): Payment = Payment(
        bookingLocalId = booking.id,
        roomNumber = booking.roomNumber,
        // التخزين بريال صحيح دائماً (الإدخال الكسري مرفوض قبل هنا).
        amount = BookingFinancials.wholeAmount(amount),
        paymentMethod = method,
        revenueType = revenueType,
        notes = notes?.takeIf { it.isNotBlank() },
        isPendingBalance = isPendingBalance
    )

    private suspend fun savePayment(
        booking: Booking,
        amount: Double,
        method: String,
        notes: String?,
        revenueType: String,
        isPendingBalance: Boolean,
        emitUi: Boolean = true
    ) {
        // هوية ثابتة للطلب: إعادة المحاولة بعد ضياع حدث النجاح تعيد الدفعة
        // نفسها ولا تنشئ دفعة ثانية (PendingRecordUuid).
        val paymentId = paymentsRepository.insert(
            paymentFor(booking, amount, method, notes, revenueType, isPendingBalance)
                .copy(localUuid = pendingPaymentUuid.get())
        )
        pendingPaymentUuid.consume()
        if (!emitUi) return
        emitPaymentSuccess(booking, amount, method, paymentId = paymentId, notes = notes)
    }

    /** إيصال/رسالة نجاح دفعة سُجلت فعلاً (مباشرة أو ضمن عملية ذرية). */
    private suspend fun emitPaymentSuccess(
        booking: Booking,
        amount: Double,
        method: String,
        paymentId: Long? = null,
        notes: String? = null
    ) {
        // متبقٍّ موقّع: الرصيد التراكمي الدائن يظهر سالباً لا صفراً.
        val remaining = BookingFinancials.wholeAmount(calculateCurrentTotals().remaining)
        val phone = BookingFinancials.cleanAndFormatPhone(booking.guestPhone)
        val whatsappMessage = if (phone.isNotBlank()) {
            buildPaymentWhatsAppMessage(amount, remaining)
        } else null
        enqueueEvents(
            buildList {
                add(
                    BookingPaymentEvent.Message(
                        "تم حفظ الدفعة محلياً بقيمة ${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(amount))}",
                        MsgTone.INFO
                    )
                )
                if (phone.isNotBlank() && !whatsappMessage.isNullOrBlank()) {
                    add(BookingPaymentEvent.WhatsApp(phone, whatsappMessage))
                }
            }
        ) {
            it.copy(
                isSaving = false,
                receipt = PaymentReceiptUi(
                    amount = BookingFinancials.wholeAmount(amount),
                    methodLabel = PayMethodUi.fromDb(method).label,
                    remaining = remaining,
                    paymentId = paymentId,
                    notes = notes?.takeIf { note -> note.isNotBlank() },
                    receivedBy = userSessionManager.currentUser.value?.name,
                    paymentDateText = HotelTimeEngine.formatIso(
                        System.currentTimeMillis()
                    )
                )
            )
        }
    }

    /** Dart `_calculateCurrentTotals` (l.1492-1569). */
    private suspend fun calculateCurrentTotals(): PaymentTotals {
        val booking = _state.value.booking ?: return PaymentTotals(0.0, 0.0)
        val rate = _state.value.roomPrice
        val payments = paymentsRepository.getByBookingOnce(booking.id)
        val nights = nightsRepository.getByBooking(booking.id)
        val adjustments = if (booking.localUuid.isNotBlank()) {
            nightsRepository.getActiveAdjustments(booking.localUuid)
        } else {
            emptyList()
        }
        val summary = BookingFinancials.calculate(
            booking, rate, payments, nights, adjustments = adjustments
        )
        return PaymentTotals(summary.totalAmount, summary.remainingAmount)
    }

    // Repositories enqueue durable outbox mutations before returning. The
    // application-owned AutoSyncEngine handles upload/retry independently of
    // this screen. Do not await network sync before showing a local receipt.
}
