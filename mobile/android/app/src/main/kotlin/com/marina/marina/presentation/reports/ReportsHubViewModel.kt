package com.marina.marina.presentation.reports

import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.ExpensesDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.domain.model.CountedPaymentPredicate
import com.marina.marina.domain.model.SyncUiState
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.repository.ExpensesRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.common.UiEventQueue
import dagger.hilt.android.lifecycle.HiltViewModel
import java.util.Calendar
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * التقارير (hub) — port 1:1 من `reports_screen.dart` (فرع
 * feat/cloudflare-sync-execution): مؤشرات سريعة لليوم الفندقي +
 * الرسوم الثلاثة الحقيقية + اختصارات التقارير.
 *
 * ✅ (2026-09-22 في Dart — منقول هنا) إصلاح الرسوم الثلاثة الكاذبة:
 * 1) «الإشغال اليومي (آخر 7 أيام)»: احتلال فعلي لكل يوم من آخر 7 أيام
 *    فندقية من تداخل الحجوزات (دخول ≤ اليوم < خروج).
 * 2) «أعلى الغرف إشغالاً»: عدد ليالي الاحتلال لكل غرفة في آخر 30 يوم
 *    فندقي، مرتبة تنازلياً.
 * 3) «الإيرادات مقابل المصروفات (الشهر)»: نطاق الشهر الفندقي كاملاً
 *    عبر نفس DAOs التقارير (listFilteredByHotelDay).
 */
data class ReportsHubUiState(
    val isLoading: Boolean = true,
    val loadError: String? = null,
    val hotelDayKey: String = "",
    val income: Double = 0.0,
    val expenses: Double = 0.0,
    val net: Double = 0.0,
    val totalRooms: Int = 0,
    val occupiedRooms: Int = 0,
    val activeBookings: Int = 0,
    val unsettledDebts: Int = 0,
    val unsettledDebtsTotal: Double = 0.0,
    // ── الرسوم الثلاثة ──
    /** الإشغال اليومي (آخر 7 أيام) — نسبة 0..100، الأقدم إلى الأحدث. */
    val dailyOccupancy: List<Int> = emptyList(),
    /** إيرادات الشهر الفندقي الحالي (عقد التقارير نفسه). */
    val monthIncome: Double = 0.0,
    /** مصروفات الشهر الفندقي الحالي. */
    val monthExpense: Double = 0.0,
    /** أعلى الغرف إشغالاً — (رقم الغرفة، ليالي الاحتلال) بترتيب تنازلي. */
    val topRooms: List<Pair<String, Int>> = emptyList()
) {
    val occupancyPercent: Int
        get() = if (totalRooms > 0) (occupiedRooms * 100 / totalRooms) else 0
}

/** حد شاشة واحد (سناك-بار) — نظير SnackBarHelper في Dart. */
data class ReportsHubEvent(val message: String, val kind: EventKind) {
    enum class EventKind { SUCCESS, WARNING, ERROR }
}

private data class ReportsHubParts(
    val payments: List<com.marina.marina.data.local.entity.PaymentEntity>,
    val expenses: List<com.marina.marina.domain.model.Expense>,
    val debts: List<com.marina.marina.domain.model.Debt>,
    val rooms: List<com.marina.marina.domain.model.Room>,
    val bookingEntities: List<com.marina.marina.data.local.entity.BookingEntity>
)

@HiltViewModel
class ReportsHubViewModel @Inject constructor(
    private val expensesRepository: ExpensesRepository,
    private val debtsRepository: DebtsRepository,
    private val roomsRepository: RoomsRepository,
    private val paymentsDao: PaymentsDao,
    private val expensesDao: ExpensesDao,
    private val bookingsDao: BookingsDao,
    private val syncRepository: SyncRepository,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(ReportsHubUiState())
    val state: StateFlow<ReportsHubUiState> = _state.asStateFlow()

    /**
     * أحداث عابرة بطابور بهوية (UiEventQueue كالبقية): حدث يصل أثناء
     * غياب المجمّع (تدوير/مغادرة مؤقتة) يبقى منتظرًا ولا يضيع كما في
     * SharedFlow بلا replay، والاستهلاك بالهوية لا يمسح حدثًا أحدث.
     */
    private val _events = MutableStateFlow(UiEventQueue<ReportsHubEvent>())
    val events: StateFlow<UiEventQueue<ReportsHubEvent>> = _events

    private fun enqueueEvent(event: ReportsHubEvent) {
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

    init {
        // المؤشرات السريعة — تيارات حية (نظير _loadData المالي + الغرف).
        combine(
            combine(
                paymentsDao.getAll(),
                expensesRepository.getAll(),
                debtsRepository.getAll(),
                roomsRepository.getAll(),
                bookingsDao.getAll()
            ) { payments, expenses, debts, rooms, bookingEntities ->
                ReportsHubParts(
                    payments, expenses, debts, rooms, bookingEntities
                )
            },
            // عبور 14:01 يعيد حساب مؤشرات اليوم والرسوم.
            hotelDayClock?.hotelDayKey
                ?: kotlinx.coroutines.flow.MutableStateFlow(
                    HotelTimeEngine.currentHotelDayKey()
                )
        ) { parts, hotelDay ->
            val payments = parts.payments
            val expenses = parts.expenses
            val debts = parts.debts
            val rooms = parts.rooms
            val bookingEntities = parts.bookingEntities
            // اليوم الفندقي بالمفتاح المحلول (المخزّن يغلب، والغائب/
            // الفارغ يُشتق من وقت التسجيل بحدّ 14:01) — لا بادئة
            // التاريخ التقويمي. الملغاة والمعلّقة خارج الاحتساب.
            // مسند محسوب موحّد: DAO يستبعد is_voided فقط، فعلامتا
            // voided_at/void_reason ورد مغادرة حجز نشط تُصفّى هنا.
            val countedPredicate = CountedPaymentPredicate(
                activeBookingUuids = bookingEntities
                    .filter { it.deletedAt == null && it.actualCheckout.isNullOrBlank() }
                    .mapNotNull {
                        it.localUuid.trim().takeIf { uuid -> uuid.isNotEmpty() }
                    }
                    .toSet(),
                activeBookingIds = bookingEntities
                    .filter { it.deletedAt == null && it.actualCheckout.isNullOrBlank() }
                    .map { it.id }
                    .toSet()
            )
            val dayIncome = payments.map { it.toDomain() }.filter {
                countedPredicate(it) &&
                    HotelTimeEngine.resolvePaymentHotelDayKey(
                        it.hotelDayKey, it.paymentDate
                    ) == hotelDay
            }.sumOf { it.amount }
            val dayExpenses = expenses.filter {
                HotelTimeEngine.resolvePaymentHotelDayKey(it.hotelDayKey, it.date) ==
                    hotelDay
            }.sumOf { it.amount }
            val unsettled = debts.filter { !it.isSettled }
            // Dart l.127-136: occupancy = busy rooms / total rooms.
            val busy = rooms.count { StatusUtils.isRoomOccupied(it.status) }
            val totalRooms = if (rooms.isNotEmpty()) rooms.size else 1
            ReportsHubUiState(
                isLoading = false,
                hotelDayKey = hotelDay,
                income = dayIncome,
                expenses = dayExpenses,
                net = dayIncome - dayExpenses,
                totalRooms = totalRooms,
                occupiedRooms = busy,
                unsettledDebts = unsettled.size,
                unsettledDebtsTotal = unsettled.sumOf { it.remainingAmount }
            )
        }.flowOn(Dispatchers.Default).onEach { computed ->
            // التجميع على Default؛ الدمج فوق حالة الرسوم/الخطأ الحية على Main.
            _state.value = computed.copy(
                loadError = _state.value.loadError,
                activeBookings = _state.value.activeBookings,
                dailyOccupancy = _state.value.dailyOccupancy,
                monthIncome = _state.value.monthIncome,
                monthExpense = _state.value.monthExpense,
                topRooms = _state.value.topRooms
            )
        }.launchIn(viewModelScope)

        loadCharts()
        // الرسوم بنطاق افتراضي (اليوم/الشهر/آخر 30 يوماً) تتبع العبور.
        var lastHotelDayKey = hotelDayClock?.hotelDayKey?.value
        hotelDayClock?.hotelDayKey?.onEach { key ->
            if (lastHotelDayKey != null && key != lastHotelDayKey) {
                loadCharts()
            }
            lastHotelDayKey = key
        }?.launchIn(viewModelScope)
    }

    /** زر «مزامنة» — نظير triggerManualCloudflareSync: دورة سحابية حقيقية
     *  (دفع + سحب) بنتيجة ظاهرة بدل الوهم الصامت السابق. */
    fun runManualSync() {
        viewModelScope.launch {
            try {
                val result = syncRepository.syncNow()
                if (result.isError) {
                    enqueueEvent(ReportsHubEvent("⚠️ فشلت المزامنة: ${result.lastMessage}", ReportsHubEvent.EventKind.ERROR))
                } else {
                    enqueueEvent(ReportsHubEvent("✅ تمت المزامنة بنجاح", ReportsHubEvent.EventKind.SUCCESS))
                    loadCharts()
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                enqueueEvent(ReportsHubEvent("❌ خطأ أثناء المزامنة: ${e.message}", ReportsHubEvent.EventKind.ERROR))
            }
        }
    }

    /** الرسوم الثلاثة — نظير `_loadData` الحسابي في Dart. */
    fun loadCharts() {
        // مسح الحجوزات الكامل وحساب الرسوم على Default لا Main.
        viewModelScope.launch(Dispatchers.Default) {
            try {
                val rooms = roomsRepository.getAllOnce()
                val total = if (rooms.isEmpty()) 1 else rooms.size

                // الحجوزات غير الملغاة (المغادِرة تُحتسب تاريخياً) — Dart l.140-147
                val allBookingEntities = bookingsDao.listAllIncludingDeleted()
                val occupancyBookings = allBookingEntities
                    .filter { it.deletedAt == null && it.status !in listOf("ملغي", "cancelled") }

                // 1) الإشغال اليومي — آخر 7 أيام فندقية (الأقدم إلى الأحدث)
                val daily = mutableListOf<Int>()
                for (i in 6 downTo 0) {
                    val dayKey = hotelDayKeyDaysAgo(i)
                    val occupied = occupancyBookings.count { occupiedOnHotelDay(it.checkinDate, it.actualCheckout, it.checkoutDate, dayKey) }
                    daily.add((occupied * 100 / total))
                }

                // 3) إيرادات ومصروفات الشهر الفندقي الحالي (عقد التقارير نفسه)
                val monthStartHotelDay = firstOfMonthHotelDay()
                val todayHotelDay = HotelTimeEngine.currentHotelDayKey()
                val monthEndExclusive = HotelTimeEngine.shiftCalendarDateKey(todayHotelDay, 2)
                // مسند محسوب موحّد لإيرادات الشهر (ملغاة بعلامة
                // ورد مغادرة حجز نشط خارجة ولو مرّت من DAO).
                val activeEntities = allBookingEntities.filter {
                    it.deletedAt == null && it.actualCheckout.isNullOrBlank()
                }
                val monthCountedPredicate = CountedPaymentPredicate(
                    activeBookingUuids = activeEntities
                        .mapNotNull {
                            it.localUuid.trim()
                                .takeIf { uuid -> uuid.isNotEmpty() }
                        }
                        .toSet(),
                    activeBookingIds = activeEntities.map { it.id }.toSet()
                )
                val monthPayments = paymentsDao.listFilteredByHotelDay(
                    fromHotelDay = monthStartHotelDay,
                    toHotelDay = todayHotelDay,
                    toHotelDayExclusive = monthEndExclusive,
                    roomNumber = null,
                    excludeVoided = true,
                    excludePendingBalance = true
                ).map { it.toDomain() }.filter { payment ->
                    val key = HotelTimeEngine.resolvePaymentHotelDayKey(payment.hotelDayKey, payment.paymentDate)
                    monthCountedPredicate(payment) &&
                        key != null && key >= monthStartHotelDay && key <= todayHotelDay
                }
                val monthExpenses = expensesDao.listFilteredByHotelDay(
                    fromHotelDay = monthStartHotelDay,
                    toHotelDay = todayHotelDay,
                    toHotelDayExclusive = monthEndExclusive,
                    expenseType = null,
                    isSalaryType = false,
                    excludeAdvance = false,
                    search = null
                ).filter { expense ->
                    val key = HotelTimeEngine.resolvePaymentHotelDayKey(expense.hotelDayKey, expense.date)
                    key != null && key >= monthStartHotelDay && key <= todayHotelDay
                }
                val monthIncome = monthPayments.sumOf { it.amount }
                val monthExpense = monthExpenses.sumOf { it.amount }

                // 2) أعلى الغرف إشغالاً — ليالي الاحتلال في آخر 30 يوم فندقي
                val nightsByRoom = LinkedHashMap<String, Int>()
                val last30 = (29 downTo 0).map { hotelDayKeyDaysAgo(it) }
                for (b in occupancyBookings) {
                    for (dayKey in last30) {
                        if (occupiedOnHotelDay(b.checkinDate, b.actualCheckout, b.checkoutDate, dayKey)) {
                            nightsByRoom[b.roomNumber] = (nightsByRoom[b.roomNumber] ?: 0) + 1
                        }
                    }
                }
                val topEntries = nightsByRoom.entries.sortedByDescending { it.value }.map { it.key to it.value }

                _state.value = _state.value.copy(
                    loadError = null,
                    dailyOccupancy = daily,
                    monthIncome = monthIncome,
                    monthExpense = monthExpense,
                    topRooms = topEntries
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w("ReportsHub", "فشل تحميل مؤشرات التقارير المالية", e)
                _state.value = _state.value.copy(
                    loadError = "تعذر تحميل مؤشرات التقارير. حاول التحديث مرة أخرى."
                )
            }
        }
    }


    /** مفتاح اليوم الفندقي قبل [days] يوم — نفس عقد Dart getHotelDayKey(dateTime:). */
    private fun hotelDayKeyDaysAgo(days: Int): String {
        val cal = Calendar.getInstance(java.util.TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID))
        cal.add(Calendar.DAY_OF_YEAR, -days)
        return HotelTimeEngine.hotelDayKey(cal.timeInMillis)
    }

    /** مفتاح اليوم الفندقي لأول الشهر الحالي (اليوم 1 عند 14:01 → بعد القطع). */
    private fun firstOfMonthHotelDay(): String {
        val cal = Calendar.getInstance(java.util.TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID)).apply {
            timeInMillis = HotelTimeEngine.hotelDayStart(System.currentTimeMillis())
        }
        cal.set(Calendar.DAY_OF_MONTH, 1)
        cal.set(Calendar.HOUR_OF_DAY, 14)
        cal.set(Calendar.MINUTE, 1)
        cal.set(Calendar.SECOND, 0)
        cal.set(Calendar.MILLISECOND, 0)
        return HotelTimeEngine.hotelDayKey(cal.timeInMillis)
    }
}

/**
 * هل احتل الحجز اليوم الفندقي [dayKey]؟ الحضور داخل نافذة اليوم
 * [14:01، 14:01 التالي): دخول 01:00 صباحاً يحتل اليوم الفندقي
 * السابق، وخروج 15:00 يحتل يومه. مقارنة بادئات التاريخ التقويمي
 * كانت تُسقط الحالتين. تاريخ بلا وقت يدل على يومه نفسه.
 */
internal fun occupiedOnHotelDay(
    checkinDate: String,
    actualCheckout: String?,
    checkoutDate: String?,
    dayKey: String
): Boolean {
    val dayStart = HotelTimeEngine.parseDate("$dayKey 14:01:00") ?: return false
    val dayEnd = HotelTimeEngine.hotelDayEnd(dayStart)
    // تاريخ بلا وقت يدل على يومه الفندقي نفسه فيُثبَّت عند 14:01،
    // لا منتصف ليل يرميه لليوم السابق.
    fun instantOf(raw: String): Long? {
        val trimmed = raw.trim()
        return if (trimmed.length == 10) {
            HotelTimeEngine.parseDate("$trimmed 14:01:00")
        } else {
            HotelTimeEngine.parseDate(trimmed)
        }
    }
    val checkin = instantOf(checkinDate) ?: return false
    if (checkin >= dayEnd) return false
    val endRaw = actualCheckout?.takeIf { it.isNotBlank() }
        ?: checkoutDate?.takeIf { it.isNotBlank() }
        ?: return true
    val end = instantOf(endRaw) ?: return true
    return end > dayStart
}
