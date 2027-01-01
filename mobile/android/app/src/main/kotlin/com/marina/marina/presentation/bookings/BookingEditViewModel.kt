package com.marina.marina.presentation.bookings

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.BlacklistAcknowledgement
import com.marina.marina.domain.model.BlacklistEntry
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.repository.BlacklistRepository
import com.marina.marina.domain.repository.BookingNightsRepository
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.ArabicNameMatcher
import com.marina.marina.domain.util.BlacklistAckPolicy
import com.marina.marina.domain.util.BlacklistNameMatcher
import com.marina.marina.presentation.blacklist.BlacklistAlertService
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.data.repository.BookingFinanceOperations
import com.marina.marina.data.repository.TransferDecisionReminderStore
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelDayCommitGuard
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.SingleFlightGuard
import com.marina.marina.domain.util.StatusUtils
import dagger.hilt.android.lifecycle.HiltViewModel
import java.util.UUID
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/** All booking-editor form fields (Dart booking_edit.dart full guest model). */
data class BookingEditForm(
    val guestName: String = "",
    val guestPhone: String = "",
    val guestIdType: String = "بطاقة شخصية",
    val guestIdNumber: String = "",
    val guestIdIssueDate: String = "",
    val guestIdIssuePlace: String = "",
    val guestNationality: String = "يمني",
    val guestAddress: String = "",
    val roomNumber: String = "",
    val checkinDate: String = "",
    val checkoutDate: String = "",
    val status: String = "محجوزة",
    val notes: String = "",
    val hasAdvancePayment: Boolean = false,
    val advanceAmount: String = "",
    val advanceMethod: String = "نقدي",
    val advanceNotes: String = ""
)

/** أنواع سناك-بار بنفس ألوان Dart في booking_edit.dart. */
enum class BookingEditSnackKind { RED, RED_DARK, ORANGE }

data class BookingEditSnackbar(
    val text: String,
    val kind: BookingEditSnackKind = BookingEditSnackKind.RED
)

/** أحداث عابرة: Snackbar أولًا، ثم تنقل الحفظ مرة واحدة. */
sealed interface BookingEditEvent {
    data class Snackbar(val snackbar: BookingEditSnackbar) : BookingEditEvent
    data object Saved : BookingEditEvent
}

data class BookingEditUiState(
    val isLoading: Boolean = false,
    val isEdit: Boolean = false,
    val booking: Booking? = null,
    /** الغرف الشاغرة فقط — Dart _buildRoomSelector (rooms.filter(isRoomAvailable)). */
    val availableRooms: List<Room> = emptyList(),
    /** Room pre-selected from the Rooms/Dashboard flow (initialRoomNumber). */
    val preselectedRoom: String = "",
    /** Dart l.145-151: الحالة الافتراضية حسب ساعة الإنشاء (9:00–14:00 → مؤقت). */
    val defaultStatus: String = "محجوزة",
    val saved: Boolean = false,
    val isSaving: Boolean = false,
    /**
     * تطابقات Blacklist المنبِّهة غير المُقرّ بها بانتظار تأكيد
     * المستخدم قبل الحفظ (فحصا #1 و#15): كلها مرتبة بالمستوى،
     * والحفظ متوقف حتى «متابعة الحجز» (إقرار موثّق) أو الإلغاء.
     */
    val blacklistConfirmation: List<Pair<BlacklistEntry, BlacklistNameMatcher.Result>> =
        emptyList(),
    /** كشف هوية/هاتف/سبب السجل كاملًا للمدير/المشرف فقط (فحص #7). */
    val canViewBlacklistSensitive: Boolean = false,
    /** نقل غرفة بتعديلات نشطة بانتظار قرار استمرار/إيقاف صريح. */
    val transferDecisionRequired: Boolean = false,
    /** آخر اختيار نقل — تذكير معروض فقط، لا افتراضي صامت. */
    val lastTransferDecision:
        com.marina.marina.domain.util.GuestSettlementEngine
            .TransferDecision? = null,
    /** مؤشر حالة المزامنة في AppBar — Dart _buildSyncIndicator (l.875-931). */
    val isSyncing: Boolean = false,
    val pendingSyncCount: Int = 0,
    val events: UiEventQueue<BookingEditEvent> = UiEventQueue()
)

/**
 * نتيجة انتقال حالة الحجز عند الحفظ من شاشة التعديل: قيمة
 * `actual_checkout` النهائية، وعدد ليالٍ محسوب عند ختم جديد فقط
 * (null = يبقى حساب النموذج العام).
 */
internal data class BookingStatusTransition(
    val actualCheckout: String?,
    val calculatedNightsOverride: Int? = null,
    /** ختم مغادرة/إلغاء جديد في هذا الحفظ (لا ختم قائم أُبقي). */
    val newlyStamped: Boolean = false
)

/**
 * انتقالات حالة الحجز وختم `actual_checkout` — مصدر واحد قابل
 * للاختبار، لأن الختم هو ما يجمّد الليالي ويمنع المغادرة الثانية:
 *
 *  • إلى «مكتمل» من غير مكتمل: ختم الآن إن لم يوجد ختم قائم؛
 *    ختم قائم (إلغاء سابق مقفل) لا يُستبدل بلحظة التحويل وإلا
 *    فُكّ قفل فترة الإلغاء وفُوترت.
 *  • إلى «ملغي» من غير ملغي: ختم الآن بنفس القاعدة — الإلغاء
 *    يختم ويقفل الليالي عند يومه (مسار التجميد في
 *    BookingDerivedRefreshService)، فلا تنمو الليالي أثناء
 *    الإلغاء مهما تأخرت إعادة الحساب أو السحب.
 *  • إعادة تفعيل مكتمل (حالة نشطة بعد «مكتمل» أو ختم ماضٍ):
 *    مسح صريح موثّق للختم. لا آلية تأكيد إعادة تفعيل في شاشة
 *    التعديل الحالية (BookingEditScreen خارج نطاق هذا الإصلاح)،
 *    فالمسح صريح هنا بقرار اختيار الحالة النشطة نفسه وحفظها،
 *    ويسافر null صريحاً في تحديث الحجز (آلية explicitNullFields
 *    في OutboxRepository) فتصل الأجهزة. بدونه بقي الحجز مجمّداً:
 *    لا ليالٍ جديدة (AutoNight/DerivedRefresh يستبعدان ذا الختم)
 *    ولا مغادرة ثانية (BookingFinanceOperations.checkout يرفض
 *    ختماً قائماً). إقامة مكتملة أُعيد تفعيلها تُعامل إقامة
 *    متصلة صُحّحت مغادرتها، فتتولد لياليها حتى اليوم.
 *  • إعادة تفعيل ملغي: الختم يُبقى عمداً علامةَ فجوة معلّقة؛
 *    BookingDerivedRefreshService داخل معاملة الحفظ نفسها
 *    يحوّل أيام ما بعد الختم حتى ما قبل اليوم الفندقي الجاري
 *    إلى قبور ليالٍ موسومة (cancelled-gap) ثم يمسح الختم، فلا
 *    تُفوتر فترة الإلغاء وتتولد ليلة اليوم الجاري فصاعداً.
 *    ملغي إرثي بلا ختم: لا فجوة معلومة فيُمسح الفراغ كما هو
 *    (null) — فترة إلغائه غير قابلة للاستنتاج من الصف.
 */
internal object BookingStatusTransitions {

    private val CANCELLED_STATUSES = setOf("ملغي", "ملغى", "cancelled", "canceled")

    fun isCancelledStatus(status: String): Boolean =
        status.trim().lowercase() in CANCELLED_STATUSES

    fun resolve(
        existingStatus: String,
        existingActualCheckout: String?,
        formStatus: String,
        commitMoment: Long,
        checkinMillis: Long?
    ): BookingStatusTransition {
        val existingStamp = existingActualCheckout?.takeIf { it.isNotBlank() }
        val existingCompleted = StatusUtils.isBookingCompleted(existingStatus)
        val existingCancelled = isCancelledStatus(existingStatus)
        val formCompleted = StatusUtils.isBookingCompleted(formStatus)
        val formCancelled = isCancelledStatus(formStatus)
        val formActive = StatusUtils.isBookingActive(formStatus)

        fun stampNow(): BookingStatusTransition = BookingStatusTransition(
            actualCheckout = HotelTimeEngine.formatIso(commitMoment),
            calculatedNightsOverride = HotelTimeEngine.nightsWithCutoff(
                checkinMillis ?: commitMoment, commitMoment
            ),
            newlyStamped = true
        )

        return when {
            // إكمال أو إلغاء جديد: ختم الآن، أو إبقاء ختم قائم مقفل.
            (formCompleted && !existingCompleted) ||
                (formCancelled && !existingCancelled) ->
                if (existingStamp != null) {
                    BookingStatusTransition(actualCheckout = existingStamp)
                } else {
                    stampNow()
                }
            // إعادة تفعيل ملغي: الختم علامة فجوة معلّقة تُحوَّل
            // وتُمسح في BookingDerivedRefreshService (انظر أعلاه).
            formActive && existingCancelled ->
                BookingStatusTransition(actualCheckout = existingStamp)
            // إعادة تفعيل مكتمل/مختوم: مسح صريح موثّق (انظر أعلاه).
            formActive && (existingCompleted || existingStamp != null) ->
                BookingStatusTransition(actualCheckout = null)
            else -> BookingStatusTransition(actualCheckout = existingStamp)
        }
    }
}

@HiltViewModel
class BookingEditViewModel @Inject constructor(
    savedStateHandle: SavedStateHandle,
    private val bookingsRepository: BookingsRepository,
    private val nightsRepository: BookingNightsRepository,
    private val roomsRepository: RoomsRepository,
    private val blacklistRepository: BlacklistRepository,
    private val syncRepository: SyncRepository,
    private val financeOperations: BookingFinanceOperations,
    private val sessionManager: UserSessionManager,
    private val blacklistAlertService: BlacklistAlertService,
    private val transferReminder: TransferDecisionReminderStore,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val bookingId: Long = savedStateHandle.get<Long>("bookingId") ?: 0L
    private val preselectedRoom: String = savedStateHandle.get<String>("roomNumber") ?: ""

    /** مفتاحا idempotency ثابتان لطلب الإنشاء/الدفعة المقدمة عبر إعادة المحاولة وإعادة إنشاء الشاشة. */
    private val pendingBookingLocalUuid: String by lazy {
        savedStateHandle.get<String>(KEY_PENDING_BOOKING_UUID)?.takeIf { it.isNotBlank() }
            ?: UUID.randomUUID().toString().also {
                savedStateHandle[KEY_PENDING_BOOKING_UUID] = it
            }
    }
    private val pendingAdvancePaymentLocalUuid: String by lazy {
        savedStateHandle.get<String>(KEY_PENDING_ADVANCE_UUID)?.takeIf { it.isNotBlank() }
            ?: UUID.randomUUID().toString().also {
                savedStateHandle[KEY_PENDING_ADVANCE_UUID] = it
            }
    }

    private val _state = MutableStateFlow(
        BookingEditUiState(
            isLoading = true,
            isEdit = bookingId > 0,
            preselectedRoom = preselectedRoom,
            defaultStatus = defaultStatusByHour()
        )
    )
    val state: StateFlow<BookingEditUiState> = _state.asStateFlow()

    /** حارس حفظ مزدوج ذري — isSaving وحده يُضبط داخل coroutine فيمر سباق. */
    private val saveGuard = SingleFlightGuard()

    /** النموذج المعلّق بانتظار تأكيد Blacklist، وتطابقاته المعروضة. */
    private var pendingBlacklistForm: BookingEditForm? = null
    private var pendingTransferForm: BookingEditForm? = null
    private var pendingPreviewHotelDayKey: String? = null
    private var pendingCrossingAcknowledged: Boolean = false
    private var pendingTransferBlacklistConfirmed: Boolean = false
    private var confirmedBlacklistMatches:
        List<Pair<BlacklistEntry, BlacklistNameMatcher.Result>> = emptyList()

    init {
        transferReminder.lastDecision
            .onEach { last ->
                _state.update { it.copy(lastTransferDecision = last) }
            }
            .launchIn(viewModelScope)
        combine(bookingsRepository.getAll(), roomsRepository.getAll()) { bookings, rooms ->
            val editing = bookings.find { it.id == bookingId }
            // Dart l.1104-1110 — availableRooms: الغرف الشاغرة فقط مرتبة
            // بمقارنة نصية على رقم الغرفة (الغرفة الحالية للحجز تظهر في
            // الواجهة كعنصر «(الحالي)» وليس هنا).
            val available = rooms
                .filter { StatusUtils.isRoomAvailable(it.status) }
                .sortedBy { it.roomNumber }
            editing to available
        }.flowOn(Dispatchers.Default).onEach { (editing, available) ->
            _state.value = _state.value.copy(
                isLoading = false,
                booking = editing,
                availableRooms = available
            )
        }.launchIn(viewModelScope)

        // مؤشر المزامنة في AppBar — Dart StreamBuilder<SyncStatus>:
        // syncing → مؤشر دوّار، pending → سحابة رفع برتقالية، synced → سحابة خضراء.
        syncRepository.syncState.onEach { sync ->
            _state.value = _state.value.copy(isSyncing = sync.isSyncing)
        }.launchIn(viewModelScope)
        syncRepository.pendingCount().onEach { pending ->
            _state.value = _state.value.copy(pendingSyncCount = pending)
        }.launchIn(viewModelScope)
    }

    /** Dart l.145-151: 9:00–13:59 بتوقيت الفندق → «مؤقت»، وإلا «محجوزة». */
    private fun defaultStatusByHour(): String {
        val hour = HotelTimeEngine.hotelHour()
        return if (hour in 9..13) "مؤقت" else "محجوزة"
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

    private fun enqueueEvent(event: BookingEditEvent) {
        _state.update { it.copy(events = it.events.enqueue(event)) }
    }

    /**
     * Dart `_saveBooking` (l.560-873) مع عقد Blacklist الجديد (فحص #1):
     * تحقق، تطبيع هاتف، فحص تسلسل التواريخ، فحص القائمة السوداء بحوار
     * تأكيد قبل الحفظ وإقرار موثّق (لا منع حجز أبدًا)، حفظ، دفعة مقدمة
     * كـ deposit، تحديث إشغال الغرف، رفع فوري ثم مزامنة وإغلاق.
     */
    fun save(
        form: BookingEditForm,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        pendingPreviewHotelDayKey = previewHotelDayKey
        pendingCrossingAcknowledged = crossingAcknowledged
        saveInternal(form, blacklistConfirmed = false)
    }

    /** قرار نقل صريح: استمرار التعديل على الغرفة الجديدة أو إيقافه. */
    fun confirmTransferDecision(
        decision: com.marina.marina.domain.util.GuestSettlementEngine.TransferDecision
    ) {
        val form = pendingTransferForm ?: return
        pendingTransferForm = null
        // تذكير للمرة القادمة فقط؛ القرار الحالي صريح بضغطته.
        viewModelScope.launch { transferReminder.remember(decision) }
        _state.value = _state.value.copy(transferDecisionRequired = false)
        saveInternal(
            form, pendingTransferBlacklistConfirmed, decision,
            pendingPreviewHotelDayKey, pendingCrossingAcknowledged
        )
    }

    fun cancelTransferDecision() {
        pendingTransferForm = null
        _state.value = _state.value.copy(
            transferDecisionRequired = false, isSaving = false
        )
    }

    /**
     * «متابعة الحجز» في حوار Blacklist = إقرار موثّق: يُستأنف الحفظ
     * ويُسجَّل الإقرار بعد نجاحه بمفتاح bookingUuid × blacklistUuid.
     */
    fun confirmBlacklistAndSave() {
        val form = pendingBlacklistForm ?: return
        confirmedBlacklistMatches = _state.value.blacklistConfirmation
        pendingBlacklistForm = null
        _state.value = _state.value.copy(blacklistConfirmation = emptyList())
        saveInternal(
            form, blacklistConfirmed = true,
            previewHotelDayKey = pendingPreviewHotelDayKey,
            crossingAcknowledged = pendingCrossingAcknowledged
        )
    }

    /** إلغاء حوار Blacklist يوقف الحفظ دون منع دائم ودون إقرار. */
    fun cancelBlacklistConfirmation() {
        pendingBlacklistForm = null
        confirmedBlacklistMatches = emptyList()
        _state.value = _state.value.copy(
            blacklistConfirmation = emptyList(),
            isSaving = false
        )
    }

    private fun saveInternal(
        form: BookingEditForm,
        blacklistConfirmed: Boolean,
        transferDecision:
            com.marina.marina.domain.util.GuestSettlementEngine.TransferDecision? =
            null,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (_state.value.isSaving || _state.value.saved) return // Dart _isSaving double-tap guard.
        if (!saveGuard.tryAcquire()) return
        viewModelScope.launch {
          try {
            fun snack(text: String, kind: BookingEditSnackKind) {
                enqueueEvent(
                    BookingEditEvent.Snackbar(BookingEditSnackbar(text, kind))
                )
            }
            // ✅ تحقق النموذج — Dart l.565-577: نفس الرسالة الحمراء.
            if (form.guestName.trim().isEmpty() || form.guestIdNumber.trim().isEmpty()) {
                snack("يرجى تعبئة اسم النزيل ورقم الهوية", BookingEditSnackKind.RED)
                return@launch
            }
            if (form.roomNumber.trim().isEmpty()) {
                snack("مطلوب", BookingEditSnackKind.RED)
                return@launch
            }
            // ✅ تحقق الدفعة المقدمة — Dart l.505-519.
            if (form.hasAdvancePayment) {
                if (form.advanceAmount.trim().isEmpty()) {
                    snack("مطلوب عند تحديد دفعة مقدمة", BookingEditSnackKind.RED)
                    return@launch
                }
                val advance = CurrencyFormatter.parseAmount(form.advanceAmount)
                if (advance == null || advance <= 0) {
                    snack("المبلغ يجب أن يكون أكبر من صفر", BookingEditSnackKind.RED)
                    return@launch
                }
            }

            _state.value = _state.value.copy(isSaving = true)
            try {
                // لحظة التزام واحدة وصلاحيات من الجلسة الآن لا
                // من فتح الشاشة؛ عبور بلا إقرار يوقف الحفظ
                // ويبقى النموذج بإدخاله كما هو.
                val commitMoment = hotelDayClock?.nowMillis()
                    ?: System.currentTimeMillis()
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey,
                    HotelTimeEngine.hotelDayKey(commitMoment),
                    crossingAcknowledged
                )
                val existing = _state.value.booking
                val liveUser = sessionManager.currentUser.value
                check(
                    liveUser?.canPerform(
                        "bookings",
                        if (existing == null) "create" else "update"
                    ) == true
                ) { "سُحبت صلاحية حفظ الحجز — راجع مدير النظام" }
                if (form.hasAdvancePayment) {
                    check(
                        liveUser?.canPerform("payments", "create") == true
                    ) { "سُحبت صلاحية تسجيل الدفعة المقدمة" }
                }
                if (existing != null &&
                    !StatusUtils.isBookingCompleted(existing.status) &&
                    StatusUtils.isBookingCompleted(form.status)
                ) {
                    check(liveUser?.canCheckoutBookings == true) {
                        "سُحبت صلاحية تسجيل المغادرة"
                    }
                }
                val name = form.guestName.trim()
                val phone = normalizePhone(form.guestPhone)
                val nationality = form.guestNationality.trim().ifEmpty { "غير معروف" }
                val roomNumber = form.roomNumber.trim()
                val checkin = form.checkinDate.trim()
                val checkout = form.checkoutDate.trim().ifEmpty { null }
                val expectedNights = expectedNightsFor(form.checkinDate, form.checkoutDate, existing)

                // ✅ فحص تسلسل التواريخ — Dart l.592-602.
                val checkinMillis = HotelTimeEngine.parseDate(checkin)
                val checkoutMillis = checkout?.let { HotelTimeEngine.parseDate(it) }
                if (checkinMillis != null && checkoutMillis != null && checkoutMillis < checkinMillis) {
                    snack("تاريخ المغادرة يجب أن يكون بعد تاريخ الوصول", BookingEditSnackKind.RED)
                    _state.value = _state.value.copy(isSaving = false)
                    return@launch
                }

                val calculatedNights = when {
                    checkinMillis == null -> expectedNights
                    checkoutMillis == null && existing == null -> 1
                    else -> HotelTimeEngine.nightsWithCutoff(checkinMillis, checkoutMillis)
                }
                val notes = form.notes.trim().ifEmpty { null }

                // نقل غرفة بتعديلات سعر سارية: سؤال استمرار/إيقاف
                // صريح قبل أي كتابة — لا افتراضي صامت (خطة التسوية).
                if (existing != null && transferDecision == null &&
                    roomNumber != existing.roomNumber.trim() &&
                    existing.localUuid.isNotBlank()
                ) {
                    val adjustments = nightsRepository
                        .getActiveAdjustments(existing.localUuid)
                    val needsDecision = com.marina.marina.domain.util
                        .GuestSettlementEngine.transferNeedsDecision(
                            adjustments,
                            java.time.LocalDate.parse(
                                HotelTimeEngine.hotelDayKey(commitMoment)
                            )
                        )
                    if (needsDecision) {
                        pendingTransferForm = form
                        pendingTransferBlacklistConfirmed = blacklistConfirmed
                        _state.value = _state.value.copy(
                            isSaving = false,
                            transferDecisionRequired = true
                        )
                        return@launch
                    }
                }

                // فحص Blacklist قبل الحفظ (فحص #1): كل التطابقات
                // المنبِّهة غير المُقرّ بها تُعرض في حوار تأكيد ويتوقف
                // الحفظ؛ «متابعة» إقرار موثّق و«إلغاء» إيقاف بلا منع
                // دائم. التشابه ليس إثبات هوية ولا يمنع الحجز أبدًا.
                if (!blacklistConfirmed) {
                    val matches = blacklistRepository.findBlacklistMatches(
                        name, form.guestIdNumber.trim(), phone
                    )
                    val acknowledgements = existing?.localUuid
                        ?.takeIf { it.isNotBlank() }
                        ?.let { blacklistRepository.findAcknowledgements(it) }
                        ?: emptyList()
                    val unacknowledged = BlacklistAckPolicy.unacknowledgedAlerts(
                        matches,
                        ArabicNameMatcher.normalize(name),
                        acknowledgements
                    )
                    if (unacknowledged.isNotEmpty()) {
                        pendingBlacklistForm = form
                        _state.value = _state.value.copy(
                            isSaving = false,
                            blacklistConfirmation = unacknowledged,
                            canViewBlacklistSensitive =
                                sessionManager.currentUser.value
                                    ?.canManageRecords == true
                        )
                        return@launch
                    }
                }

                // الدفعة المقدمة تُبنى قبل الحفظ وتُكتب مع الحجز ذرياً:
                // فشلها لا يترك حجزاً محفوظاً بلا دفعة تُضاعف عند الإعادة.
                val advancePayment = if (form.hasAdvancePayment) {
                    val advanceAmount = CurrencyFormatter.parseAmount(form.advanceAmount) ?: 0.0
                    if (advanceAmount > 0) {
                        Payment(
                            bookingLocalId = existing?.id,
                            roomNumber = roomNumber,
                            amount = advanceAmount,
                            paymentDate = HotelTimeEngine.formatIso(commitMoment),
                            notes = form.advanceNotes.trim().ifEmpty { null },
                            paymentMethod = form.advanceMethod,
                            revenueType = "deposit",
                            localUuid = pendingAdvancePaymentLocalUuid
                        )
                    } else null
                } else null

                val newBookingId: Long
                if (existing == null) {
                    newBookingId = financeOperations.createBookingWithAdvance(
                        advancePayment = advancePayment,
                        booking =
                        Booking(
                            roomNumber = roomNumber,
                            guestName = name,
                            guestPhone = phone,
                            guestIdType = form.guestIdType,
                            guestIdNumber = form.guestIdNumber.trim(),
                            guestIdIssueDate = form.guestIdIssueDate.trim().ifEmpty { null },
                            guestIdIssuePlace = form.guestIdIssuePlace.trim().ifEmpty { null },
                            guestNationality = nationality,
                            guestAddress = form.guestAddress.trim().ifEmpty { null },
                            checkinDate = checkin,
                            checkoutDate = checkout,
                            status = form.status,
                            notes = notes,
                            expectedNights = expectedNights,
                            calculatedNights = calculatedNights,
                            hotelDayCheckin = checkinMillis?.let { HotelTimeEngine.hotelDayKey(it) },
                            localUuid = pendingBookingLocalUuid
                        )
                    )
                } else {
                    newBookingId = existing.id

                    // انتقال الحالة وختم actual_checkout من مصدر واحد
                    // (BookingStatusTransitions): إكمال/إلغاء يختم ويقفل
                    // الليالي، إعادة تفعيل مكتمل تمسح الختم صراحة فتتولد
                    // ليالٍ جديدة وتصبح المغادرة الثانية ممكنة، وإعادة
                    // تفعيل ملغي تُبقي الختم علامة فجوة تُحوَّل لقبور
                    // موسومة في إعادة بناء المشتقات داخل الحفظ نفسه.
                    val transition = BookingStatusTransitions.resolve(
                        existingStatus = existing.status,
                        existingActualCheckout = existing.actualCheckout,
                        formStatus = form.status,
                        commitMoment = commitMoment,
                        checkinMillis = checkinMillis
                    )
                    if (transition.newlyStamped &&
                        StatusUtils.isBookingCompleted(form.status)
                    ) {
                        // قرار المالك: الرصيد الدائن يُرد نقداً عند المغادرة
                        // بتأكيد صريح بالمبلغ — لا إكمال صامت من التعديل
                        // يبتلع الرصيد. يُوجَّه لشاشة مدفوعات الحجز حيث
                        // حوار المغادرة يعرض الرد ويسجله ذرياً. ختم قائم
                        // (ملغي مقفل → مكتمل) ليس مغادرة جديدة فلا توجيه
                        // لشاشة ترفض الختم القائم أصلاً.
                        val estimatedCredit = -(existing.remainingBalanceCached -
                            (advancePayment?.amount ?: 0.0))
                        if (estimatedCredit > 0) {
                            snack(
                                "للنزيل رصيد دائن ${estimatedCredit.toLong()} ريال يُرد نقداً " +
                                    "عند المغادرة — سجّل المغادرة من شاشة مدفوعات الحجز " +
                                    "لتأكيد الرد وتسجيله",
                                BookingEditSnackKind.ORANGE
                            )
                            _state.value = _state.value.copy(isSaving = false)
                            return@launch
                        }
                    }

                    // تغيير رقم الغرفة نقلٌ بالمقاطع: الماضي بسعر غرفته
                    // وتعديلاته، وقرار استمرار/إيقاف التعديل صريح أعلاه،
                    // والمدفوعات تبقى منسوبة لغرفتها التاريخية.
                    financeOperations.updateBookingWithAdvance(
                        advancePayment = advancePayment,
                        transferDecision = transferDecision,
                        actorName = sessionManager.currentUser.value?.name,
                        booking = existing.copy(
                            roomNumber = roomNumber,
                            guestName = name,
                            guestPhone = phone,
                            guestIdType = form.guestIdType,
                            guestIdNumber = form.guestIdNumber.trim(),
                            guestIdIssueDate = form.guestIdIssueDate.trim().ifEmpty { null },
                            guestIdIssuePlace = form.guestIdIssuePlace.trim().ifEmpty { null },
                            guestNationality = nationality,
                            guestAddress = form.guestAddress.trim().ifEmpty { null },
                            checkinDate = checkin,
                            checkoutDate = checkout,
                            // قيمة الانتقال نهائية شاملة المسح الصريح
                            // null عند إعادة تفعيل مكتمل — لا `?:` يعيد
                            // الختم القديم فيجمّد الحجز من جديد.
                            actualCheckout = transition.actualCheckout,
                            status = form.status,
                            notes = notes,
                            expectedNights = expectedNights,
                            calculatedNights = transition.calculatedNightsOverride
                                ?: calculatedNights
                        )
                    )
                }

                // ✅ رفع فوري (push-only) — Dart l.799-807 pushLocalChanges.
                launch { runCatching { syncRepository.pushOnly(silent = true) } }

                // ✅ تحديث إشغال الغرف بعد الحفظ — نظير Dart حرفياً
                // (`booking_edit.dart` l.1131: `await roomsRepo.refreshAllRoomOccupancy()`).
                // كان هنا تقريب موضعي للغرفتين المعنيتين فقط، يُستبدل بالمسح الشامل
                // الذي يعيد ضبط كل غرفة من الحجوزات النشطة (نفس دالة Dart نفسها).
                try {
                    roomsRepository.refreshAllRoomOccupancy()
                } catch (_: Exception) {
                    // Dart: dlog فقط — أخطاء الإشغال لا تُعطّل الحفظ.
                }

                // إقرار Blacklist الموثّق بعد نجاح الحفظ (فحص #1):
                // بمفتاح bookingUuid × blacklistUuid والمستخدم والوقت
                // والمستوى والملخص. فشل التسجيل لا يلغي الحجز لكنه
                // يُعلَن، وسيعيد التنبيه عند التعديل التالي.
                if (confirmedBlacklistMatches.isNotEmpty()) {
                    val bookingUuid = existing?.localUuid?.takeIf { it.isNotBlank() }
                        ?: bookingsRepository.getById(newBookingId)?.localUuid
                            ?.takeIf { it.isNotBlank() }
                    val performedBy = sessionManager.currentUser.value
                        ?.let { it.name.ifBlank { it.username } } ?: "unknown"
                    var ackFailed = bookingUuid == null
                    if (bookingUuid != null) {
                        for ((entry, result) in confirmedBlacklistMatches) {
                            if (entry.localUuid.isBlank()) {
                                ackFailed = true
                                continue
                            }
                            val recorded = runCatching {
                                blacklistRepository.recordAcknowledgement(
                                    BlacklistAcknowledgement(
                                        bookingUuid = bookingUuid,
                                        blacklistUuid = entry.localUuid,
                                        level = result.level,
                                        summary = result.summary(),
                                        guestNameNormalized =
                                            ArabicNameMatcher.normalize(name),
                                        identityMatch = result.identityMatch,
                                        phoneMatch = result.phoneMatch,
                                        performedBy = performedBy,
                                        timestampMillis =
                                            System.currentTimeMillis()
                                    )
                                )
                            }.isSuccess
                            if (!recorded) ackFailed = true
                        }
                    }
                    confirmedBlacklistMatches = emptyList()
                    if (ackFailed) {
                        snack(
                            "حُفظ الحجز لكن تعذّر توثيق إقرار مراجعة القائمة السوداء",
                            BookingEditSnackKind.ORANGE
                        )
                    }
                }
                // تحديث تنبيهات النزلاء الحاليين القائمة (شارة القائمة).
                blacklistAlertService.rescan()

                // أوفلاين أولاً: الحفظ المحلي اكتمل، فلا انتظار شبكة
                // قبل الإغلاق — المزامنة خلفية صامتة ومراقب outbox
                // وWorkManager يرفعان عند عودة الإنترنت.
                launch { runCatching { syncRepository.syncNow(silent = true) } }
                _state.update {
                    it.copy(
                        isSaving = false,
                        saved = true,
                        events = it.events.enqueue(BookingEditEvent.Saved)
                    )
                }
            } catch (e: IllegalStateException) {
                // خطأ منطقي (مثل: حجز مزدوج لنفس الغرفة) — Dart StateError l.849-858.
                _state.update {
                    it.copy(
                        isSaving = false,
                        events = it.events.enqueue(
                            BookingEditEvent.Snackbar(
                                BookingEditSnackbar(
                                    e.message ?: "فشل حفظ الحجز",
                                    kind = BookingEditSnackKind.RED_DARK
                                )
                            )
                        )
                    )
                }
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        isSaving = false,
                        events = it.events.enqueue(
                            BookingEditEvent.Snackbar(
                                BookingEditSnackbar(
                                    "فشل حفظ الحجز: $e",
                                    kind = BookingEditSnackKind.RED_DARK
                                )
                            )
                        )
                    )
                }
            }
          } finally {
            saveGuard.release()
          }
        }
    }

    /**
     * عدد الليالي المتوقع — Dart _recalculateExpectedNights (l.981-1000):
     * nightsWithCutoff(checkin, checkout ?? الآن) عند قابلية تحليل الوصول،
     * وإلا القيمة المخزّنة (أو 1 لحجز جديد).
     */
    private fun expectedNightsFor(checkinText: String, checkoutText: String, existing: Booking?): Int {
        val checkin = HotelTimeEngine.parseDate(checkinText.trim())
            ?: return existing?.expectedNights ?: 1
        val checkout = HotelTimeEngine.parseDate(checkoutText.trim())
        return HotelTimeEngine.nightsWithCutoff(checkin, checkout)
    }

    /**
     * Dart `_normalizePhone` (l.1152-1168) — أرقام فقط: حذف بادئة 00،
     * حذف الصفر الافتتاحي للطول 10، وإضافة بادئة 967 إن لم توجد.
     */
    private fun normalizePhone(value: String): String {
        val digitsOnly = CurrencyFormatter.normalizeDigits(value).filter { it in '0'..'9' }
        if (digitsOnly.isEmpty()) return value.trim()
        var normalized = digitsOnly
        if (normalized.startsWith("00") && normalized.length > 2) {
            normalized = normalized.substring(2)
        }
        if (normalized.startsWith("0") && normalized.length == 10) {
            normalized = normalized.substring(1)
        }
        if (normalized.startsWith("967")) return normalized
        return "967$normalized"
    }

    private companion object {
        const val KEY_PENDING_BOOKING_UUID = "pendingBookingLocalUuid"
        const val KEY_PENDING_ADVANCE_UUID = "pendingAdvanceLocalUuid"
    }
}
