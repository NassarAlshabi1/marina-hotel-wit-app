package com.marina.marina.presentation.settings

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.PermissionCatalog
import com.marina.marina.domain.model.AppUserAccount
import com.marina.marina.domain.model.AppUserException
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.model.PermissionGrantGuard
import com.marina.marina.domain.repository.AppUsersRepository
import com.marina.marina.domain.session.UserSessionManager
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.UiMessage
import com.marina.marina.presentation.common.consumeUiEvent

/**
 * ViewModel قسم «المستخدمون والصلاحيات» — نظير منطق
 * `settings_users.dart`: بطاقة الحالي، بوابة مدير فقط، قائمة
 * `app_users` حية من Room (تتحدث مع كل مزامنة واردة)، وعمليات
 * إضافة/تعديل/حذف/تعطيل/مصفوفة صلاحيات عبر المستودع.
 */
@HiltViewModel
class SettingsUsersViewModel @Inject constructor(
    private val appUsersRepository: AppUsersRepository,
    sessionManager: UserSessionManager
) : ViewModel() {

    data class UiState(
        val currentUser: AuthUser? = null,
        val accounts: List<AppUserAccount> = emptyList(),
        val isLoading: Boolean = true,
        /** UUID الحساب الجاري حفظه (تعطيل مصفوفته/أزراره أثناء الحفظ). */
        val busyUuid: String? = null,
        val events: UiEventQueue<UiMessage> = UiEventQueue(),
        /** خطأ تحميل دائم في الجسم؛ فشل العمليات حدث عابر. */
        val error: String? = null
    ) {
        val isAdmin: Boolean get() = currentUser?.isAdmin == true
    }

    private val _state = MutableStateFlow(UiState(currentUser = sessionManager.currentUser.value))
    val state: StateFlow<UiState> = _state.asStateFlow()

    init {
        viewModelScope.launch {
            sessionManager.currentUser.collect { user ->
                _state.update { it.copy(currentUser = user) }
            }
        }
        viewModelScope.launch {
            try {
                appUsersRepository.observeAccounts().collect { accounts ->
                    _state.update { it.copy(accounts = accounts, isLoading = false, error = null) }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update {
                    it.copy(isLoading = false, error = "تعذر تحميل المستخدمين: ${e.message}")
                }
            }
        }
    }

    private val currentUsername: String? get() = _state.value.currentUser?.username

    /** إضافة من الحوار — [onResult] (نجاح، رسالة خطأ عربية عند الفشل). */
    fun addUser(
        fullName: String,
        username: String,
        password: String,
        confirmPassword: String,
        userType: String,
        permissions: Set<String>,
        onResult: (Boolean, String?) -> Unit
    ) {
        val actor = _state.value.currentUser
        if (actor == null || runCatching {
                PermissionGrantGuard.requireCanGrant(actor, emptySet(), permissions)
            }.isFailure
        ) {
            onResult(false, "forbidden: لا تملك منح هذه الصلاحيات")
            return
        }
        viewModelScope.launch {
            try {
                appUsersRepository.create(
                    fullName, username, password, confirmPassword, userType, permissions
                )
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم إضافة المستخدم بنجاح"))) }
                onResult(true, null)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                onResult(false, e.userMessage("تعذر إضافة المستخدم"))
            }
        }
    }

    /** تعديل من الحوار — كلمة مرور فارغة تعني بلا تغيير. */
    fun updateUser(
        account: AppUserAccount,
        fullName: String,
        userType: String,
        permissions: Set<String>,
        newPassword: String,
        confirmPassword: String,
        onResult: (Boolean, String?) -> Unit
    ) {
        val actor = _state.value.currentUser
        if (actor == null || runCatching {
                PermissionGrantGuard.requireCanGrant(actor, account.permissions, permissions)
            }.isFailure
        ) {
            onResult(false, "forbidden: لا تملك منح هذه الصلاحيات")
            return
        }
        viewModelScope.launch {
            try {
                appUsersRepository.update(
                    account.localUuid, fullName, userType, permissions,
                    newPassword, confirmPassword, currentUsername
                )
                _state.update {
                    it.copy(
                        events = it.events.enqueue(
                            UiMessage(
                                if (newPassword.isNotEmpty())
                                    "تم تحديث بيانات ${account.username} — سيتم قطع الجلسة على الأجهزة الأخرى"
                                else "تم تحديث بيانات ${account.username}"
                            )
                        )
                    )
                }
                onResult(true, null)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                onResult(false, e.userMessage("تعذر تحديث المستخدم"))
            }
        }
    }

    fun deleteUser(account: AppUserAccount, onResult: (Boolean, String?) -> Unit) {
        viewModelScope.launch {
            try {
                appUsersRepository.delete(account.localUuid, currentUsername)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم حذف المستخدم ${account.username}"))) }
                onResult(true, null)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                onResult(false, e.userMessage("تعذر حذف المستخدم"))
            }
        }
    }

    fun setActive(account: AppUserAccount, active: Boolean) {
        if (_state.value.busyUuid != null) return
        viewModelScope.launch {
            _state.update { it.copy(busyUuid = account.localUuid) }
            try {
                appUsersRepository.setActive(account.localUuid, active, currentUsername)
                _state.update {
                    it.copy(
                        events = it.events.enqueue(
                            UiMessage(
                                if (active) "تم تفعيل ${account.username}"
                                else "تم تعطيل ${account.username} — لن يستطيع تسجيل الدخول"
                            )
                        )
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage(e.userMessage("تعذر تغيير حالة المستخدم"), isError = true))) }
            } finally {
                _state.update { it.copy(busyUuid = null) }
            }
        }
    }

    /** تبديل واحد في مصفوفة البطاقة — حفظ حي فوري كما في Dart. */
    fun togglePermission(account: AppUserAccount, key: String, value: Boolean) {
        val next = account.permissions.toMutableSet().apply {
            if (value) add(key) else remove(key)
        }
        savePermissions(account, next)
    }

    /** تحديد كل صلاحيات المحرر بحفظ حي واحد، لا 71 تبديلًا. */
    fun selectAllPermissions(account: AppUserAccount) =
        savePermissions(account, PermissionCatalog.editorKeys.toSet())

    /** «إزالة جميع الصلاحيات» لغير المدير (Dart). */
    fun clearPermissions(account: AppUserAccount) = savePermissions(account, emptySet())

    private fun savePermissions(account: AppUserAccount, next: Set<String>) {
        if (_state.value.busyUuid != null) return
        val actor = _state.value.currentUser
        if (actor == null || runCatching {
                PermissionGrantGuard.requireCanGrant(actor, account.permissions, next)
            }.isFailure
        ) {
            _state.update {
                it.copy(
                    events = it.events.enqueue(
                        UiMessage("forbidden: لا تملك منح هذه الصلاحية", isError = true)
                    )
                )
            }
            return
        }
        viewModelScope.launch {
            _state.update { it.copy(busyUuid = account.localUuid) }
            try {
                appUsersRepository.updatePermissions(account.localUuid, next, currentUsername)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        events = it.events.enqueue(
                            UiMessage(
                                "تعذر حفظ صلاحيات ${account.username}: ${e.userMessage("")}",
                                isError = true
                            )
                        )
                    )
                }
            } finally {
                _state.update { it.copy(busyUuid = null) }
            }
        }
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    private fun Exception.userMessage(fallback: String): String = when (this) {
        is AppUserException -> message ?: fallback
        else -> if (fallback.isEmpty()) message ?: "حدث خطأ غير متوقع"
            else "$fallback: ${message ?: "حدث خطأ غير متوقع"}"
    }
}
