package com.marina.marina.presentation.notes

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.ShiftNote
import com.marina.marina.domain.repository.ShiftNotesRepository
import com.marina.marina.domain.session.UserSessionManager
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
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.UiMessage
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update

data class NotesUiState(
    val isLoading: Boolean = false,
    val notes: List<ShiftNote> = emptyList(),
    val tab: Int = 0, // 0 = all, 1 = unread, 2 = high priority
    val error: String? = null,
    val events: UiEventQueue<UiMessage> = UiEventQueue()
) {
    val filtered: List<ShiftNote>
        get() = when (tab) {
            1 -> notes.filter { !it.isRead }
            2 -> notes.filter { it.priority.equals("high", ignoreCase = true) }
            else -> notes
        }

    val unreadCount: Int get() = notes.count { !it.isRead }
    val highCount: Int get() = notes.count { it.priority.equals("high", ignoreCase = true) }
}

@HiltViewModel
class NotesViewModel @Inject constructor(
    private val shiftNotesRepository: ShiftNotesRepository,
    private val userSessionManager: UserSessionManager
) : ViewModel() {

    private val _state = MutableStateFlow(NotesUiState(isLoading = true))
    private var observeJob: Job? = null
    val state: StateFlow<NotesUiState> = _state.asStateFlow()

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
        observeJob =         shiftNotesRepository.getAll().flowOn(Dispatchers.Default).onEach { notes ->
            _state.value = _state.value.copy(isLoading = false, notes = notes, error = null)
        }.catch { e ->
            _state.value = _state.value.copy(
                isLoading = false, error = e.message ?: "تعذر تحميل الملاحظات"
            )
        }.launchIn(viewModelScope)
    }

    fun setTab(tab: Int) {
        _state.value = _state.value.copy(tab = tab)
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    fun saveNote(note: ShiftNote) {
        viewModelScope.launch {
            try {
                if (note.id == 0L) {
                    shiftNotesRepository.insert(note)
                    _state.update { it.copy(events = it.events.enqueue(UiMessage("تمت إضافة الملاحظة"))) }
                } else {
                    shiftNotesRepository.update(note)
                    _state.update { it.copy(events = it.events.enqueue(UiMessage("تم تحديث الملاحظة"))) }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) }
            }
        }
    }

    fun markRead(note: ShiftNote) {
        // بوابة إنجاز الملاحظة: notes.complete الصريح أو notes.update
        // الفعلي أو المدير — حارس منطق لا إخفاء زر فقط.
        if (userSessionManager.currentUser.value?.canCompleteNotes != true) {
            _state.update { it.copy(events = it.events.enqueue(UiMessage("ليست لديك صلاحية إنجاز الملاحظة — راجع مدير النظام", isError = true))) }
            return
        }
        viewModelScope.launch {
            try {
                shiftNotesRepository.markRead(note.id)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) }
            }
        }
    }

    fun deleteNote(note: ShiftNote) {
        viewModelScope.launch {
            try {
                shiftNotesRepository.delete(note.id)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم حذف الملاحظة"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) }
            }
        }
    }
}
