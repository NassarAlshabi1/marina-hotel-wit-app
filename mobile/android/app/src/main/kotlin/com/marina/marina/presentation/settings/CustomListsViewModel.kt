package com.marina.marina.presentation.settings

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.local.entity.CustomListItemEntity
import com.marina.marina.domain.repository.CustomListsRepository
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.UiMessage
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update

/**
 * ViewModel for SettingsCustomListsScreen — mirrors Flutter `settings_custom_lists.dart`.
 * Manages three tabs: expense_type, id_type, payment_method.
 */
@HiltViewModel
class CustomListsViewModel @Inject constructor(
    private val customListsRepository: CustomListsRepository
) : ViewModel() {

    data class UiState(
        val expenseTypes: List<CustomListItemEntity> = emptyList(),
        val idTypes: List<CustomListItemEntity> = emptyList(),
        val paymentMethods: List<CustomListItemEntity> = emptyList(),
        val isLoading: Boolean = false,
        /** خطأ تحميل دائم في الجسم؛ فشل العمليات حدث عابر. */
        val error: String? = null,
        val events: UiEventQueue<UiMessage> = UiEventQueue()
    )

    private val _state = MutableStateFlow(UiState(isLoading = true))
    val state: StateFlow<UiState> = _state.asStateFlow()

    init {
        loadAll()
    }

    fun loadAll() {
        viewModelScope.launch {
            _state.value = _state.value.copy(isLoading = true)
            try {
                val expenseTypes = customListsRepository.getAllByListKey("expense_type")
                val idTypes = customListsRepository.getAllByListKey("id_type")
                val paymentMethods = customListsRepository.getAllByListKey("payment_method")
                _state.value = _state.value.copy(
                    expenseTypes = expenseTypes,
                    idTypes = idTypes,
                    paymentMethods = paymentMethods,
                    isLoading = false,
                    error = null
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = "فشل تحميل القوائم: ${e.message}"
                )
            }
        }
    }

    fun addItem(listKey: String, name: String, sortOrder: Int = 0, isSystem: Boolean = false) {
        viewModelScope.launch {
            try {
                val entity = CustomListItemEntity(
                    listKey = listKey,
                    name = name.trim(),
                    sortOrder = sortOrder,
                    isActive = true,
                    isSystem = isSystem
                )
                customListsRepository.insert(entity)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم إضافة '$name' بنجاح"))) }
                loadAll()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل الإضافة: ${e.message}", isError = true))) }
            }
        }
    }

    fun updateItem(entity: CustomListItemEntity) {
        viewModelScope.launch {
            try {
                customListsRepository.update(entity)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم تحديث '${entity.name}' بنجاح"))) }
                loadAll()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل التحديث: ${e.message}", isError = true))) }
            }
        }
    }

    fun deleteItem(id: Long) {
        viewModelScope.launch {
            try {
                customListsRepository.deleteById(id)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم الحذف بنجاح"))) }
                loadAll()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل الحذف: ${e.message}", isError = true))) }
            }
        }
    }

    fun toggleActive(entity: CustomListItemEntity) {
        viewModelScope.launch {
            try {
                val updated = entity.copy(isActive = !entity.isActive)
                customListsRepository.update(updated)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم ${if (updated.isActive) "تفعيل" else "تعطيل"} '${entity.name}'"))) }
                loadAll()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل التغيير: ${e.message}", isError = true))) }
            }
        }
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)
}
