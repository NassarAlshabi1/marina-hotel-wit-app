package com.marina.marina.presentation.rooms

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.data.repository.RoomPriceAdjustmentService
import com.marina.marina.data.repository.RoomPriceChangePreview
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.StatusUtils
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.UiMessage
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update

data class RoomsUiState(
    val isLoading: Boolean = false,
    val rooms: List<Room> = emptyList(),
    /** Room numbers that currently host an ACTIVE booking (Dart derives room
     *  occupancy from bookings, not the stored status). */
    val activeBookingRooms: Set<String> = emptySet(),
    /** Latest active booking per room — used to route occupied-room taps to
     *  the payment screen (Dart rooms_dashboard l.216-273). */
    val activeBookingByRoom: Map<String, Booking> = emptyMap(),
    val searchQuery: String = "",
    val error: String? = null,
    /** تأكيد تطبيق سعر جديد على الحجوزات النشطة (نظير Dart). */
    val pendingPriceChange: PendingRoomPriceChange? = null,
    val events: UiEventQueue<UiMessage> = UiEventQueue()
) {
    val filtered: List<Room>
        get() = if (searchQuery.isBlank()) rooms else rooms.filter {
            it.roomNumber.contains(searchQuery.trim()) || it.type.contains(searchQuery.trim(), ignoreCase = true)
        }

    /** Floor key = first character of the room number (Dart rooms l.35-57). */
    val floors: Map<String, List<Room>>
        get() = filtered.groupBy { room -> room.roomNumber.trim().take(1).ifBlank { "0" } }
            .toSortedMap(compareBy { CurrencyFormatter.parseWholeInt(it) ?: Int.MAX_VALUE })

    val total: Int get() = rooms.size
    val availableCount: Int get() = rooms.count { isEffectivelyAvailable(it) }
    val occupiedCount: Int get() = rooms.count { it.roomNumber in activeBookingRooms }
    val maintenanceCount: Int get() = rooms.count { StatusUtils.isRoomUnderMaintenance(it.status) }

    /** Dart effective availability: not maintenance, and no active booking. */
    fun isEffectivelyAvailable(room: Room): Boolean =
        !StatusUtils.isRoomUnderMaintenance(room.status) && room.roomNumber !in activeBookingRooms
}

/** سعر غرفة تغيّر وله حجوزات نشطة متأثرة بانتظار تأكيد المستخدم. */
data class PendingRoomPriceChange(
    val roomNumber: String,
    val oldPrice: Double,
    val newPrice: Double,
    val preview: RoomPriceChangePreview
)

@HiltViewModel
class RoomsViewModel @Inject constructor(
    private val roomsRepository: RoomsRepository,
    private val bookingsRepository: BookingsRepository,
    private val priceAdjustmentService: RoomPriceAdjustmentService,
    private val sessionManager: UserSessionManager,
    private val hotelDayClock: com.marina.marina.domain.util.HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(RoomsUiState(isLoading = true))
    private var observeJob: Job? = null
    val state: StateFlow<RoomsUiState> = _state.asStateFlow()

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
        observeJob = combine(
            roomsRepository.getAll(),
            bookingsRepository.getAll(),
            // عبور 14:01 يعيد اشتقاق حالة الغرف المفتوحة.
            hotelDayClock?.hotelDayKey
                ?: kotlinx.coroutines.flow.MutableStateFlow(
                    com.marina.marina.domain.util.HotelTimeEngine
                        .currentHotelDayKey()
                )
        ) { rooms, bookings, _ ->
            // Latest active booking per room (latest check-in wins).
            val activeByRoom = bookings
                .filter { StatusUtils.isBookingActive(it.status) }
                .sortedBy { it.checkinDate }
                .groupBy { it.roomNumber }
                .mapValues { (_, list) -> list.last() }
            rooms to activeByRoom
        }.flowOn(Dispatchers.Default).onEach { (rooms, activeByRoom) ->
            _state.value = _state.value.copy(
                isLoading = false,
                rooms = rooms,
                activeBookingRooms = activeByRoom.keys,
                activeBookingByRoom = activeByRoom,
                error = null
            )
        }.catch { e ->
            _state.value = _state.value.copy(
                isLoading = false, error = e.message ?: "تعذر تحميل الغرف"
            )
        }.launchIn(viewModelScope)
    }

    fun setSearchQuery(query: String) {
        _state.value = _state.value.copy(searchQuery = CurrencyFormatter.normalizeDigits(query))
    }

    /** Dart rooms_dashboard l.238-248 — an occupied room tap with no active booking. */
    fun onRoomWithoutBooking(room: Room) {
        _state.update { it.copy(events = it.events.enqueue(UiMessage("لا يوجد حجز محجوز للغرفة ${room.roomNumber}"))) }
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    fun saveRoom(room: Room) {
        viewModelScope.launch {
            try {
                if (room.id == 0L) {
                    roomsRepository.insert(room)
                    // Dart rooms_list l.643-659.
                    _state.update { it.copy(events = it.events.enqueue(UiMessage("تمت إضافة الغرفة ${room.roomNumber}"))) }
                } else {
                    val existing = _state.value.rooms.firstOrNull { it.id == room.id }
                    val oldPrice = existing?.price ?: room.price
                    roomsRepository.update(room)
                    _state.update { it.copy(events = it.events.enqueue(UiMessage("تم تحديث الغرفة ${room.roomNumber}"))) }
                    // تغيير سعر له حجوزات نشطة: معاينة ثم تأكيد تطبيق
                    // على الحجوزات (نظير Dart) — بلا متأثرين لا سجل
                    // price_adjustments ولا حوار.
                    if (CurrencyFormatter.truncate(oldPrice) !=
                        CurrencyFormatter.truncate(room.price)
                    ) {
                        val preview = priceAdjustmentService.previewPriceChange(
                            room.roomNumber, room.price
                        )
                        if (preview.bookingsAffected > 0) {
                            _state.update {
                                it.copy(
                                    pendingPriceChange = PendingRoomPriceChange(
                                        roomNumber = room.roomNumber,
                                        oldPrice = oldPrice,
                                        newPrice = room.price,
                                        preview = preview
                                    )
                                )
                            }
                        }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل حفظ الغرفة: ${e.message}", isError = true))) }
            }
        }
    }

    /** تأكيد تطبيق السعر الجديد على الحجوزات: سجل متزامن + إعادة حساب. */
    fun confirmPriceChange() {
        val pending = _state.value.pendingPriceChange ?: return
        _state.update { it.copy(pendingPriceChange = null) }
        viewModelScope.launch {
            try {
                val appliedBy = sessionManager.currentUser.value?.name
                    ?.takeIf { it.isNotBlank() } ?: "موظف"
                val result = priceAdjustmentService.applyRoomPriceChange(
                    roomNumber = pending.roomNumber,
                    oldPrice = pending.oldPrice,
                    newPrice = pending.newPrice,
                    appliedBy = appliedBy
                )
                _state.update {
                    it.copy(
                        events = it.events.enqueue(
                            if (result.success) {
                                UiMessage("تم تحديث أسعار الحجوزات بنجاح")
                            } else {
                                UiMessage(result.error ?: "تعذر تطبيق السعر", isError = true)
                            }
                        )
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        events = it.events.enqueue(
                            UiMessage("تعذر تطبيق السعر على الحجوزات: ${e.message}", isError = true)
                        )
                    )
                }
            }
        }
    }

    /** إلغاء التطبيق على الحجوزات: سعر الغرفة المحفوظ يبقى كما في Dart. */
    fun dismissPriceChange() {
        _state.update { it.copy(pendingPriceChange = null) }
    }

    /**
     * Dart quick status toggle (rooms_list l.425-456): blocked with the room
     * number AND the guest name when an active booking exists; success message
     * names the room and the new status.
     */
    fun toggleStatus(room: Room) {
        val active = _state.value.activeBookingByRoom[room.roomNumber]
        if (active != null) {
            _state.update { it.copy(events = it.events.enqueue(UiMessage("لا يمكن تحويل الغرفة ${room.roomNumber}: يوجد حجز نشط (${active.guestName})"))) }
            return
        }
        val newStatus = if (StatusUtils.isRoomAvailable(room.status)) "محجوزة" else "شاغرة"
        viewModelScope.launch {
            try {
                roomsRepository.update(room.copy(status = newStatus))
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم تغيير حالة الغرفة ${room.roomNumber} إلى $newStatus"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل حفظ الغرفة: ${e.message}", isError = true))) }
            }
        }
    }

    fun deleteRoom(room: Room) {
        viewModelScope.launch {
            try {
                roomsRepository.softDelete(room.id)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم حذف الغرفة ${room.roomNumber}"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) }
            }
        }
    }
}
