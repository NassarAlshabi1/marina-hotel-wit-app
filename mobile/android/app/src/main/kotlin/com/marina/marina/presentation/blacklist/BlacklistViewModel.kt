package com.marina.marina.presentation.blacklist

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.model.BlacklistEntry
import com.marina.marina.domain.repository.BlacklistRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.BlacklistNameMatcher
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.UiMessage
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update

data class BlacklistUiState(
    val isLoading: Boolean = true,
    val entries: List<BlacklistEntry> = emptyList(),
    val query: String = "",
    /** رسائل عابرة بهوية؛ لا خطأ دائم في جسم هذه الشاشة. */
    val events: UiEventQueue<UiMessage> = UiEventQueue(),
    /** تنبيهات قائمة لنزلاء حاليين من خدمة التنبيهات (فحص #2). */
    val activeAlerts: List<BlacklistAlertService.BlacklistAlert> = emptyList(),
    /** نتائج الفحص اليدوي من الشاشة، مرتبة بالمستوى (فحص #2). */
    val checkResults: List<Pair<BlacklistEntry, BlacklistNameMatcher.Result>> =
        emptyList(),
    val checkPerformed: Boolean = false,
    /** كشف الحساس كاملًا للمدير/المشرف فقط (فحص #7). */
    val canViewSensitive: Boolean = false,
    /** إضافة للقائمة بصلاحية settings.create الفعلية. */
    val canCreate: Boolean = false
)

@HiltViewModel
class BlacklistViewModel @Inject constructor(
    private val repository: BlacklistRepository,
    private val alertService: BlacklistAlertService,
    private val sessionManager: UserSessionManager
) : ViewModel() {

    private val _state = MutableStateFlow(BlacklistUiState())
    val state: StateFlow<BlacklistUiState> = _state.asStateFlow()
    private var watchJob: Job? = null

    init {
        observe("")
        alertService.alertsFlow
            .onEach { alerts ->
                _state.value = _state.value.copy(activeAlerts = alerts)
            }
            .launchIn(viewModelScope)
        sessionManager.currentUser
            .onEach { user ->
                _state.value = _state.value.copy(
                    canViewSensitive = user?.canManageRecords == true,
                    canCreate = user?.canPerform("settings", "create") == true
                )
            }
            .launchIn(viewModelScope)
    }

    /** سحب-للتحديث: إعادة اشتراك القائمة بالبحث الحالي. */
    fun refresh() {
        _state.value = _state.value.copy(isLoading = true)
        observe(_state.value.query.trim())
    }

    fun setQuery(rawQuery: String) {
        // أرقام عربية في البحث (هوية/هاتف) تتحول إنجليزية فوراً.
        val query = CurrencyFormatter.normalizeDigits(rawQuery)
        _state.value = _state.value.copy(query = query)
        observe(query.trim())
    }

    private fun observe(query: String) {
        watchJob?.cancel()
        val flow = if (query.length >= 2) repository.searchActive(query) else repository.getActive()
        watchJob = flow
            .onEach { entries -> _state.value = _state.value.copy(isLoading = false, entries = entries) }
            .catch { e -> _state.update { it.copy(isLoading = false, events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) } }
            .launchIn(viewModelScope)
    }

    /**
     * فحص يدوي من الشاشة بمحرك الأجزاء (فحص #2): النتائج في الحالة
     * مرتبة بالمستوى، وتشمل تطابق الهوية/الهاتف وحده.
     */
    fun checkGuest(
        guestName: String,
        nationalId: String? = null,
        phone: String? = null
    ) {
        viewModelScope.launch {
            try {
                val results = repository.findBlacklistMatches(
                    guestName.trim(),
                    nationalId?.trim()?.ifBlank { null },
                    phone?.trim()?.ifBlank { null }
                )
                _state.value = _state.value.copy(
                    checkResults = results,
                    checkPerformed = true,
                    )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) }
            }
        }
    }

    /** إغلاق تنبيه قائم موثّق بالمستخدم الحالي والوقت (فحص #11). */
    fun dismissAlert(alert: BlacklistAlertService.BlacklistAlert) {
        val performedBy = sessionManager.currentUser.value
            ?.let { it.name.ifBlank { it.username } } ?: "unknown"
        alertService.dismissAlert(alert, performedBy)
    }

    fun save(entry: BlacklistEntry) {
        viewModelScope.launch {
            try {
                if (entry.id == 0L) repository.insert(entry) else repository.update(entry)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم الحفظ"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) }
            }
        }
    }

    fun toggleActive(entry: BlacklistEntry) {
        viewModelScope.launch {
            try { repository.setActive(entry.id, !entry.active) }
            catch (e: CancellationException) {
                throw e
            }
            catch (e: CancellationException) {
                throw e
            }
            catch (e: CancellationException) {
                throw e
            }
            catch (e: Exception) { _state.update { it.copy(events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) } }
        }
    }

    fun delete(entry: BlacklistEntry) {
        viewModelScope.launch {
            try { repository.softDelete(entry.id) }
            catch (e: CancellationException) {
                throw e
            }
            catch (e: CancellationException) {
                throw e
            }
            catch (e: CancellationException) {
                throw e
            }
            catch (e: Exception) { _state.update { it.copy(events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) } }
        }
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)
}
