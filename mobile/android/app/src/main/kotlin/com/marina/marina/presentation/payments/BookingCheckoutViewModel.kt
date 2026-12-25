package com.marina.marina.presentation.payments

import android.util.Log
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.repository.BookingDerivedRefreshService
import com.marina.marina.data.repository.BookingFinanceOperations
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.repository.BookingNightsRepository
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelDayTicker
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.SingleFlightGuard
import com.marina.marina.presentation.common.UiEventQueue
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

sealed interface BookingCheckoutEvent {
    data class Message(val text: String, val isError: Boolean = false) :
        BookingCheckoutEvent
    data object CheckedOut : BookingCheckoutEvent
}

/**
 * دفع الحجز — 1:1 port of `booking_checkout_screen.dart` (build l.188-260):
 * expected/actual nights via `nightsWithCutoff`, the per-night ledger
 * preferred only when it passes the Dart integrity guard (otherwise the
 * per-night-discount fallback formula), paid excluding voided **and**
 * pending-balance payments, a signed remaining balance (negative = guest
 * credit), payments loaded live, and the hard completion gate.
 */
data class CheckoutUiState(
    val isLoading: Boolean = true,
    val booking: Booking? = null,
    val nights: List<BookingNight> = emptyList(),
    /** تعديلات السعر النشطة (booking_price_adjustments) — للاحتياطي عند غياب دفتر نظيف. */
    val adjustments: List<BookingPriceAdjustment> = emptyList(),
    val payments: List<Payment> = emptyList(),
    val roomPrice: Double = 0.0,
    val isProcessing: Boolean = false,
    /** حالة إتمام دائمة تمنع تكرار العملية أثناء عرض رسالة النجاح. */
    val checkedOut: Boolean = false,
    val events: UiEventQueue<BookingCheckoutEvent> = UiEventQueue(),
    /** آخر حدّ 14:01 بثّه HotelDayTicker — تغيّره يجبر إعادة العرض والحساب الحي. */
    val hotelDayBoundaryMillis: Long = 0L
) {
    val expectedNights: Int
        get() = booking?.let { b ->
            if (b.expectedNights > 0) b.expectedNights else {
                val checkin = HotelTimeEngine.parseDate(b.checkinDate)
                val planned = HotelTimeEngine.parseDate(b.checkoutDate)
                if (checkin != null) HotelTimeEngine.nightsWithCutoff(checkin, planned) else 1
            }
        } ?: 1

    val actualNights: Int
        get() = booking?.let { b ->
            val checkin = HotelTimeEngine.parseDate(b.checkinDate) ?: return@let expectedNights
            val effective = HotelTimeEngine.parseDate(b.actualCheckout)
                ?: System.currentTimeMillis()
            HotelTimeEngine.nightsWithCutoff(checkin, effective)
        } ?: expectedNights

    /** Dart `nightsAreClean` — integrity guard over the stored ledger. */
    val nightsAreClean: Boolean
        get() = BookingFinancials.validateNightsIntegrity(nights, actualNights)

    /** Dart `nightsCount` — stored count when clean, else live [actualNights]. */
    val nightsCount: Int
        get() = if (nightsAreClean && nights.isNotEmpty()) nights.size else actualNights

    /** Dart l.220-244 — clean ledger first, per-night discount fallback otherwise. */
    val nightTotal: Double
        get() {
            val booking = booking ?: return 0.0
            if (nightsAreClean && nights.isNotEmpty()) {
                // صفر حقيقي صفر هنا كما في BookingFinancials، ودفتر
                // متأخر تُسعَّر ناقصاته بالسعر الحدي لا بصفر.
                val stored = nights.sumOf { BookingFinancials.effectiveNightRate(it) }
                val missing = if (actualNights > nights.size) {
                    BookingFinancials.nightCostsTotal(
                        booking, roomPrice, nights, nights.size,
                        actualNights - nights.size, adjustments
                    )
                } else {
                    0.0
                }
                return BookingFinancials.wholeAmount(stored + missing)
            }
            // احتياطي بلا دفتر نظيف مع تعديلات سعر نشطة: تُسعَّر كل
            // ليلة بسعرها الحدي (غرفة + تعديل مجدول لذلك اليوم −
            // خصم ليلي سارٍ) — تجاهلها كان يحذف زيادة/خصم إدارة
            // الضيوف والتفاوض من مستحق المغادرة وردّ الرصيد الدائن.
            if (adjustments.isNotEmpty()) {
                return BookingFinancials.wholeAmount(
                    (0 until actualNights).sumOf { index ->
                        BookingFinancials.nightRateAtIndex(
                            booking, roomPrice, emptyList(), index, adjustments
                        )
                    }
                )
            }
            val checkin = HotelTimeEngine.parseDate(booking.checkinDate)
            val actualCheckout = HotelTimeEngine.parseDate(booking.actualCheckout)
            if (booking.discount > 0 && booking.discountType == "per_night" && checkin != null) {
                val checkout = actualCheckout ?: System.currentTimeMillis()
                val discountedNights = HotelTimeEngine.countNightsWithDiscount(
                    checkin, checkout, booking.discountStartDate
                )
                val fullNights = (actualNights - discountedNights).coerceIn(0, actualNights)
                val discountedRate = (roomPrice - booking.discount).coerceIn(0.0, roomPrice)
                return BookingFinancials.wholeAmount(
                    (fullNights * roomPrice) + (discountedNights * discountedRate)
                )
            }
            return BookingFinancials.wholeAmount(actualNights * roomPrice)
        }

    val totalDue: Double
        get() {
            val booking = booking ?: return 0.0
            val due = if (booking.discount > 0 && booking.discountType == "total") {
                val rates = (0 until maxOf(actualNights, nightsCount)).map { index ->
                    BookingFinancials.nightRateAtIndex(booking, roomPrice, nights, index, adjustments)
                }
                val floor = BookingFinancials.minNetTotal(rates).coerceAtMost(nightTotal)
                (nightTotal - BookingFinancials.wholeAmount(booking.discount))
                    .coerceIn(floor, nightTotal)
            } else nightTotal
            return BookingFinancials.wholeAmount(due)
        }

    /** Dart l.251-254: actual payments only — not voided, not pending-balance. */
    val totalPaid: Double
        get() = BookingFinancials.wholeAmount(
            payments.filter { !it.isVoided && !it.isPendingBalance }
                .sumOf { BookingFinancials.wholeAmount(it.amount) }
        )

    /** Dart l.255-256: signed balance — negative is guest credit, never clamped. */
    val remaining: Double get() = BookingFinancials.wholeAmount(totalDue - totalPaid)

    /** رصيد دائن يُرد نقداً عند المغادرة (قرار المالك)، ريالات صحيحة. */
    val creditRefund: Double get() = if (remaining < 0) -remaining else 0.0

    val hasExtraNightsAfterCutoff: Boolean
        get() = booking?.let { b ->
            b.actualCheckout == null && HotelTimeEngine.isAfterCutoff(System.currentTimeMillis()) &&
                actualNights > expectedNights
        } ?: false
}

@HiltViewModel
class BookingCheckoutViewModel @Inject constructor(
    savedStateHandle: SavedStateHandle,
    private val bookingsRepository: BookingsRepository,
    private val paymentsRepository: PaymentsRepository,
    private val nightsRepository: BookingNightsRepository,
    private val roomsRepository: RoomsRepository,
    private val syncRepository: SyncRepository,
    private val derivedRefresh: BookingDerivedRefreshService,
    private val financeOperations: BookingFinanceOperations,
    private val hotelDayTicker: HotelDayTicker,
    private val userSessionManager: UserSessionManager
) : ViewModel() {

    private val bookingId: Long = savedStateHandle.get<Long>("bookingId") ?: 0L

    private val _state = MutableStateFlow(CheckoutUiState())

    /** حارس نقر مزدوج للدفع والمغادرة (استحواذ متزامن قبل coroutine). */
    private val operationGuard = SingleFlightGuard()
    val state: StateFlow<CheckoutUiState> = _state.asStateFlow()

    /** UUID الحجز المفتوح في هذه الشاشة — هوية الربط الوحيدة للنبضات. */
    private var openBookingUuid: String? = null

    init {
        kotlinx.coroutines.flow.combine(
            bookingsRepository.getAll(),
            paymentsRepository.getByBooking(bookingId)
        ) { bookings, payments ->
            bookings.find { it.id == bookingId } to payments
        }.flowOn(Dispatchers.Default).onEach { (booking, payments) ->
            if (booking == null) {
                _state.value = _state.value.copy(isLoading = false, booking = null)
                return@onEach
            }
            // عند فتح الشاشة: إعادة حساب الحجز الحالي مرة واحدة غير متزامن
            // (نظير Dart initState → _refreshBookingNights، l.56-60 و
            // refreshForBookingId(enqueueOutbox: false)) — عرض فقط، لا Outbox.
            if (openBookingUuid == null && booking.localUuid.isNotBlank()) {
                openBookingUuid = booking.localUuid
                refreshOpenBooking(booking.localUuid)
            }
            val nights = nightsRepository.getByBooking(booking.id)
            val adjustments = if (booking.localUuid.isNotBlank()) {
                nightsRepository.getActiveAdjustments(booking.localUuid)
            } else {
                emptyList()
            }
            val price = roomsRepository.getByNumber(booking.roomNumber)?.price ?: 0.0
            _state.value = _state.value.copy(
                isLoading = false,
                booking = booking,
                payments = payments,
                nights = nights,
                adjustments = adjustments,
                roomPrice = price
            )
        }.launchIn(viewModelScope)

        // نبضة حدّ اليوم الفندقي 14:01 (HotelDayTicker): إعادة عرض الحجز
        // المفتوح وإعادة حساب حقوله المشتقة بلا Outbox — نظير Dart
        // (l.64-70: setState + _refreshBookingNights).
        hotelDayTicker.ticks().onEach { tick ->
            val openUuid = openBookingUuid
            val current = _state.value.booking
            if (openUuid != null && current != null && current.localUuid == openUuid) {
                _state.value = _state.value.copy(hotelDayBoundaryMillis = tick.boundaryMillis)
                refreshOpenBooking(openUuid)
            }
        }.launchIn(viewModelScope)
    }

    /**
     * إعادة حساب الحجز المفتوح (المطابق بـ[uuid]) دون Outbox، غير متزامن —
     * نظير `_refreshBookingNights` في Dart (l.79-87). كتابة الكاش/الليالي
     * تُعيد إصدار التدفقات فيُعاد العرض بالحساب الحي.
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
                Log.w("BookingCheckout", "فشلت إعادة حساب الحقول المشتقة للحجز $targetId", e)
            }
        }
    }

    private fun enqueueMessage(
        text: String,
        isError: Boolean = false,
        transform: (CheckoutUiState) -> CheckoutUiState = { it }
    ) {
        _state.update { current ->
            transform(current).copy(
                events = current.events.enqueue(
                    BookingCheckoutEvent.Message(text, isError)
                )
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

    /** Dart `_addPayment` (l.442-654) — no serverBookingId, revenue type selectable. */
    fun addPayment(amount: Double, method: String, revenueType: String, notes: String?) {
        if (_state.value.checkedOut) return
        val booking = _state.value.booking ?: return
        if (amount <= 0) {
            enqueueMessage("يرجى إدخال مبلغ صحيح")
            return
        }
        if (amount % 1.0 != 0.0) {
            enqueueMessage("المبلغ يجب أن يكون بدون كسور")
            return
        }
        if (!operationGuard.tryAcquire()) return
        viewModelScope.launch {
            try {
                _state.value = _state.value.copy(isProcessing = true)
                paymentsRepository.insert(
                    Payment(
                        bookingLocalId = booking.id,
                        roomNumber = booking.roomNumber,
                        amount = amount,
                        paymentMethod = method,
                        revenueType = revenueType,
                        notes = notes?.takeIf { it.isNotBlank() }
                    )
                )
                viewModelScope.launch { runCatching { syncRepository.syncNow(silent = true) }
                        .onFailure { if (it !is kotlinx.coroutines.CancellationException) Log.w("BookingCheckout", "فشلت المزامنة بعد كتابة مالية؛ تبقى في outbox", it) } } // أوفلاين: لا انتظار شبكة بعد الحفظ المحلي
                enqueueMessage("تم إضافة الدفعة بنجاح") {
                    it.copy(isProcessing = false)
                }
            } catch (e: Exception) {
                enqueueMessage("حدث خطأ: ${e.message}", isError = true) {
                    it.copy(isProcessing = false)
                }
            } finally {
                operationGuard.release()
            }
        }
    }

    /**
     * Dart `_completeCheckout` (l.656-741): status → 'مكتمل', actualCheckout
     * stamped, calculatedNights finalized, room freed (occupancy refresh).
     * ببوابة مغادرة bookings.checkout/bookings.update أو المدير — نفس
     * شاشة مدفوعات الحجز فلا التفاف من المدفوعات الرئيسية.
     */
    fun completeCheckout() {
        if (_state.value.checkedOut) return
        if (userSessionManager.currentUser.value?.canCheckoutBookings != true) {
            enqueueMessage(
                "ليست لديك صلاحية تسجيل المغادرة — راجع مدير النظام",
                isError = true
            )
            return
        }
        val booking = _state.value.booking ?: return
        if (!operationGuard.tryAcquire()) return
        viewModelScope.launch {
            try {
                _state.value = _state.value.copy(isProcessing = true)
                val now = System.currentTimeMillis()
                val checkin = HotelTimeEngine.parseDate(booking.checkinDate) ?: now
                val finalNights = HotelTimeEngine.nightsWithCutoff(checkin, now)
                // ذرياً: الإكمال + رد الرصيد الدائن نقداً (حركة سالبة
                // مرتبطة بالحجز) + تحرير الغرفة، بمنع رد مزدوج داخل
                // المعاملة وإعادة حساب الرصيد من الدفعات الطازجة.
                val credit = _state.value.creditRefund
                val result = financeOperations.checkout(
                    updatedBooking = booking.copy(
                        status = "مكتمل",
                        actualCheckout = HotelTimeEngine.formatIso(now),
                        calculatedNights = finalNights
                    ),
                    refundPayment = if (credit > 0) {
                        Payment(
                            bookingLocalId = booking.id,
                            bookingUuidCache = booking.localUuid.ifBlank { null },
                            roomNumber = booking.roomNumber,
                            amount = -credit,
                            paymentMethod = "نقدي",
                            revenueType = "room",
                            notes = "رد نقدي عند المغادرة - رصيد دائن للنزيل"
                        )
                    } else null,
                    totalDueAtCheckout = if (credit > 0) _state.value.totalDue else null
                )
                // نظير Dart حرفياً (`booking_checkout_screen.dart` l.702-711):
                // «استخدام refreshAllRoomOccupancy بدلاً من تحديث يدوي جزئي —
                // هذا يضمن تناسق جميع حالات الغرف». كان هنا تحديث غرفة واحدة فقط.
                try {
                    roomsRepository.refreshAllRoomOccupancy()
                } catch (e: Exception) {
                    // Dart: dlog فقط — أخطاء الإشغال لا تُعطّل إتمام المغادرة.
                    Log.w("BookingCheckout", "فشل تحديث إشغال الغرف بعد المغادرة", e)
                }
                viewModelScope.launch { runCatching { syncRepository.syncNow(silent = true) }
                        .onFailure { if (it !is kotlinx.coroutines.CancellationException) Log.w("BookingCheckout", "فشلت المزامنة بعد كتابة مالية؛ تبقى في outbox", it) } } // أوفلاين: لا انتظار شبكة بعد الحفظ المحلي
                val successMessage = if (result.refundAmount > 0) {
                    "تم إتمام الحجز ورد ${CurrencyFormatter.formatAmount(result.refundAmount)} " +
                        "ريال نقداً للنزيل"
                } else {
                    "تم إتمام الحجز بنجاح"
                }
                _state.update {
                    it.copy(
                        isProcessing = false,
                        checkedOut = true,
                        events = it.events.enqueueAll(
                            listOf(
                                BookingCheckoutEvent.Message(successMessage),
                                BookingCheckoutEvent.CheckedOut
                            )
                        )
                    )
                }
            } catch (e: Exception) {
                enqueueMessage("حدث خطأ: ${e.message}", isError = true) {
                    it.copy(isProcessing = false)
                }
            } finally {
                operationGuard.release()
            }
        }
    }
}
