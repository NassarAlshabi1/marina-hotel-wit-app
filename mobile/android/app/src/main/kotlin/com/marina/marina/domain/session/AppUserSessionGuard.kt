package com.marina.marina.domain.session

import com.marina.marina.domain.model.AppUserAccount
import com.marina.marina.domain.model.AuthUser

/**
 * حارس جلسة حساب `app_users` المتزامن أثناء تشغيل التطبيق:
 * الجلسة محفوظة وتُستعاد عند الفتح، لكن تعطيل الحساب أو حذفه أو
 * تغيير كلمة مروره/صلاحياته (يزيد credentials_version) — ولو وصل
 * بالمزامنة والتطبيق مفتوح — يقطع الجلسة فوراً لا عند الإقلاع
 * التالي فقط. الحساب المدمج/Worker بلا cloudUserId لا يمسّه الحارس.
 */
object AppUserSessionGuard {

    sealed interface Decision {
        /** جلسة سارية؛ [user] بصلاحيات الحساب الحي الحالية. */
        data class Keep(val user: AuthUser) : Decision

        /** قطع الجلسة فوراً (تعطيل/حذف/تغيير اعتمادات). */
        data object Cut : Decision
    }

    fun evaluate(current: AuthUser, account: AppUserAccount?): Decision {
        val uuid = current.cloudUserId?.trim()?.takeIf { it.isNotEmpty() }
            ?: return Decision.Keep(current)
        if (account == null || account.localUuid != uuid || !account.active) {
            return Decision.Cut
        }
        if (current.credentialsVersion > 0 &&
            current.credentialsVersion != account.credentialsVersion
        ) {
            return Decision.Cut
        }
        return Decision.Keep(
            AuthUser(
                id = 0,
                username = account.username,
                fullName = account.displayName,
                userType = account.userType,
                cloudUserId = account.localUuid,
                permissions = if (account.isAdminAccount) listOf("all")
                    else account.permissions.toList(),
                credentialsVersion = account.credentialsVersion
            )
        )
    }
}
