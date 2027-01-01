package com.marina.marina.presentation.settings

import android.content.Context
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.repository.EnhancedBookingCalculationService
import com.marina.marina.data.telegram.TelegramConfigSyncCoordinator
import com.marina.marina.data.telegram.TelegramConfigDeleteOutcome
import com.marina.marina.data.telegram.TelegramConfigUploadOutcome
import com.marina.marina.data.telegram.TelegramReportSender
import com.marina.marina.data.telegram.TelegramSaveResult
import com.marina.marina.data.telegram.TelegramSettingsStore
import com.marina.marina.data.telegram.telegramAccountId
import com.marina.marina.data.telegram.userMessage
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.CashRepository
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.repository.EmployeesRepository
import com.marina.marina.domain.repository.ExpensesRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.repository.SalaryWithdrawalsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.NightAuditReportBuilder
import com.marina.marina.domain.util.NightAuditReportFormatter
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.ui.theme.ThemePrefs
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.UiMessage
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update

/**
 * الإعدادات — حالة مركز `settings_screen.dart`:
 * عدّادات سريعة (الغرف/النشطة/الموظفين/المستخدمين) + زر المزامنة
 * (نظير SyncActionButton — بنفس رسائل Dart) + الوضع الداكن.
 */
data class SettingsUiState(
    val isLoading: Boolean = true,
    val roomsCount: Int = 0,
    val activeBookings: Int = 0,
    val employeesCount: Int = 0,
    val usersCount: Int = 1,
    val isSyncing: Boolean = false,
    val isError: Boolean = false,
    val nightAuditReport: String? = null,
    /** اليوم الفندقي الذي بُني له التقرير — إرسال يوم سابق ممنوع. */
    val nightAuditHotelDayKey: String? = null,
    val isBuildingNightAudit: Boolean = false,
    val isSendingTelegram: Boolean = false,
    val telegramConfigured: Boolean = false,
    val events: UiEventQueue<UiMessage> = UiEventQueue()
)

@HiltViewModel
class SettingsViewModel @Inject constructor(
    private val roomsRepository: RoomsRepository,
    private val bookingsRepository: BookingsRepository,
    private val employeesRepository: EmployeesRepository,
    private val syncRepository: SyncRepository,
    private val paymentsRepository: PaymentsRepository,
    private val expensesRepository: ExpensesRepository,
    private val debtsRepository: DebtsRepository,
    private val salaryWithdrawalsRepository: SalaryWithdrawalsRepository,
    private val cashRepository: CashRepository,
    private val telegramSettingsStore: TelegramSettingsStore,
    private val telegramConfigSync: TelegramConfigSyncCoordinator,
    private val telegramReportSender: TelegramReportSender,
    private val sessionManager: UserSessionManager,
    private val enhancedCalculation: EnhancedBookingCalculationService? = null,
    private val hotelDayClock: com.marina.marina.domain.util.HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(
        SettingsUiState(telegramConfigured = telegramSettingsStore.isConfigured())
    )
    val state: StateFlow<SettingsUiState> = _state.asStateFlow()

    init {
        combine(
            roomsRepository.getAll(),
            bookingsRepository.getAll(),
            employeesRepository.getAll(),
            syncRepository.pendingCount()
        ) { rooms, bookings, employees, _ ->
            SettingsUiState(
                isLoading = false,
                roomsCount = rooms.size,
                activeBookings = bookings.count { StatusUtils.isBookingActive(it.status) },
                employeesCount = employees.size
            )
        }.flowOn(Dispatchers.Default).onEach { base ->
            // الحفاظ على حالة المزامنة/الرسائل الحية فوق العدّادات.
            _state.value = base.copy(
                isSyncing = _state.value.isSyncing,
                isError = _state.value.isError,
                nightAuditReport = _state.value.nightAuditReport,
                nightAuditHotelDayKey = _state.value.nightAuditHotelDayKey,
                isBuildingNightAudit = _state.value.isBuildingNightAudit,
                isSendingTelegram = _state.value.isSendingTelegram,
                telegramConfigured = _state.value.telegramConfigured,
                events = _state.value.events
            )
        }.launchIn(viewModelScope)
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    fun refreshTelegramConfigured() {
        _state.update {
            it.copy(telegramConfigured = telegramSettingsStore.isConfigured())
        }
    }

    /**
     * يعيد خطأ للعرض داخل حوار الإعداد، أو null عند الحفظ المشفر.
     * للمدير فقط: يُحفظ محليًا أولًا ثم يُرفع PUT للمسار المحمي؛
     * فشل الرفع لا يفقد المحلي ويبقى معلّقًا لإعادة محاولة لاحقة.
     */
    fun saveTelegramSettings(botToken: String, chatId: String): String? {
        val admin = sessionManager.currentUser.value
        // بوابة موحّدة admin/manager — نفس بوابة البطاقة والحوار والحذف.
        if (admin?.canManageTelegramConfig != true) {
            return "إعدادات Telegram متاحة لمدير النظام فقط"
        }
        val accountId = telegramAccountId(admin.cloudUserId, admin.username)
        val result = telegramConfigSync.saveLocalAsManager(
            accountId = accountId,
            canManageConfig = true,
            botToken = botToken,
            chatId = chatId
        ) ?: return "إعدادات Telegram متاحة لمدير النظام فقط"
        if (result == TelegramSaveResult.SAVED) {
            _state.update { it.copy(telegramConfigured = true) }
            viewModelScope.launch(Dispatchers.IO) {
                val message = when (
                    telegramConfigSync.uploadPendingAsManager(accountId, canManageConfig = true)
                ) {
                    TelegramConfigUploadOutcome.UPLOADED ->
                        UiMessage(
                            "تم حفظ إعدادات Telegram مشفرة ورفعها للخادم المحمي"
                        )
                    TelegramConfigUploadOutcome.UNAVAILABLE ->
                        UiMessage(
                            "حُفظت إعدادات Telegram مشفرة على هذا الجهاز؛ " +
                                "الخادم غير متاح حاليًا وسيُعاد الرفع لاحقًا"
                        )
                    else ->
                        UiMessage(
                            "حُفظت إعدادات Telegram مشفرة على هذا الجهاز؛ " +
                                "تعذر الرفع الآن وسيُعاد لاحقًا دون فقدانها"
                        )
                }
                _state.update {
                    it.copy(
                        telegramConfigured = telegramSettingsStore.isConfigured(),
                        events = it.events.enqueue(message)
                    )
                }
            }
            return null
        }
        return result.userMessage
    }

    /**
     * حذف إعداد Telegram للمدير (admin/manager فقط — الموظف لا
     * يرى الزر ولا يحذف): مسح محلي فوري ثم DELETE خادمي؛ فشل
     * الشبكة/503 يعلّق الحذف الخادمي لإعادة لاحقة دون إحياء
     * الإعداد محليًا أو إعادة جلبه.
     */
    fun clearTelegramSettings() {
        val manager = sessionManager.currentUser.value
        if (manager?.canManageTelegramConfig != true) {
            _state.update {
                it.copy(
                    events = it.events.enqueue(
                        UiMessage("حذف إعدادات Telegram متاح للمدير فقط", isError = true)
                    )
                )
            }
            return
        }
        val accountId = telegramAccountId(manager.cloudUserId, manager.username)
        viewModelScope.launch(Dispatchers.IO) {
            val outcome = telegramConfigSync.deleteAsManager(
                accountId = accountId,
                canManageConfig = true,
                onLocalCleared = {
                    _state.update { it.copy(telegramConfigured = false) }
                }
            )
            val message = when (outcome) {
                TelegramConfigDeleteOutcome.DELETED ->
                    UiMessage("حُذفت إعدادات Telegram من هذا الجهاز والخادم")
                TelegramConfigDeleteOutcome.PENDING_DELETE ->
                    UiMessage(
                        "حُذفت إعدادات Telegram من هذا الجهاز؛ " +
                            "تعذر حذفها من الخادم الآن وسيُعاد لاحقًا " +
                            "دون إعادة جلبها"
                    )
                TelegramConfigDeleteOutcome.NOT_MANAGER ->
                    UiMessage("حذف إعدادات Telegram متاح للمدير فقط", isError = true)
                TelegramConfigDeleteOutcome.LOCAL_CLEAR_FAILED ->
                    UiMessage("تعذر حذف إعدادات Telegram", isError = true)
            }
            _state.update {
                it.copy(
                    telegramConfigured = telegramSettingsStore.isConfigured(),
                    events = it.events.enqueue(message)
                )
            }
        }
    }

    /**
     * بناء تقرير إقفال اليوم من لقطات محلية فقط. لا كتابة في قاعدة
     * البيانات ولا outbox ولا مزامنة قسرية، فيبقى الأوفلاين كما هو.
     */
    fun buildNightAuditReport() {
        if (sessionManager.currentUser.value?.canManageRecords != true) {
            _state.update {
                it.copy(
                    events = it.events.enqueue(
                        UiMessage("تقرير إقفال اليوم متاح للأدوار الإدارية فقط", isError = true)
                    )
                )
            }
            return
        }
        if (_state.value.isBuildingNightAudit) return
        _state.update { it.copy(isBuildingNightAudit = true) }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                // لحظة حساب واحدة للتقرير كله.
                val now = hotelDayClock?.nowMillis()
                    ?: System.currentTimeMillis()
                val reportHotelDayKey = HotelTimeEngine.hotelDayKey(now)
                val summary = NightAuditReportBuilder.build(
                    hotelDayKey = reportHotelDayKey,
                    generatedAtLabel = HotelTimeEngine.formatIso(now).replace('T', ' '),
                    rooms = roomsRepository.getAllOnce(),
                    // أرصدة معاد حسابها بأفق منقضٍ موحد لتقرير
                    // الإقفال وTelegram، لا كاش متقادم.
                    bookings = enhancedCalculation
                        ?.withRecomputedBalances(
                            bookingsRepository.getAll().first()
                        )
                        ?: bookingsRepository.getAll().first(),
                    payments = paymentsRepository.getAllIncludingVoidedOnce(),
                    expenses = expensesRepository.getAllOnce(),
                    debts = debtsRepository.getAll().first(),
                    salaryWithdrawals = salaryWithdrawalsRepository.getAll().first(),
                    cashTransactions = cashRepository.getAll().first(),
                    syncPendingCount = syncRepository.pendingCount().first(),
                    syncDeadLetterCount = syncRepository.deadLetterCount().first()
                )
                _state.update {
                    it.copy(
                        isBuildingNightAudit = false,
                        nightAuditReport = NightAuditReportFormatter.format(summary),
                        nightAuditHotelDayKey = reportHotelDayKey,
                        telegramConfigured = telegramSettingsStore.isConfigured()
                    )
                }
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        isBuildingNightAudit = false,
                        events = it.events.enqueue(
                            UiMessage(
                                "تعذر بناء تقرير إقفال اليوم: " +
                                    (e.message ?: "سبب غير معروف"),
                                isError = true
                            )
                        )
                    )
                }
            }
        }
    }

    /** إرسال التقرير المبني إلى Telegram بالقيم المدخلة والمحفوظة فقط. */
    fun sendNightAuditToTelegram() {
        if (sessionManager.currentUser.value?.canManageRecords != true) {
            _state.update {
                it.copy(
                    events = it.events.enqueue(
                        UiMessage("تقرير إقفال اليوم متاح للأدوار الإدارية فقط", isError = true)
                    )
                )
            }
            return
        }
        val report = _state.value.nightAuditReport ?: return
        if (_state.value.isSendingTelegram) return
        // حوار مفتوح عبر 14:01: لا إرسال لتقرير اليوم السابق
        // صامتاً — يُعاد بناؤه باليوم الجديد ويُراجَع قبل الإرسال.
        val currentHotelDayKey = hotelDayClock?.refresh()
            ?: HotelTimeEngine.currentHotelDayKey()
        if (_state.value.nightAuditHotelDayKey != null &&
            _state.value.nightAuditHotelDayKey != currentHotelDayKey
        ) {
            _state.update {
                it.copy(
                    events = it.events.enqueue(
                        UiMessage(
                            "تغيّر اليوم الفندقي أثناء فتح التقرير — " +
                                "أُعيد بناؤه باليوم الجديد، راجعه ثم أرسله",
                            isError = true
                        )
                    )
                )
            }
            buildNightAuditReport()
            return
        }
        val credentials = telegramSettingsStore.credentials()
        if (credentials == null) {
            _state.update {
                it.copy(
                    telegramConfigured = false,
                    events = it.events.enqueue(
                        UiMessage(
                            "Telegram غير مُعدّ على هذا الجهاز؛ أدخل التوكن وChat ID أولًا",
                            isError = true
                        )
                    )
                )
            }
            return
        }
        _state.update { it.copy(isSendingTelegram = true) }
        viewModelScope.launch(Dispatchers.IO) {
            val result = telegramReportSender.send(credentials, report)
            _state.update {
                it.copy(
                    isSendingTelegram = false,
                    events = it.events.enqueue(
                        UiMessage(result.message, isError = !result.success)
                    )
                )
            }
        }
    }

    /**
     * نظير SyncActionButton._runSync في Dart — بنفس رسائل السناك-بار:
     * 'لا توجد تغييرات جديدة' / 'تمت المزامنة: رفع X / سحب Y' /
     * 'فشل في المزامنة: ...'.
     */
    fun syncNow() {
        viewModelScope.launch {
            try {
                _state.value = _state.value.copy(isSyncing = true)
                val result = syncRepository.syncNow()
                val pushed = result.pushedCount
                val pulled = result.pulledCount
                _state.update { it.copy(isSyncing = false, isError = false, events = it.events.enqueue(UiMessage(if (pushed == 0 && pulled == 0) {
                        "لا توجد تغييرات جديدة"
                    } else {
                        "تمت المزامنة: رفع $pushed / سحب $pulled"
                    }))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(isSyncing = false, isError = true, events = it.events.enqueue(UiMessage("فشل في المزامنة: ${e.message ?: "سبب غير معروف"}", isError = true))) }
            }
        }
    }

    /** تبديل الوضع الداكن — نظير themeSettingsProvider في Dart. */
    fun setDarkMode(context: Context, dark: Boolean) {
        viewModelScope.launch { ThemePrefs.setDark(context, dark) }
    }
}
