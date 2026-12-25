package com.marina.marina.presentation.guests

import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import androidx.room.withTransaction
import com.google.gson.Gson
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.AuditLogsDao
import com.marina.marina.data.local.dao.BookingNotesDao
import com.marina.marina.data.local.dao.BookingPriceAdjustmentsDao
import com.marina.marina.data.local.entity.AuditLogEntity
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.repository.BookingDerivedRefreshService
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.repository.BookingNightsRepository
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.common.AppSnackbar
import com.marina.marina.ui.theme.AppColors
import dagger.hilt.android.lifecycle.HiltViewModel
import java.util.UUID
import javax.inject.Inject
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

/** حالة شاشة إدارة الضيوف — نظير providers في settings_guests.dart. */
data class GuestsUiState(
    val isLoading: Boolean = true,
    val guests: List<GuestGroup> = emptyList(),
    val rooms: List<Room> = emptyList(),
    val loadError: String? = null,
    val isBusy: Boolean = false,
    val events: UiEventQueue<AppSnackbar> = UiEventQueue(),
    /** تعديلات السعر النشطة لكل حجز بمعرّفه المحلي. */
    val adjustmentsByBooking: Map<Long, List<BookingPriceAdjustment>> = emptyMap()
) {
    /** أسعار الغرف برقمها — نظير `roomPrices` في Dart l.76. */
    val roomPrices: Map<String, Double>
        get() = rooms.associate { it.roomNumber to it.price }
}

/** حقول تعديل الضيف الشخصية — نظير نموذج guest_edit_screen.dart. */
data class GuestEditFields(
    val name: String,
    val phone: String,
    val email: String,
    val nationality: String,
    val idType: String,
    val idNumber: String,
    val idIssueDate: String,
    val idIssuePlace: String,
    val address: String
)

/** تعديلات حجز واحد داخل شاشة تعديل الضيف (غرفة/دخول/خصم إداري). */
data class GuestBookingEdit(
    val bookingId: Long,
    val roomNumber: String,
    /** تاريخ الدخول الجديد `yyyy-MM-dd` أو null بلا تغيير. */
    val checkinDateOnly: String?,
    /** الخصم الإداري القديم متى عُدّل قسمه صراحة، وإلا null = لا كتابة. */
    val legacyDiscount: LegacyDiscountEdit?
)

/** تعديل كامل لتعديل سعر نشط من إدارة الضيوف. */
data class PriceAdjustmentEdit(
    val amount: Double,
    val effectiveHotelDay: String,
    val endHotelDay: String?,
    val adjustmentType: Int,
    val adjustmentMode: String,
    val reason: String?
)

data class LegacyDiscountEdit(
    val amount: Double,
    val type: String,
    val startDate: String?
)

/**
 * إدارة الضيوف — نظير `settings_guests.dart` + حفظ
 * `guest_edit_screen.dart`:
 *  • قائمة من الحجوزات النشطة فقط بلا سقف (watchActive)، مجمعة
 *    بالاسم+الهاتف، وأسعار الغرف من قائمة الغرف الحية.
 *  • الأفعال بصلاحيات الحجوزات الدقيقة: تعديل/تاريخ دخول/تعديل
 *    حجز بـ`bookings.update`، وحذف ضيف/حجز بـ`bookings.delete`،
 *    والحارس هنا أيضاً (لا زر الواجهة وحده) بنص Dart نفسه.
 *  • الحذف المرتبط ذرّي في معاملة واحدة: ملاحظات الحجز (اتحاد
 *    id/UUID) ثم إلغاء المدفوعات باستثناء حذف الحجز المسمّى ثم
 *    الديون ثم الحجز — كلها قبور/outbox بهوية UUID، وتحرير الغرف
 *    مستهدفاً فلا تُحرَّر غرفة بحجز نشط آخر.
 *  • تعديل تاريخ الدخول/بيانات الضيف عبر مستودع الحجوزات نفسه،
 *    فإعادة حساب الليالي والمبالغ والخصومات داخله كما Dart
 *    (bookingsRepo.update + derived refresh).
 *  • رفع فوري بعد كل كتلة كتابة (pushLocalChanges في Dart).
 */
@HiltViewModel
class GuestsViewModel @Inject constructor(
    private val db: AppDatabase,
    private val bookingsRepository: BookingsRepository,
    private val roomsRepository: RoomsRepository,
    private val paymentsRepository: PaymentsRepository,
    private val debtsRepository: DebtsRepository,
    private val bookingNotesDao: BookingNotesDao,
    private val auditLogsDao: AuditLogsDao,
    private val adjustmentsDao: BookingPriceAdjustmentsDao,
    private val nightsRepository: BookingNightsRepository,
    private val derivedRefresh: BookingDerivedRefreshService,
    private val outboxRepository: OutboxRepository,
    private val syncRepository: SyncRepository,
    private val sessionManager: UserSessionManager
) : ViewModel() {

    private val _state = MutableStateFlow(GuestsUiState())
    val state: StateFlow<GuestsUiState> = _state.asStateFlow()

    private var observeJob: Job? = null

    private companion object {
        const val TAG = "GuestsViewModel"
    }

    init {
        observe()
    }

    private fun observe() {
        observeJob?.cancel()
        observeJob = combine(
            bookingsRepository.watchActive(),
            roomsRepository.getAll(),
            adjustmentsDao.getAll()
        ) { bookings, rooms, adjustments ->
            // فهرسة التعديلات النشطة مرة واحدة بدل مسحها لكل حجز
            // O(حجوزات×تعديلات): بالمعرّف المحلي وبروابط UUID معاً،
            // مع حفظ ترتيب المصدر وإزالة التكرار عند مطابقة الرابطين.
            val active = adjustments.filter { it.isActive && it.deletedAt == null }
            val indexed = active.withIndex().toList()
            val byLocalId = indexed.groupBy { it.value.bookingLocalId }
            val byUuid = HashMap<String, MutableList<IndexedValue<BookingPriceAdjustmentEntity>>>()
            for (entry in indexed) {
                byUuid.getOrPut(entry.value.bookingLocalUuid) { mutableListOf() }.add(entry)
                entry.value.bookingUuid?.let { uuid ->
                    if (uuid != entry.value.bookingLocalUuid) {
                        byUuid.getOrPut(uuid) { mutableListOf() }.add(entry)
                    }
                }
            }
            val byBooking = bookings.associate { booking ->
                val uuid = booking.localUuid.ifBlank { null }
                val matches = ArrayList(byLocalId[booking.id].orEmpty())
                if (uuid != null) matches.addAll(byUuid[uuid].orEmpty())
                booking.id to matches.distinctBy { it.index }
                    .sortedBy { it.index }
                    .map { it.value.toDomain() }
            }
            Triple(GuestGrouping.group(bookings), rooms, byBooking)
        }.flowOn(Dispatchers.Default).onEach { (guests, rooms, byBooking) ->
            _state.value = _state.value.copy(
                isLoading = false,
                guests = guests,
                rooms = rooms,
                adjustmentsByBooking = byBooking,
                loadError = null
            )
        }.catch { e ->
            _state.value = _state.value.copy(
                isLoading = false,
                loadError = e.toString()
            )
        }.launchIn(viewModelScope)
    }

    /** نظير RefreshIndicator: إعادة اشتراك المصدرين. */
    fun refresh() {
        _state.value = _state.value.copy(isLoading = true, loadError = null)
        observe()
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    fun showMessage(text: String, isError: Boolean = false) {
        _state.update { it.copy(events = it.events.enqueue(AppSnackbar(text, if (isError) AppColors.DangerActionColor else null))) }
    }

    /**
     * نظير `_canPerformBookingAction` (settings_guests.dart
     * l.683-694): فحص الفعل الدقيق على الحجوزات ورسالة الرفض نفسها.
     */
    fun canPerformBookingAction(action: String): Boolean {
        val allowed = sessionManager.currentUser.value
            ?.canPerform("bookings", action) == true
        if (!allowed) {
            showMessage(
                "ليست لديك صلاحية لتنفيذ هذا الإجراء على الحجوزات",
                isError = true
            )
        }
        return allowed
    }

    /** تعديل كامل لتعديل سعر نشط — بصلاحية payments.discount حصراً. */
    fun editAdjustment(adjustment: BookingPriceAdjustment, edit: PriceAdjustmentEdit) {
        if (sessionManager.currentUser.value?.canDiscountPayments != true) {
            showMessage("ليست لديك صلاحية تعديل الخصم أو الزيادة", isError = true)
            return
        }
        runBusy(
            success = "تم تعديل تعديل السعر وإعادة حساب الحجز",
            successColor = AppColors.SuccessActionColor,
            failurePrefix = "فشل تعديل تعديل السعر"
        ) {
            db.withTransaction {
                val bookingId = nightsRepository.updateAdjustment(
                    localUuid = adjustment.localUuid,
                    amount = edit.amount,
                    effectiveHotelDay = edit.effectiveHotelDay,
                    endHotelDay = edit.endHotelDay,
                    adjustmentType = edit.adjustmentType,
                    adjustmentMode = edit.adjustmentMode,
                    reason = edit.reason
                )
                // قرار المالك: عند تعديل السعر تُرفع الليالي المعاد
                // بناؤها وإجماليات الحجز مع التعديل؛ المزامنة العادية
                // والتوليد التلقائي بلا رفع ليالٍ.
                derivedRefresh.refreshForBookingId(
                    bookingId, enqueueOutbox = true, uploadBookingTotals = true
                )
                writeAdjustmentAudit(
                    operationType = "price_adjustment_edit",
                    adjustment = adjustment,
                    previous = adjustmentAuditState(adjustment),
                    newState = adjustmentAuditState(
                        adjustment.copy(
                            amount = edit.amount,
                            effectiveHotelDay = edit.effectiveHotelDay,
                            endHotelDay = edit.endHotelDay,
                            adjustmentType = edit.adjustmentType,
                            adjustmentMode = edit.adjustmentMode,
                            reason = edit.reason
                        )
                    ),
                    amountImpact = signedAdjustmentAmount(
                        edit.adjustmentType, edit.amount
                    ) - signedAdjustmentAmount(
                        adjustment.adjustmentType ?: 0, adjustment.amount
                    )
                )
            }
        }
    }

    /** إلغاء تعديل سعر نشط بتعطيله — بصلاحية payments.discount حصراً. */
    fun cancelAdjustment(adjustment: BookingPriceAdjustment) {
        if (sessionManager.currentUser.value?.canDiscountPayments != true) {
            showMessage("ليست لديك صلاحية إلغاء الخصم أو الزيادة", isError = true)
            return
        }
        runBusy(
            success = "تم إلغاء تعديل السعر وإعادة حساب الحجز",
            successColor = AppColors.SuccessActionColor,
            failurePrefix = "فشل إلغاء تعديل السعر"
        ) {
            db.withTransaction {
                val bookingId = nightsRepository.deactivateAdjustmentByUuid(
                    adjustment.localUuid,
                    sessionManager.currentUser.value?.name
                )
                derivedRefresh.refreshForBookingId(
                    bookingId, enqueueOutbox = true, uploadBookingTotals = true
                )
                writeAdjustmentAudit(
                    operationType = "price_adjustment_cancel",
                    adjustment = adjustment,
                    previous = adjustmentAuditState(adjustment),
                    newState = adjustmentAuditState(adjustment.copy(isActive = false)),
                    amountImpact = -signedAdjustmentAmount(
                        adjustment.adjustmentType ?: 0, adjustment.amount
                    )
                )
            }
        }
    }

    private fun signedAdjustmentAmount(type: Int, amount: Double): Long =
        (if (type == 1) amount else -amount).toLong()

    private fun adjustmentAuditState(adj: BookingPriceAdjustment): Map<String, Any?> =
        mapOf(
            "amount" to adj.amount,
            "effective_hotel_day" to adj.effectiveHotelDay,
            "end_hotel_day" to adj.endHotelDay,
            "adjustment_type" to adj.adjustmentType,
            "adjustment_mode" to adj.adjustmentMode,
            "reason" to adj.reason,
            "is_active" to adj.isActive,
            "booking_uuid" to (adj.bookingUuid ?: adj.bookingLocalUuid)
        )

    /** سجل تدقيق مزامَن داخل معاملة التعديل نفسها: من عدّل ومتى وقبل/بعد. */
    private suspend fun writeAdjustmentAudit(
        operationType: String,
        adjustment: BookingPriceAdjustment,
        previous: Map<String, Any?>,
        newState: Map<String, Any?>,
        amountImpact: Long
    ) {
        val nowMillis = System.currentTimeMillis()
        val now = SyncEpochs.nowSeconds()
        val uuid = UUID.randomUUID().toString()
        val entity = AuditLogEntity(
            operationType = operationType,
            action = operationType,
            entityType = "booking_price_adjustments",
            entityUuid = adjustment.localUuid,
            entityId = null,
            previousState = Gson().toJson(previous),
            newState = Gson().toJson(newState),
            changedFields = Gson().toJson(
                previous.keys.filter { previous[it] != newState[it] }
            ),
            performedBy = sessionManager.currentUser.value?.name
                ?.takeIf { it.isNotBlank() } ?: "unknown",
            hotelDayKey = HotelTimeEngine.currentHotelDayKey(),
            timestamp = now,
            timestampIso = HotelTimeEngine.formatIso(nowMillis),
            isFinancial = true,
            amountImpact = amountImpact,
            localUuid = uuid,
            createdAt = now,
            updatedAt = now,
            lastModified = now,
            lastModifiedEpoch = now
        )
        auditLogsDao.insert(entity)
        outboxRepository.enqueueObject("audit_logs", "insert", uuid, entity)
    }

    /** حذف حجز فردي من السجل — نظير `_deleteBooking` (l.714-808). */
    fun deleteBooking(booking: Booking) {
        if (!canPerformBookingAction("delete")) return
        runBusy(
            success = "تم حذف الحجز وكل البيانات المرتبطة به",
            successColor = AppColors.SuccessActionColor,
            failurePrefix = "فشل حذف الحجز"
        ) {
            db.withTransaction {
                deleteBookingCascade(booking)
                if (StatusUtils.isBookingActive(booking.status)) {
                    freeRoomIfNoActiveBooking(booking.roomNumber)
                }
            }
        }
    }

    /**
     * حذف الضيف وكل بياناته — نظير `_deleteGuest` (l.1236-1375):
     * checkout للحجوزات النشطة أولاً ثم حذف المرتبط والحجوزات،
     * الكل داخل معاملة واحدة، وتحرير غرف الضيف مستهدفاً
     * (بدل تحرير يدوي قد يحرر غرفة حجز نشط آخر).
     */
    fun deleteGuest(guest: GuestGroup) {
        if (!canPerformBookingAction("delete")) return
        if (guest.bookings.isEmpty()) return
        runBusy(
            success = "تم حذف الضيف وجميع البيانات المرتبطة مع checkout للحجوزات النشطة",
            failurePrefix = "فشل الحذف"
        ) {
            val nowIso = HotelTimeEngine.formatIso(System.currentTimeMillis())
            db.withTransaction {
                for (booking in guest.bookings) {
                    if (StatusUtils.isBookingActive(booking.status)) {
                        bookingsRepository.checkout(
                            booking.id,
                            status = "مكتمل",
                            actualCheckout = nowIso
                        )
                    }
                }
                for (booking in guest.bookings) {
                    deleteBookingCascade(booking)
                }
                // تحرير غرف الضيف فقط (Dart l.1285-1290 + l.1353-1362)
                // بشرط ألا يبقى عليها حجز نشط آخر.
                for (roomNumber in guest.bookings
                    .map { it.roomNumber.trim() }
                    .filter { it.isNotEmpty() }
                    .toSet()
                ) {
                    freeRoomIfNoActiveBooking(roomNumber)
                }
            }
        }
    }

    /**
     * سلسلة حذف حجز واحد داخل معاملة المستدعي: ملاحظات ← مدفوعات
     * (إلغاء) ← ديون ← الحجز. فحص صلاحية إلغاء الدفعات قبل أي
     * كتابة حتى لا يبدأ حذف لا يستطيع إكمال مدفوعاته.
     */
    private suspend fun deleteBookingCascade(booking: Booking) {
        val bookingUuid = booking.localUuid.ifBlank { null }
        val payments = paymentsRepository.getByBookingOnce(booking.id)
        val hasLivePayment = payments.any { !it.isVoided }
        if (hasLivePayment &&
            sessionManager.currentUser.value?.canVoidPayments != true
        ) {
            throw IllegalStateException(
                "ليست لديك صلاحية إلغاء دفعات هذا الحجز — راجع مدير النظام"
            )
        }

        val now = SyncEpochs.nowSeconds()
        val notes = bookingNotesDao.getByBookingOrUuidOnce(booking.id, bookingUuid)
        for (note in notes) {
            // قبر بلا UUID لا يصل الخادم بهوية: ولّد واحفظ في الصف.
            val noteUuid = note.localUuid.ifBlank { UUID.randomUUID().toString() }
            bookingNotesDao.softDelete(
                note.id,
                deletedAt = now,
                updatedAt = now,
                lastModified = now
            )
            val deleted = note.copy(
                localUuid = noteUuid,
                // إكمال رابط الأب العابر للأجهزة من الحجز نفسه.
                bookingUuidCache = note.bookingUuidCache?.ifBlank { bookingUuid }
                    ?: bookingUuid,
                deletedAt = now,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = note.version + 1
            )
            if (deleted.localUuid != note.localUuid ||
                deleted.bookingUuidCache != note.bookingUuidCache
            ) {
                bookingNotesDao.update(deleted)
            }
            // Dart يدرج op=update لقبر الملاحظة (deletedAt يصل الطرف
            // الآخر تحديثاً لا حذف مستند).
            outboxRepository.enqueueObject(
                "booking_notes", "update", noteUuid, deleted,
                baseObject = note
            )
        }

        for (payment in payments) {
            if (payment.isVoided) continue
            paymentsRepository.softDelete(
                payment.id,
                voidReason = "حُذف الحجز",
                allowOutsideCurrentHotelDayForBookingDeletion = true
            )
        }

        val debts = debtsRepository.getByBookingOnce(booking.id, bookingUuid)
        for (debt in debts) {
            debtsRepository.softDelete(debt.id)
        }

        // أولاً إلغاء التعديلات النشطة بهويتها مع توثيق من ألغاها
        // (cancelledBy/cancelledAt يبقيان في صف القبر التالي)، ثم
        // الحذف الشامل: تعديلات السعر والليالي حذف ناعم + tombstone
        // لكل صف حي — بما فيه المعطّل للتو وبلا UUID والمرتبط
        // بالمعرّف المحلي فقط — داخل المعاملة نفسها، بلا يتامى.
        if (bookingUuid != null) {
            val activeAdjustments = nightsRepository.getActiveAdjustments(bookingUuid)
            val cancelledBy = sessionManager.currentUser.value?.name
            for (adj in activeAdjustments) {
                if (adj.localUuid.isNotBlank()) {
                    nightsRepository.deactivateAdjustmentByUuid(adj.localUuid, cancelledBy)
                }
            }
        }
        nightsRepository.softDeleteAdjustmentsAndNightsForBooking(
            booking.id, bookingUuid
        )

        bookingsRepository.softDelete(booking.id)
    }

    /**
     * تعديل تواريخ دخول حجوزات الضيف — نظير حفظ `_editCheckinDate`
     * (l.1126-1163): تحديث كل حجز تغيّر تاريخه/وقته ثم إعادة
     * الحساب داخل مستودع الحجوزات، ورفع فوري عند وجود تغيير.
     */
    fun updateCheckinDates(guest: GuestGroup, newDates: Map<Long, String>) {
        if (!canPerformBookingAction("update")) return
        viewModelScope.launch {
            if (_state.value.isBusy) return@launch
            _state.value = _state.value.copy(isBusy = true)
            try {
                // ذرّية على مستوى الضيف: فشل حجز ثانٍ يتراجع بالأول.
                var hasChanges = false
                db.withTransaction {
                    for (booking in guest.bookings) {
                        val newDate = newDates[booking.id] ?: continue
                        if (!checkinChanged(newDate, booking.checkinDate)) continue
                        val current = bookingsRepository.getById(booking.id) ?: continue
                        bookingsRepository.update(current.copy(checkinDate = newDate))
                        hasChanges = true
                    }
                }
                if (hasChanges) {
                    pushToCloud()
                    _state.update { it.copy(events = it.events.enqueue(AppSnackbar(
                            "تم تعديل تاريخ الدخول وإعادة حساب المبالغ بنجاح",
                            AppColors.SuccessActionColor
                        ))) }
                }
            } catch (e: Exception) {
                showMessage("تعذر تعديل تاريخ الدخول: ${e.message}", isError = true)
            } finally {
                _state.value = _state.value.copy(isBusy = false)
            }
        }
    }

    /** هل تغيّر يوم الدخول أو وقته (دقيقة)؟ نظير مقارنة Dart l.1138-1145. */
    private fun checkinChanged(newDate: String, oldDate: String): Boolean {
        if (newDate.substringBefore('T') != oldDate.substringBefore('T')) return true
        val newTime = newDate.substringAfter('T', "").take(5)
        val oldTime = oldDate.substringAfter('T', "").take(5)
        return newTime.isNotEmpty() && oldTime.isNotEmpty() && newTime != oldTime
    }

    /**
     * حفظ تعديل الضيف — نظير `_saveChanges` في guest_edit_screen
     * (l.198-359): تحديث بيانات الضيف على كل حجوزاته، والغرفة/
     * تاريخ الدخول/الخصم الإداري لكل حجز، ثم إعادة الحساب داخل
     * المستودع وقلب حالات الغرف عند نقل. المدفوعات لا تُنقل
     * غرفتها (قرار المالك في Kotlin: نسبة إيرادها التاريخية تبقى)،
     * وتعديلات السعر تنتقل داخل تحديث الحجز نفسه.
     *
     * @return عبر [onDone] نجاح الحفظ لإغلاق المحرر كما Dart.
     */
    fun saveGuestEdit(
        guest: GuestGroup,
        fields: GuestEditFields,
        bookingEdits: List<GuestBookingEdit>,
        onDone: (Boolean) -> Unit
    ) {
        if (!canPerformBookingAction("update")) {
            onDone(false)
            return
        }
        viewModelScope.launch {
            if (_state.value.isBusy) {
                onDone(false)
                return@launch
            }
            _state.value = _state.value.copy(isBusy = true)
            try {
                val editsById = bookingEdits.associateBy { it.bookingId }
                var hasRoomChanges = false
                val roomMoves = mutableListOf<Pair<String, String>>()
                db.withTransaction {
                    for (booking in guest.bookings) {
                        val current = bookingsRepository.getById(booking.id)
                            ?: continue
                        val edit = editsById[booking.id]
                        val newRoom = edit?.roomNumber?.trim()
                            ?.ifEmpty { current.roomNumber }
                            ?: current.roomNumber
                        if (newRoom != current.roomNumber) {
                            hasRoomChanges = true
                            roomMoves.add(current.roomNumber to newRoom)
                        }
                        val newCheckin = edit?.checkinDateOnly?.let { dateOnly ->
                            // الحفاظ على وقت الدخول الأصلي (حوار تاريخ
                            // الدخول في Dart يفعل ذلك؛ محرر الضيف كان
                            // يفقده بكتابة التاريخ وحده).
                            val oldTime = current.checkinDate
                                .substringAfter('T', "")
                            if (oldTime.isEmpty()) dateOnly else "${dateOnly}T$oldTime"
                        }
                        val legacy = edit?.legacyDiscount
                        bookingsRepository.update(
                            current.copy(
                                guestName = fields.name.trim(),
                                guestPhone = fields.phone.trim(),
                                guestEmail = fields.email.trim().ifEmpty { null },
                                guestNationality = fields.nationality.trim()
                                    .ifEmpty { current.guestNationality },
                                guestIdType = fields.idType,
                                guestIdNumber = fields.idNumber.trim(),
                                guestIdIssueDate = fields.idIssueDate.trim()
                                    .ifEmpty { null },
                                guestIdIssuePlace = fields.idIssuePlace.trim()
                                    .ifEmpty { null },
                                guestAddress = fields.address.trim()
                                    .ifEmpty { null },
                                roomNumber = newRoom,
                                checkinDate = newCheckin ?: current.checkinDate,
                                discount = legacy?.amount ?: current.discount,
                                discountType = legacy?.type ?: current.discountType,
                                discountStartDate = if (legacy != null) {
                                    legacy.startDate
                                } else {
                                    current.discountStartDate
                                }
                            )
                        )
                    }
                    // Dart l.299-308: تحرير القديمة وإشغال الجديدة
                    // للحجز النشط — مستهدفاً، وبشرط خلو القديمة من
                    // حجز نشط آخر، وبلا قلب غرف صيانة لا علاقة لها.
                    for ((oldRoom, newRoom) in roomMoves) {
                        freeRoomIfNoActiveBooking(oldRoom)
                        val target = roomsRepository.getByNumber(newRoom)
                        if (target != null &&
                            !StatusUtils.isRoomOccupied(target.status)
                        ) {
                            roomsRepository.updateStatus(target.id, "محجوزة")
                        }
                    }
                }
                pushToCloud()
                _state.update { it.copy(events = it.events.enqueue(AppSnackbar(
                        if (hasRoomChanges) {
                            "تم تحديث بيانات الضيف ونقل البيانات المالية بنجاح"
                        } else {
                            "تم تحديث بيانات الضيف بنجاح"
                        },
                        AppColors.SuccessActionColor
                    ))) }
                onDone(true)
            } catch (e: Exception) {
                showMessage("تعذر حفظ التغييرات: ${e.message}", isError = true)
                onDone(false)
            } finally {
                _state.value = _state.value.copy(isBusy = false)
            }
        }
    }

    /**
     * تحرير غرفة بعد حذف/نقل حجزها: «شاغرة» فقط متى لم يبقَ عليها
     * حجز نشط آخر ولم تكن شاغرة/صيانة أصلاً — نظير `freeRoom` في
     * Dart (l.1278-1283) مع حارس الحجز النشط الآخر الذي يفتقده.
     */
    private suspend fun freeRoomIfNoActiveBooking(roomNumber: String) {
        val trimmed = roomNumber.trim()
        if (trimmed.isEmpty()) return
        if (bookingsRepository.getActiveBookingForRoom(trimmed) != null) return
        val room = roomsRepository.getByNumber(trimmed) ?: return
        if (StatusUtils.isRoomAvailable(room.status) ||
            StatusUtils.isRoomUnderMaintenance(room.status)
        ) {
            return
        }
        roomsRepository.updateStatus(room.id, "شاغرة")
    }

    private fun runBusy(
        success: String,
        successColor: androidx.compose.ui.graphics.Color? = null,
        failurePrefix: String,
        block: suspend () -> Unit
    ) {
        viewModelScope.launch {
            if (_state.value.isBusy) return@launch
            _state.value = _state.value.copy(isBusy = true)
            try {
                block()
                pushToCloud()
                _state.update { it.copy(events = it.events.enqueue(AppSnackbar(success, successColor))) }
            } catch (e: Exception) {
                showMessage("$failurePrefix: ${e.message}", isError = true)
            } finally {
                _state.value = _state.value.copy(isBusy = false)
            }
        }
    }

    /** رفع فوري بعد كتلة الكتابة — نظير `pushLocalChanges` في Dart. */
    private fun pushToCloud() {
        viewModelScope.launch {
            try {
                syncRepository.pushOnlyOutcome(silent = true)
            } catch (e: Exception) {
                // الرفع الفاشل يبقى في outbox للمحاولة التلقائية التالية.
                Log.w(TAG, "فشل الرفع الفوري بعد كتابة الضيوف/تعديلات السعر", e)
            }
        }
    }
}
