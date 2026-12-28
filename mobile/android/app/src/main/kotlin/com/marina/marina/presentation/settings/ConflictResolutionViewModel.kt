package com.marina.marina.presentation.settings

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.local.dao.SyncConflictsDao
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.data.remote.SyncErrorRecord
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.repository.ConflictResolutionRepository
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.sync.ConflictReport
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.UiMessage
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update

@HiltViewModel
class ConflictResolutionViewModel @Inject constructor(
    private val syncPreferences: SyncPreferences,
    private val resolution: ConflictResolutionRepository,
    private val outboxRepository: OutboxRepository,
    syncConflictsDao: SyncConflictsDao
) : ViewModel() {

    data class UiState(
        /** الظاهرة فقط — للعرض والعدّ. */
        val conflicts: List<SyncConflictEntity> = emptyList(),
        /** الكل شاملاً المخفية تاريخياً — لتقرير التصدير وحده. */
        val allConflicts: List<SyncConflictEntity> = emptyList(),
        val errors: List<SyncErrorRecord> = emptyList(),
        val busyConflictId: Long? = null,
        val events: UiEventQueue<UiMessage> = UiEventQueue()
    )

    private val _state = MutableStateFlow(UiState())
    val state = _state.asStateFlow()

    val deadLetter = outboxRepository.getDeadLetter()
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(5_000), emptyList())

    init {
        refreshErrors()
        syncConflictsDao.getAll().flowOn(Dispatchers.Default).onEach { conflicts ->
            _state.value = _state.value.copy(conflicts = conflicts)
        }.launchIn(viewModelScope)
        syncConflictsDao.getAllIncludingHidden().flowOn(Dispatchers.Default)
            .onEach { conflicts ->
                _state.value = _state.value.copy(allConflicts = conflicts)
            }.launchIn(viewModelScope)
    }

    fun refreshErrors() {
        _state.value = _state.value.copy(errors = syncPreferences.getSyncErrorHistory())
    }

    /**
     * التقرير الكامل الواحد لزر «نسخ كل الأخطاء» — يشمل المخفية
     * تاريخياً بعلامة إخفائها (محفوظة قابلة للتصدير)، بينما
     * العرض والعدّ في الشاشة للظاهرة فقط.
     */
    fun fullReport(deadLetterRows: List<OutboxEntity>): String = ConflictReport.fullReport(
        conflicts = _state.value.allConflicts,
        errors = _state.value.errors,
        deadLetter = deadLetterRows,
        generatedAtMillis = System.currentTimeMillis()
    )

    fun adoptLocal(entry: SyncConflictEntity) = runAction(entry, "اعتُمد المحلي وأُدرج للرفع") {
        resolution.adoptLocal(entry)
    }

    fun adoptServer(entry: SyncConflictEntity) = runAction(entry, "اعتُمدت نسخة الخادم محلياً") {
        resolution.adoptServer(entry)
    }

    fun dismiss(entry: SyncConflictEntity) {
        viewModelScope.launch {
            resolution.dismiss(entry)
            _state.update { it.copy(events = it.events.enqueue(UiMessage("تُجاهل التعارض وحُذف سجله"))) }
        }
    }

    fun retryDeadLetter(row: OutboxEntity) {
        viewModelScope.launch {
            outboxRepository.retryDeadLetter(row.id)
            _state.update { it.copy(events = it.events.enqueue(UiMessage("أُعيد الصف المدفون إلى الانتظار"))) }
        }
    }

    fun discardDeadLetter(row: OutboxEntity) {
        viewModelScope.launch {
            outboxRepository.discardDeadLetter(row.id)
            _state.update { it.copy(events = it.events.enqueue(UiMessage("تُجاهل الصف المدفون نهائياً"))) }
        }
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    private fun runAction(
        entry: SyncConflictEntity,
        successMessage: String,
        action: suspend () -> Result<Unit>
    ) {
        if (_state.value.busyConflictId != null) return
        _state.value = _state.value.copy(busyConflictId = entry.id)
        viewModelScope.launch {
            val result = action()
            _state.update { it.copy(busyConflictId = null, events = it.events.enqueue(UiMessage(result.fold(
                    onSuccess = { successMessage },
                    onFailure = { "فشلت المعالجة: ${it.message ?: "خطأ غير معروف"}" }
                )))) }
        }
    }
}
