package com.marina.marina.presentation.auth

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.usecase.auth.LoginUseCase
import com.marina.marina.domain.usecase.auth.LogoutUseCase
import com.marina.marina.domain.repository.AppUsersRepository
import com.marina.marina.domain.session.AppUserSessionGuard
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.usecase.auth.RestoreSessionUseCase
import dagger.Lazy
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

@HiltViewModel
class AuthViewModel @Inject constructor(
    private val loginUseCase: LoginUseCase,
    private val restoreSessionUseCase: RestoreSessionUseCase,
    private val logoutUseCase: LogoutUseCase,
    private val syncPreferences: SyncPreferences,
    // كسول: مراقبة حساب الجلسة تبدأ بعد دخول app_users فقط.
    private val appUsersRepositoryProvider: Lazy<AppUsersRepository>,
    private val sessionManager: UserSessionManager
) : ViewModel() {

    private val _authState = MutableStateFlow(AuthState(isAuthenticated = false, isRestoring = true))
    val authState: StateFlow<AuthState> = _authState.asStateFlow()

    /** ✅ حالة «تذكرني» — تُحمّل من التخزين مثل _loadRememberMe في Dart. */
    private val _rememberMe = MutableStateFlow(true)
    val rememberMe: StateFlow<Boolean> = _rememberMe.asStateFlow()

    private var sessionGuardJob: Job? = null

    init {
        _rememberMe.value = syncPreferences.getRememberMe()
        restoreSession()
    }

    /**
     * جلسة app_users محفوظة عبر الإغلاق والفتح، لكن تعطيل الحساب أو
     * تغيير كلمته/صلاحياته الواصل بالمزامنة والتطبيق مفتوح يقطعها
     * فوراً؛ والصلاحيات تتجدد من الحساب الحي دون دخول جديد.
     */
    private fun watchAppUserSession(user: AuthUser) {
        sessionGuardJob?.cancel()
        val uuid = user.cloudUserId?.trim()?.takeIf { it.isNotEmpty() } ?: return
        sessionGuardJob = viewModelScope.launch {
            appUsersRepositoryProvider.get().observeAccounts().collect { accounts ->
                val current = _authState.value.currentUser ?: return@collect
                if (current.cloudUserId != uuid) return@collect
                when (val decision = AppUserSessionGuard.evaluate(
                    current, accounts.firstOrNull { it.localUuid == uuid }
                )) {
                    is AppUserSessionGuard.Decision.Keep -> {
                        if (decision.user != current) {
                            _authState.value = _authState.value.copy(currentUser = decision.user)
                            // الشاشات وبوابات الصلاحيات تقرأ
                            // UserSessionManager لا هذه الحالة — بدونه
                            // لا تسري الصلاحيات المتغيرة حية. التحديث
                            // الحي لا يعيد بدء جلسة الدفع (هويتها ووقت
                            // بدئها ثابتان)؛ وإن غابت الجلسة أصلاً تُبدأ.
                            if (sessionManager.currentUser.value == null) {
                                sessionManager.startSession(decision.user)
                            } else {
                                sessionManager.refreshCurrentUser(decision.user)
                            }
                        }
                    }
                    AppUserSessionGuard.Decision.Cut -> logout()
                }
            }
        }
    }

    fun setRememberMe(value: Boolean) {
        _rememberMe.value = value
    }

    private fun restoreSession() {
        viewModelScope.launch {
            runCatching { restoreSessionUseCase() }
                .onSuccess { user ->
                    _authState.value = if (user != null) {
                        AuthState(isAuthenticated = true, currentUser = user, rememberMe = true)
                            .also { watchAppUserSession(user) }
                    } else {
                        AuthState(isAuthenticated = false, isRestoring = false)
                    }
                }
                .onFailure { error ->
                    // A corrupt/legacy local session must not crash the process
                    // during the first composition. Treat it as signed out and
                    // let the user authenticate again.
                    _authState.value = AuthState(
                        isAuthenticated = false,
                        isRestoring = false,
                        error = error.message
                    )
                }
            }
        }

    fun login(username: String, password: String, rememberMe: Boolean = true) {
        _authState.value = _authState.value.copy(isRestoring = true, error = null)

        viewModelScope.launch {
            loginUseCase(username, password, rememberMe)
                .onSuccess { user ->
                    _authState.value = AuthState(
                        isAuthenticated = true,
                        currentUser = user,
                        rememberMe = true
                    )
                    watchAppUserSession(user)
                }
                .onFailure { error ->
                    _authState.value = AuthState(
                        isAuthenticated = false,
                        isRestoring = false,
                        error = error.message ?: "Login failed"
                    )
                }
        }
    }

    fun logout() {
        sessionGuardJob?.cancel()
        logoutUseCase()
        _authState.value = AuthState(isAuthenticated = false, isRestoring = false)
    }
}

data class AuthState(
    val isAuthenticated: Boolean = false,
    val isRestoring: Boolean = false,
    val currentUser: AuthUser? = null,
    val rememberMe: Boolean = false,
    val error: String? = null
)
