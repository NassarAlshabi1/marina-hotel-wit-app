package com.marina.marina.presentation.dashboard

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.SyncUiState
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.PaymentUserHotelDaySummary
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.model.RealtimeSyncState
import com.marina.marina.domain.model.RoomWithPaymentStatus
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.RealtimeSyncRepository
import com.marina.marina.domain.repository.ExpensesRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.RoomPaymentStatusCalculator
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.common.UiEventQueue
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
/**
 * Reactive Dashboard engine — the Kotlin counterpart of the Flutter app's
 * dashboard providers (`core_providers`, `repository_providers`,
 * `room_payment_status_provider`):
 *
 * 1. [financialStats] — today's payments / expenses / remaining balance,
 *    scoped to the **hotel day** (14:01 boundary) and re-scoped when the
 *    hotel day rolls over (30s ticker).
 * 2. [roomsWithStatus] — rooms joined with their live booking and the
 *    22:00–23:00 (early warning) / 23:00–05:00 (overdue) payment lateness
 *    state, recomputed every minute **only inside the alert windows**
 *    (same performance contract as the Flutter provider).
 * 3. [sessionReceipts] — the current user's receipts within the login
 *    session (no hotel-day filter; a shift may cross 14:01).
 * 4. [userReceiptSummaries] — all users' receipts for the current hotel
 *    day, visible to admin / manager / supervisor only.
 * 5. Auto-pull on open + hourly cloud safety net, mirroring the Flutter
 *    `_autoPullFromAppwrite` / `_dashboardCloudRefreshTimer` behavior.
 */
@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
@HiltViewModel
class DashboardViewModel @Inject constructor(
    private val autoSyncEngine: com.marina.marina.data.sync.AutoSyncEngine,
    private val roomsRepository: RoomsRepository,
    private val bookingsRepository: BookingsRepository,
    private val paymentsRepository: PaymentsRepository,
    private val expensesRepository: ExpensesRepository,
    private val syncManager: SyncRepository,
    private val realtimeSync: RealtimeSyncRepository,
    private val sessionManager: UserSessionManager,
    private val hotelDayClock: HotelDayClock
) : ViewModel() {

    /** حالة المزامنة الفورية (Realtime) — شارة «تغييرات من أجهزة أخرى». */
    val realtimeState: StateFlow<RealtimeSyncState> = realtimeSync.realtimeState

    // -------------------------------------------------------------------------
    // Tickers (ports of hotelDayTickerProvider and the 1-minute room timer)
    // -------------------------------------------------------------------------

    /** اليوم الفندقي من المصدر التفاعلي الواحد (14:01 عدن). */
    private val hotelDayKeyFlow = hotelDayClock.hotelDayKey

    /**
     * One-minute recompute signal for room lateness. Emits once immediately
     * (first derivation) and then only during the alert windows
     * (22:00–05:00) — outside them the lateness flags are structurally
     * false and re-derivation is skipped, exactly like the Flutter timer.
     */
    private val alertWindowTick = flow {
        emit(Unit)
        while (true) {
            val hour = HotelTimeEngine.hotelHour()
            if (hour >= ALERT_WINDOW_START_HOUR || hour < ALERT_WINDOW_END_HOUR) {
                emit(Unit)
            }
            delay(MINUTE_MS)
        }
    }

    // -------------------------------------------------------------------------
    // Public observable state
    // -------------------------------------------------------------------------

    val currentUser: StateFlow<AuthUser?> = sessionManager.currentUser

    // One Room observer and one entity-to-domain conversion for all Dashboard
    // consumers. Stop upstream work after navigation/background grace period.
    private val bookingsFlow = bookingsRepository.getAll().shareDashboardSource(viewModelScope)

    /** Today's financial aggregates (hotel-day scoped). */
    val financialStats: StateFlow<FinancialStats?> = hotelDayKeyFlow
        .flatMapLatest { hotelDay ->
            combine(
                paymentsRepository.watchTotalByHotelDayKey(hotelDay),
                expensesRepository.watchTotalByHotelDayKey(hotelDay)
            ) { payments, expenses -> FinancialStats(payments, expenses) }
        }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), null)

    /** Rooms paired with live-booking + payment-lateness state. */
    val roomsWithStatus: StateFlow<List<RoomWithPaymentStatus>> = combine(
        roomsRepository.getAll(),
        bookingsFlow,
        alertWindowTick,
        // عبور 14:01 يعيد اشتقاق حالة/ألوان الغرف ولو خارج
        // نافذة تنبيه 22:00–05:00 (الألوان نفسها لا تتغير).
        hotelDayKeyFlow
    ) { rooms, bookings, _, _ -> deriveRoomsWithStatus(rooms, bookings) }
        .flowOn(Dispatchers.Default)
        .distinctUntilChanged()
        // الخطأ يُعرض عبر roomsError؛ القائمة الفارغة هنا لا تُرسم
        // بلاطات رمادية مضللة (الشاشة تفرّق التحميل/الخطأ/البيانات).
        .catch { emit(emptyList()) }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), emptyList())

    /** هل وصلت أول دفعة غرف+حجوزات؟ قبلها حالة تحميل لا «غير مسجلة». */
    val roomsLoaded: StateFlow<Boolean> = combine(
        roomsRepository.getAll(),
        bookingsFlow
    ) { _, _ -> true }
        .catch { emit(true) }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), false)

    /**
     * بطاقة «آخر استلام من الغرف» (نظير Dart latestRoomReceiptsProvider):
     * أحدث دفعة غرفة فعلية في اليوم الفندقي الجاري من بيانات المدفوعات
     * الموجودة — غير ملغاة/غير معلّقة عبر watchByHotelDay، ونوع إيرادها
     * room ورقم غرفتها حاضر، وردّ رصيد المغادرة ليس استلاماً فيُستبعد.
     * العرض للمدير/المشرف فقط في الشاشة كما Dart.
     */
    val latestRoomReceipt: StateFlow<LatestRoomReceiptState> = hotelDayKeyFlow
        .flatMapLatest { hotelDay ->
            paymentsRepository.watchByHotelDay(hotelDay)
                .map { payments ->
                    val latest = payments
                        .filter {
                            it.revenueType.trim() == "room" &&
                                !it.roomNumber.isNullOrBlank() &&
                                !(it.referenceNumber?.trim()
                                    ?.startsWith("CHECKOUT_REFUND") == true)
                        }
                        .maxWithOrNull(
                            compareBy(
                                { HotelTimeEngine.parseDate(it.paymentDate) ?: Long.MIN_VALUE },
                                { it.id }
                            )
                        )
                    if (latest == null) {
                        LatestRoomReceiptState.Empty
                    } else {
                        LatestRoomReceiptState.Data(
                            LatestRoomReceipt(
                                roomNumber = latest.roomNumber!!.trim(),
                                amount = latest.amount,
                                paymentDate = latest.paymentDate,
                                hotelDayKey = HotelTimeEngine
                                    .resolvePaymentHotelDayKey(
                                        latest.hotelDayKey, latest.paymentDate
                                    )
                            )
                        )
                    }
                }
                .catch { emit(LatestRoomReceiptState.Error) }
        }
        .stateIn(
            viewModelScope, SharingStarted.WhileSubscribed(5_000),
            LatestRoomReceiptState.Loading
        )

    /** Whether the rooms section failed to load (parity with the Dart error UI). */
    val roomsError: StateFlow<String?> = combine(
        roomsRepository.getAll(),
        bookingsFlow
    ) { _, _ -> null }
        .flowOn(Dispatchers.Default)
        // معامل النوع الصريح يثبّت R=String? لسلسلة combine — بلا صب زائف.
        .catch<String?> { emit(it.message) }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), null)

    /** The current user's receipts within the login session. */
    val sessionReceipts: StateFlow<Double> = sessionManager.currentUser
        .flatMapLatest { paymentsRepository.watchTotalByCurrentPaymentSession() }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), 0.0)

    /** Session start instant for the "النوبة بدأت HH:mm" label, or null. */
    val sessionStartedAt: Long?
        get() = sessionManager.sessionStartedAt

    /**
     * ✅ (2026-12-18 طلب المالك «استلامات المستخدمين في شاشة dashboard»)
     * استلامات كل المستخدمين لليوم الفندقي الحالي بمن فيهم المستخدم
     * الحالي (كانت تستبعده بوصفها «الآخرين»)، مجمعة بهوية المستلِم
     * المستقرة من received_by_* في الدفعات غير الملغاة. العرض مقيد
     * بالمدير/المشرف كما في Dart.
     */
    val userReceiptSummaries: StateFlow<List<PaymentUserHotelDaySummary>> =
        combine(sessionManager.currentUser, hotelDayKeyFlow) { user, hotelDay -> user to hotelDay }
            .flatMapLatest { (user, hotelDay) ->
                if (user == null) {
                    flowOf(emptyList())
                } else {
                    paymentsRepository.watchPaymentUserHotelDaySummaries(
                        hotelDayKey = hotelDay,
                        excludedUserId = null,
                        excludedUserName = null,
                        excludedUserCloudId = null
                    )
                }
            }
            .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), emptyList())

    /** Whether the current user may see users' receipts. */
    val canViewUserReceipts: Boolean
        get() = sessionManager.currentUser.value
            ?.let { it.isAdmin || it.userType == "manager" || it.userType == "supervisor" } == true

    /** Live sync engine state + pending outbox count (header indicators). */
    val automaticSyncStatus = autoSyncEngine.automaticStatus

    val syncState: StateFlow<SyncUiState> = syncManager.syncState
    val pendingChanges: StateFlow<Int> = syncManager.undeliveredCount()
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), -1)
    val deadLetterChanges: StateFlow<Int> = syncManager.deadLetterCount()
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), -1)
    /** عامل الرفع الخلفي استنفد محاولاته وبقيت تغييرات لم تُرفع —
     * شارة تحذير على الشاشة الرئيسية بدل الاكتفاء بشاشة التشخيص. */
    val hasEscalatedOutboxWork: StateFlow<Boolean> = syncManager.hasEscalatedOutboxWork()
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), false)
    /** Manual direction in flight: true = push, false = pull, null = none/auto.
     * يُضبط عند قبول قفل المزامنة فقط، لا عند الضغط (#6). */
    private val _manualPushing = MutableStateFlow<Boolean?>(null)
    val manualPushing: StateFlow<Boolean?> = _manualPushing

    /**
     * آخر نتيجة مزامنة يدوية دائمة في الحالة (#5): لا تضيع بمغادرة
     * الشاشة والعودة كما كانت أحداث السناك-بار وحدها.
     */
    private val _syncResult = MutableStateFlow<DashboardEvent?>(null)
    val syncResult: StateFlow<DashboardEvent?> = _syncResult

    fun dismissSyncResult() {
        _syncResult.value = null
    }

    /**
     * بوابة الرفع اليدوي (#4): الرفع يجري باعتماد خدمة الخادم ويشمل
     * كل المعلّق بما فيه كيانات مدير أنشأها غيره، فهو للإداري
     * (admin/manager/supervisor) فقط. تغييرات الاستقبال تُرفع
     * تلقائياً بمراقب outbox كالمعتاد.
     */
    val canPushChanges: StateFlow<Boolean> = sessionManager.currentUser
        .map { it?.canManageRecords == true }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), false)

    /** شاشة معالجة التعارضات للمدير (admin) فقط كمسارها في NavGraph. */
    val canOpenConflicts: StateFlow<Boolean> = sessionManager.currentUser
        .map { it?.isAdmin == true }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), false)

    /** مفتاح مزامنة Cloudflare — يُقرأ عند كل إعادة تركيب للرأس. */
    fun isCloudflareSyncEnabled(): Boolean = syncManager.isCloudflareSyncEnabled()

    /**
     * أحداث عابرة بطابور بهوية (UiEventQueue كالبقية): حدث يصل أثناء
     * غياب المجمّع (تدوير/مغادرة مؤقتة) يبقى منتظرًا ولا يضيع كما في
     * SharedFlow بلا replay، والاستهلاك بالهوية لا يمسح حدثًا أحدث.
     */
    private val _events = MutableStateFlow(UiEventQueue<DashboardEvent>())
    val events: StateFlow<UiEventQueue<DashboardEvent>> = _events

    private fun enqueueEvent(event: DashboardEvent) {
        _events.update { it.enqueue(event) }
    }

    /** استهلاك بالهوية عند بدء المعالجة؛ لا يمسح حدثًا أحدث. */
    fun consumeEvent(id: Long): Boolean {
        var consumed = false
        _events.update { current ->
            if (current.pending.any { it.id == id }) {
                consumed = true
                current.consume(id)
            } else {
                consumed = false
                current
            }
        }
        return consumed
    }

    /** Booked room lookup for navigation: room number -> active booking. */
    val activeBookingByRoom: StateFlow<Map<String, Booking>> = bookingsFlow
        .map { bookings ->
            bookings.asSequence()
                .filter { StatusUtils.isBookingActive(it.status) }
                .associateBy { it.roomNumber }
        }
        .flowOn(Dispatchers.Default)
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), emptyMap())

    // Automatic app-open / hourly / network recovery pulls are owned by AutoSyncEngine.
    // A Dashboard instance must not bypass its shared successful-pull/hour gate.
    private var manualSyncJob: Job? = null

    fun pushChanges() = runDirectionalSync(push = true)
    /** Manual Dashboard pull is incremental; never invoke fullPull or reset its cursor here. */
    fun pullDeltaChanges() = runDirectionalSync(push = false)

    private fun runDirectionalSync(push: Boolean) {
        if (manualSyncJob?.isActive == true || syncState.value.isSyncing) return
        if (push && sessionManager.currentUser.value?.canManageRecords != true) {
            val denied = DashboardEvent.Error(
                "رفع التغييرات يدوياً متاح للمدير أو المشرف — تغييراتك تُرفع تلقائياً"
            )
            _syncResult.value = denied
            enqueueEvent(denied)
            return
        }
        manualSyncJob = viewModelScope.launch {
            try {
                val event = runDashboardDirectionalSync(syncManager, push) {
                    _manualPushing.value = push
                }
                _syncResult.value = event
                enqueueEvent(event)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                val failed = DashboardEvent.SyncFailed(error.message ?: "تعذرت المزامنة")
                _syncResult.value = failed
                enqueueEvent(failed)
            } finally {
                _manualPushing.value = null
            }
        }
    }

    /** Marks a room as under maintenance (long-press room options dialog). */
    fun setRoomUnderMaintenance(room: Room, onDone: (Boolean) -> Unit) =
        setRoomStatus(room, "صيانة", onDone)

    /** Returns a maintenance room to service (شاغرة). */
    fun returnRoomToService(room: Room, onDone: (Boolean) -> Unit) =
        setRoomStatus(room, "شاغرة", onDone)

    private fun setRoomStatus(room: Room, status: String, onDone: (Boolean) -> Unit) {
        viewModelScope.launch {
            try {
                roomsRepository.updateStatus(room.id, status)
                enqueueEvent(DashboardEvent.RoomStatusUpdated(room.roomNumber, status))
                onDone(true)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                enqueueEvent(DashboardEvent.Error("خطأ في تحديث الحالة: ${e.message}"))
                onDone(false)
            }
        }
    }

    // -------------------------------------------------------------------------
    // Derivation
    // -------------------------------------------------------------------------

    /**
     * Delegates to [RoomPaymentStatusCalculator] (pure, unit-testable) with
     * the current hotel wall-clock hour (Asia/Aden, not the device zone).
     */
    internal fun deriveRoomsWithStatus(rooms: List<Room>, bookings: List<Booking>): List<RoomWithPaymentStatus> =
        RoomPaymentStatusCalculator.calculate(
            rooms = rooms,
            bookings = bookings,
            hour = HotelTimeEngine.hotelHour()
        )

    companion object {
        private const val MINUTE_MS = 60_000L
        private const val ALERT_WINDOW_START_HOUR = 22
        private const val ALERT_WINDOW_END_HOUR = 5
    }
}

/** أحدث استلام من غرفة في اليوم الفندقي الجاري (بطاقة Dashboard). */
data class LatestRoomReceipt(
    val roomNumber: String,
    val amount: Double,
    val paymentDate: String,
    val hotelDayKey: String?
)

/** حالة بطاقة آخر استلام: تحميل/فراغ/بيانات/خطأ مميزة لا تخلط. */
sealed interface LatestRoomReceiptState {
    data object Loading : LatestRoomReceiptState
    data object Empty : LatestRoomReceiptState
    data object Error : LatestRoomReceiptState
    data class Data(val receipt: LatestRoomReceipt) : LatestRoomReceiptState
}

/** Today's hotel-day financial aggregates. */
data class FinancialStats(
    val todayPayments: Double,
    val todayExpenses: Double
) {
    /** Remaining balance = income − expenses (negative ⇒ "عجز"). */
    val balance: Double get() = todayPayments - todayExpenses
    val isDeficit: Boolean get() = balance < 0
}

/** One-shot Dashboard UI events. */
sealed interface DashboardEvent {
    /** "✅ تم سحب N سجل جديد من Cloudflare تلقائياً" — green snackbar. */
    data class AutoPullSucceeded(val pulledCount: Int) : DashboardEvent

    data class SyncCompleted(
        val pushedCount: Int,
        val pulledCount: Int,
        val remainingCount: Int = 0,
        val isPush: Boolean = false,
        val deadLetterCount: Int = 0,
        /** سُلّمت دون تطبيق (بقيت نسخة الخادم) — لا تُحسب مرفوعة. */
        val supersededCount: Int = 0,
        val partialTransientFailure: Boolean = false,
        val failureReason: String? = null
    ) : DashboardEvent
    data class SyncFailed(val message: String) : DashboardEvent
    data class RoomStatusUpdated(val roomNumber: String, val newStatus: String) : DashboardEvent
    data class Error(val message: String) : DashboardEvent
}
