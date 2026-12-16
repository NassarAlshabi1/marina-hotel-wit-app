package com.marina.marina.presentation.common

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.ViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.session.UserSessionManager
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.flow.StateFlow

/**
 * بوابات الصلاحيات للشاشات التي لا تملك ViewModel يراقب الجلسة
 * (المصروفات/المخزون يراقبانها أصلاً في حالتهما): مستخدم الجلسة
 * الحالي حياً من [UserSessionManager]، فتتبدل الأزرار فور تبدل
 * الجلسة/الصلاحيات بلا إعادة إنشاء الشاشة.
 *
 * غياب المستخدم (لا جلسة) = لا صلاحية (إغلاق آمن)؛ المدير والحساب
 * المدمج (`admin`/`all`) يجتازان كل بوابة عبر [AuthUser.canPerform].
 */
@HiltViewModel
class SessionPermissionsViewModel @Inject constructor(
    sessionManager: UserSessionManager
) : ViewModel() {
    val currentUser: StateFlow<AuthUser?> = sessionManager.currentUser
}

/** مستخدم الجلسة الحالي داخل أي شاشة Compose. */
@Composable
fun rememberCurrentUser(
    viewModel: SessionPermissionsViewModel = hiltViewModel()
): AuthUser? {
    val user by viewModel.currentUser.collectAsStateWithLifecycle()
    return user
}

/** اختصار بوابة: هل يستطيع مستخدم الجلسة تنفيذ عملية على وحدة؟ */
fun AuthUser?.can(module: String, action: String): Boolean =
    this?.canPerform(module, action) == true
