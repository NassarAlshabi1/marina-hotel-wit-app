package com.marina.marina.presentation.bookings

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.blacklist.BlacklistAlertService
import com.marina.marina.presentation.common.UiEventQueue
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * صف قائمة الحجوزات — نقل 1:1 لحسابات `_BookingRow` في
 * bookings_list.dart (فرع feat/cloudflare-sync-execution):
 *
 *  • بدون checkout مسجّل → احتساب ديناميكي للليالي من الآن (Time.nightsWithCutoff).
 *  • expectedNights = الحقل المخزّن إن كان > 0 وإلا الاحتساب من الوصول.
 *  • totalAmount = الليالي الفعلية × سعر الغرفة.
 *  • paid = مجموع المدفوعات غير الملغاة (watchTotalPaidForBooking في Dart).
 *  • remaining = (الإجمالي − المدفوع) محصور في [0, الإجمالي].
 *  • حالة الدفعة: مسددة / جزئياً / غير مسددة، وحالة الحجز: مؤقت/محجوزة/
 *    مكتمل/ملغي/غير معروف — تُمرَّر كحالات دلالية فقط، والواجهة تختار
 *    ألوان الحاوية والنص من الثيم (حتى لا تختفي الشارات في الوضع الداكن).
 */

/** حالة الدفعة الدلالية — اللون قرار الواجهة والثيم، لا الـViewModel. */
enum class BookingPaymentStatus { PAID, PARTIAL, UNPAID }

/** حالة الحجز الدلالية لشارة الجدول العريض. */
enum class BookingStatusTone { PROVISIONAL, ACTIVE, COMPLETED, CANCELLED, UNKNOWN }

data class BookingRowUi(
    val booking: Booking,
    val index: Int,
    val expectedNights: Int,
    val actualNights: Int,
    val pricePerNight: Double,
    val totalAmount: Double,
    val paid: Double,
    val remaining: Double,
    val nightsLabel: String,
    val plannedText: String?,
    val actualText: String?,
    val paymentStatusText: String,
    val paymentStatus: BookingPaymentStatus,
    val bookingStatusText: String,
    val bookingStatusTone: BookingStatusTone,
    /**
     * تنبيه Blacklist قائم لهذا النزيل الحالي (فحص #16): شارة فقط
     * دون أي تفاصيل حساسة في القائمة.
     */
    val hasBlacklistAlert: Boolean = false
)

/** رسالة سناك-بار مع لون الخلفية (نظير رسائل SnackBar في Dart). */
data class BookingsSnackbar(val text: String, val isError: Boolean = false, val isWarning: Boolean = false)

data class BookingsUiState(
    val isLoading: Boolean = true,
    val isSyncing: Boolean = false,
    val rows: List<BookingRowUi> = emptyList(),
    val error: String? = null,
    val events: UiEventQueue<BookingsSnackbar> = UiEventQueue()
)

@HiltViewModel
class BookingsViewModel @Inject constructor(
    bookingsRepository: BookingsRepository,
    roomsRepository: RoomsRepository,
    paymentsRepository: PaymentsRepository,
    private val syncRepository: SyncRepository,
    blacklistAlertService: BlacklistAlertService,
    private val hotelDayClock: com.marina.marina.domain.util.HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(BookingsUiState())
    val state: StateFlow<BookingsUiState> = _state.asStateFlow()

    init {
        combine(
            bookingsRepository.getAll(),
            roomsRepository.getAll(),
            paymentsRepository.getAll(),
            blacklistAlertService.alertsFlow,
            // عبور 14:01 يعيد حساب الليالي الديناميكية للقائمة.
            hotelDayClock?.hotelDayKey
                ?: kotlinx.coroutines.flow.MutableStateFlow(
                    HotelTimeEngine.currentHotelDayKey()
                )
        ) { bookings, rooms, payments, alerts, _ ->
            // شارة تنبيه قائم بالUUID حصرًا (فحص #16).
            val alertBookingUuids = alerts.map { it.bookingUuid }.toSet()
            Triple(bookings, rooms, payments) to alertBookingUuids
        }
            .map { (triple, alertBookingUuids) ->
                val (bookings, rooms, payments) = triple
                val prices = rooms.associate { it.roomNumber to it.price }
                // المعلّقة/الملغاة ليست مدفوعاً (قرار المالك: المعلّقة
                // الإرثية مستبعدة حتى تُحسم يدوياً) — كانت تُحتسب هنا.
                val paidByBooking = payments
                    .filter { !it.isVoided && !it.isPendingBalance }
                    .groupBy { it.bookingLocalId }
                    .mapValues { (_, list) -> list.sumOf { it.amount } }
                buildRows(bookings, prices, paidByBooking, alertBookingUuids)
            }
            // Keep parsing, sorting, payment aggregation and row construction off
            // Main. State publication below remains on viewModelScope's Main.
            .flowOn(Dispatchers.Default)
            .onEach { rows ->
                _state.value = _state.value.copy(isLoading = false, rows = rows, error = null)
            }
            .catch { e ->
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = e.message ?: e.toString()
                )
            }
            .launchIn(viewModelScope)

        // حالة المزامنة الحية — لمؤشر الجهد أثناء السحب-للتحديث.
        syncRepository.syncState.onEach { sync ->
            _state.value = _state.value.copy(isSyncing = sync.isSyncing)
        }.launchIn(viewModelScope)
    }

    /**
     * الفلترة والترتيب — Dart bookings_list.dart l.88-100: إخفاء
     * مكتمل/completed/غادر/departed فقط (الملغي يبقى ظاهراً) مع ترتيب
     * تنازلي على تاريخ الوصول.
     */
    private fun buildRows(
        bookings: List<Booking>,
        prices: Map<String, Double>,
        paidByBooking: Map<Long?, Double>,
        alertBookingUuids: Set<String> = emptySet()
    ): List<BookingRowUi> {
        val filtered = bookings
            .filter { b ->
                val status = b.status.lowercase()
                status != "مكتمل" && status != "completed" &&
                    status != "غادر" && status != "departed"
            }
            .sortedByDescending { it.checkinDate }

        return filtered.mapIndexed { i, booking ->
            val price = prices[booking.roomNumber] ?: 0.0
            val checkin = HotelTimeEngine.parseDate(booking.checkinDate)
            val plannedCheckout = booking.checkoutDate?.let { HotelTimeEngine.parseDate(it) }
            val actualCheckout = booking.actualCheckout?.let { HotelTimeEngine.parseDate(it) }

            // إذا لم يُسجَّل خروج → احتساب ديناميكي من الآن (Dart l.264-270).
            val hasNoCheckout = plannedCheckout == null && actualCheckout == null
            val dynamicNights =
                if (hasNoCheckout && checkin != null) HotelTimeEngine.nightsWithCutoff(checkin) else null

            val expectedNights = dynamicNights
                ?: (if (booking.expectedNights > 0) booking.expectedNights
                    else (if (checkin == null) 1 else HotelTimeEngine.nightsWithCutoff(checkin, plannedCheckout)))
            val actualNights = dynamicNights
                ?: (if (checkin == null) expectedNights
                    else HotelTimeEngine.nightsWithCutoff(checkin, actualCheckout ?: plannedCheckout))

            val rawTotal = actualNights * price
            val discountedTotal = (rawTotal - booking.discount.coerceAtLeast(0.0)).coerceAtLeast(0.0)
            val totalAmount = if (booking.totalDueCached > 0.0 && booking.totalNightsCached == actualNights) {
                booking.totalDueCached
            } else {
                discountedTotal
            }
            val paid = paidByBooking[booking.id] ?: 0.0
            val remaining = (totalAmount - paid).coerceIn(0.0, totalAmount)

            val nightsLabel = if (actualNights != expectedNights) {
                "$expectedNights ($actualNights فعلي)"
            } else {
                expectedNights.toString()
            }
            val plannedText = plannedCheckout?.let { formatDate(it) }
            val actualText = actualCheckout?.let { formatDate(it) }

            // حالة الدفعة — Dart l.560-566 (دلالة فقط؛ اللون من الثيم في الواجهة).
            val paymentStatus: BookingPaymentStatus
            val paymentStatusText: String
            if (remaining <= 0.0) {
                paymentStatus = BookingPaymentStatus.PAID
                paymentStatusText = "مسددة"
            } else if (paid > 0) {
                paymentStatus = BookingPaymentStatus.PARTIAL
                paymentStatusText = "جزئياً"
            } else {
                paymentStatus = BookingPaymentStatus.UNPAID
                paymentStatusText = "غير مسددة"
            }

            // شارة حالة الحجز — Dart _buildBookingStatusChip l.707-737.
            val bookingStatusTone: BookingStatusTone
            val bookingStatusText: String
            if (isProvisional(booking.status)) {
                bookingStatusTone = BookingStatusTone.PROVISIONAL
                bookingStatusText = "مؤقت"
            } else if (StatusUtils.isBookingActive(booking.status)) {
                bookingStatusTone = BookingStatusTone.ACTIVE
                bookingStatusText = "محجوزة"
            } else {
                when (booking.status.lowercase()) {
                    "completed", "مكتمل" -> {
                        bookingStatusTone = BookingStatusTone.COMPLETED
                        bookingStatusText = "مكتمل"
                    }
                    "cancelled", "ملغي" -> {
                        bookingStatusTone = BookingStatusTone.CANCELLED
                        bookingStatusText = "ملغي"
                    }
                    else -> {
                        bookingStatusTone = BookingStatusTone.UNKNOWN
                        bookingStatusText = booking.status
                    }
                }
            }

            BookingRowUi(
                booking = booking,
                index = i + 1,
                expectedNights = expectedNights,
                actualNights = actualNights,
                pricePerNight = price,
                totalAmount = totalAmount,
                paid = paid,
                remaining = remaining,
                nightsLabel = nightsLabel,
                plannedText = plannedText,
                actualText = actualText,
                paymentStatusText = paymentStatusText,
                paymentStatus = paymentStatus,
                bookingStatusText = bookingStatusText,
                bookingStatusTone = bookingStatusTone,
                hasBlacklistAlert = booking.localUuid.isNotBlank() &&
                    booking.localUuid in alertBookingUuids
            )
        }
    }

    /** Dart StatusUtils.isProvisional (status_utils.dart l.107-109). */
    private fun isProvisional(status: String): Boolean =
        status.trim().lowercase() in setOf("مؤقت", "provisional")

    // ─── المزامنة اليدوية (سحب-للتحديث) ────────────────────────────────

    /**
     * Dart RefreshIndicator.onRefresh → triggerManualCloudflareSync
     * (showSuccessSnackbar: false) — دفعة + سحب مع نفس رسائل الخطأ/التحذير.
     */
    fun triggerManualSync() {
        if (_state.value.isSyncing) return
        viewModelScope.launch {
            try {
                val result = syncRepository.syncNow()
                when {
                    !result.isError -> Unit // بلا سناك-بار نجاح (Dart showSuccessSnackbar: false)
                    result.lastMessage.isBlank() ->
                        enqueueSnackbar(
                            BookingsSnackbar("المزامنة قيد التنفيذ بالفعل", isWarning = true)
                        )
                    else -> enqueueSnackbar(
                        BookingsSnackbar("⚠️ فشلت المزامنة: ${result.lastMessage}", isError = true)
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                enqueueSnackbar(
                    BookingsSnackbar("❌ خطأ أثناء المزامنة: $e", isError = true)
                )
            }
        }
    }

    /**
     * نظير SyncActionButton في شريط العنوان (app_scaffold.dart يضيفه لكل
     * شاشة) — مزامنة عادية بلا forcePull وبنفس رسائله حرفياً:
     * «لا توجد تغييرات جديدة» / «تمت المزامنة: رفع X / سحب Y» / «فشل في المزامنة: …».
     */
    fun runShellSync() {
        if (_state.value.isSyncing) return
        viewModelScope.launch {
            try {
                val result = syncRepository.syncNow()
                enqueueSnackbar(
                    if (!result.isError) {
                        BookingsSnackbar(
                            if (result.pushedCount == 0 && result.pulledCount == 0) {
                                "لا توجد تغييرات جديدة"
                            } else {
                                "تمت المزامنة: رفع ${result.pushedCount} / سحب ${result.pulledCount}"
                            }
                        )
                    } else {
                        BookingsSnackbar(
                            "فشل في المزامنة: ${result.lastMessage.ifBlank { "سبب غير معروف" }}",
                            isError = true
                        )
                    }
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                enqueueSnackbar(
                    BookingsSnackbar("فشل في المزامنة: $e", isError = true)
                )
            }
        }
    }

    /** رسالة سناك-بار عامة بهوية مستقلة حتى لو تكرر نصها. */
    fun showSnackbar(text: String, isError: Boolean = false, isWarning: Boolean = false) {
        enqueueSnackbar(BookingsSnackbar(text, isError, isWarning))
    }

    private fun enqueueSnackbar(snackbar: BookingsSnackbar) {
        _state.update { it.copy(events = it.events.enqueue(snackbar)) }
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

    /** Dart _formatDate (bookings_list.dart l.757-764) — dd/MM/yyyy. */
    private fun formatDate(millis: Long): String =
        HotelTimeEngine.formatDisplayDateOnly(millis)

}
