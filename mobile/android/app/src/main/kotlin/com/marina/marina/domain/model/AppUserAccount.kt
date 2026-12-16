package com.marina.marina.domain.model

/**
 * حساب مستخدم تطبيق من جدول `app_users` المتزامن — نظير بطاقة
 * `_UserAccountSummary` في Dart لكن بهوية UUID (قاعدة المالك: لا ربط
 * ولا هوية بالـ`id` الرقمي المحلي).
 *
 * [isFixed] للحساب المدمج الثابت (admin) المعروض مقفلاً بلا تعديل/حذف؛
 * لا يُخزَّن في `app_users` ولا يحمل كلمة مرور هنا إطلاقاً.
 */
data class AppUserAccount(
    val localUuid: String,
    val username: String,
    val fullName: String,
    val userType: String,
    val permissions: Set<String> = emptySet(),
    val active: Boolean = true,
    val lastLogin: Long? = null,
    val credentialsVersion: Int = 0,
    val isFixed: Boolean = false
) {
    val displayName: String get() = fullName.ifBlank { username }

    /** مدير بمعنى Dart: نوع admin أو صلاحية `all`. */
    val isAdminAccount: Boolean
        get() = userType.trim().lowercase() == AppUserTypes.ADMIN || "all" in permissions

    val typeLabel: String get() = AppUserTypes.label(userType)

    companion object {
        /** بطاقة الحساب المدمج الثابت — عرض فقط، بلا أي بيانات اعتماد. */
        fun fixedAdmin(): AppUserAccount = AppUserAccount(
            localUuid = "",
            username = "admin",
            fullName = "مدير النظام",
            userType = AppUserTypes.ADMIN,
            permissions = setOf("all"),
            active = true,
            isFixed = true
        )
    }
}

/** خطأ قواعد مستخدمي التطبيق — رسالته عربية جاهزة للعرض كما في Dart. */
class AppUserException(message: String) : Exception(message)

/**
 * قواعد حماية حسابات `app_users` — Dart أصلاً + تحسينات معلنة:
 *
 *  • الاسم المحجوز/المكرر: Dart يقارن بعد trim وبحساسية حالة الأحرف
 *    (`Admin` يمر عنده)؛ هنا المقارنة **بلا حساسية لحالة الأحرف**
 *    للاسم المحجوز والمكرر والحساب الحالي، فلا ينشأ حسابان يختلفان
 *    بحالة حرف فقط ويتصادمان عند الدخول.
 *  • لا حذف/تعطيل/تخفيض **آخر مدير نشط** في `app_users` (Dart لا
 *    يحميه) — الحساب المدمج يبقى مخرج طوارئ، لكن القاعدة تمنع
 *    إفراغ الإدارة المتزامنة بصمت.
 *  • لا حذف/تعطيل/تخفيض الحساب الحالي نفسه (Dart يمنع حذفه فقط).
 *  • لا إفراغ صلاحيات مدير (مصفوفته مقفلة في Dart أيضاً).
 *
 * كل دالة ترمي [AppUserException] برسالة عربية عند المنع، وتعود بصمت
 * عند السماح — قابلة للاختبار بلا Android.
 */
object AppUserGuards {

    /** أسماء محجوزة للحسابات الثابتة المدمجة. */
    val reservedUsernames: Set<String> = setOf("admin")

    fun normalizeUsername(username: String): String = username.trim()

    private fun sameUsername(a: String, b: String): Boolean =
        a.trim().equals(b.trim(), ignoreCase = true)

    fun isReserved(username: String): Boolean =
        reservedUsernames.any { sameUsername(it, username) }

    fun isCurrent(account: AppUserAccount, currentUsername: String?): Boolean =
        !currentUsername.isNullOrBlank() && sameUsername(account.username, currentUsername)

    /** تحقق إنشاء: اسم/اسم كامل/كلمة مرور ≥4 + تأكيد/صلاحية واحدة على الأقل لغير المدير. */
    fun validateCreate(
        fullName: String,
        username: String,
        password: String,
        confirmPassword: String,
        userType: String,
        permissions: Set<String>,
        existing: List<AppUserAccount>
    ) {
        if (fullName.isBlank()) throw AppUserException("الاسم مطلوب")
        val normalized = normalizeUsername(username)
        if (normalized.isEmpty()) throw AppUserException("اسم المستخدم مطلوب")
        if (isReserved(normalized)) throw AppUserException("اسم المستخدم محجوز")
        if (existing.any { sameUsername(it.username, normalized) }) {
            throw AppUserException("اسم المستخدم موجود مسبقاً")
        }
        validatePassword(password, confirmPassword, required = true)
        validatePermissions(userType, permissions)
    }

    /** كلمة مرور Dart: 4 رموز على الأقل + تطابق التأكيد. عند التعديل اختيارية. */
    fun validatePassword(password: String, confirmPassword: String, required: Boolean) {
        if (password.isEmpty()) {
            if (required) throw AppUserException("أدخل 4 أرقام/رموز على الأقل")
            return
        }
        if (password.length < 4) throw AppUserException("أدخل 4 أرقام/رموز على الأقل")
        if (password != confirmPassword) throw AppUserException("كلمتا المرور غير متطابقتين")
    }

    /** غير المدير يحتاج صلاحية واحدة على الأقل في حوارات الإضافة/التعديل (Dart). */
    fun validatePermissions(userType: String, permissions: Set<String>) {
        if (AppUserTypes.normalize(userType) == AppUserTypes.ADMIN) return
        if (PermissionCatalog.sanitize(permissions).isEmpty()) {
            throw AppUserException("اختر صلاحية واحدة على الأقل")
        }
    }

    /** عدد المديرين النشطين غير المحذوفين في القائمة (المدمج الثابت لا يُحتسب). */
    fun activeAdminCount(accounts: List<AppUserAccount>): Int =
        accounts.count { !it.isFixed && it.active && it.isAdminAccount }

    private fun isLastActiveAdmin(target: AppUserAccount, accounts: List<AppUserAccount>): Boolean =
        target.active && target.isAdminAccount && activeAdminCount(accounts) <= 1

    fun validateDelete(
        target: AppUserAccount,
        accounts: List<AppUserAccount>,
        currentUsername: String?
    ) {
        if (target.isFixed) throw AppUserException("لا يمكن حذف الحساب الثابت")
        if (isCurrent(target, currentUsername)) {
            throw AppUserException("لا يمكن حذف الحساب المستخدم حالياً")
        }
        if (isLastActiveAdmin(target, accounts)) {
            throw AppUserException("لا يمكن حذف آخر مدير نشط")
        }
    }

    fun validateSetActive(
        target: AppUserAccount,
        active: Boolean,
        accounts: List<AppUserAccount>,
        currentUsername: String?
    ) {
        if (target.isFixed) throw AppUserException("لا يمكن تعطيل الحساب الثابت")
        if (active) return
        if (isCurrent(target, currentUsername)) {
            throw AppUserException("لا يمكن تعطيل الحساب المستخدم حالياً")
        }
        if (isLastActiveAdmin(target, accounts)) {
            throw AppUserException("لا يمكن تعطيل آخر مدير نشط")
        }
    }

    /**
     * تحقق تعديل (اسم/نوع/صلاحيات/كلمة مرور اختيارية): يمنع تخفيض
     * الحساب الحالي أو آخر مدير نشط من مدير إلى غير مدير، وإفراغ
     * صلاحيات مدير يبقى مديراً.
     */
    fun validateUpdate(
        target: AppUserAccount,
        newFullName: String,
        newUserType: String,
        newPermissions: Set<String>,
        newPassword: String,
        confirmPassword: String,
        accounts: List<AppUserAccount>,
        currentUsername: String?
    ) {
        if (target.isFixed) throw AppUserException("لا يمكن تعديل الحساب الثابت")
        if (newFullName.isBlank()) throw AppUserException("الاسم مطلوب")
        validatePassword(newPassword, confirmPassword, required = false)
        val normalizedType = AppUserTypes.normalize(newUserType)
        val staysAdmin = normalizedType == AppUserTypes.ADMIN || "all" in newPermissions
        if (target.isAdminAccount && !staysAdmin) {
            if (isCurrent(target, currentUsername)) {
                throw AppUserException("لا يمكن تخفيض صلاحيات الحساب المستخدم حالياً")
            }
            if (isLastActiveAdmin(target, accounts)) {
                throw AppUserException("لا يمكن تخفيض آخر مدير نشط")
            }
        }
        // نوع admin تُخزَّن صلاحياته مفاتيح الوحدات كلها (Dart) فلا تُفرغ أبداً.
        validatePermissions(normalizedType, newPermissions)
    }

    /**
     * حفظ مصفوفة حية من البطاقة: Dart يسمح بإفراغ صلاحيات غير المدير
     * (زر «إزالة جميع الصلاحيات»)، لكن إفراغ مدير ممنوع، وتخفيض
     * الحالي/آخر مدير بإزالة `all` ممنوع أيضاً.
     */
    fun validatePermissionsSave(
        target: AppUserAccount,
        newPermissions: Set<String>,
        accounts: List<AppUserAccount>,
        currentUsername: String?
    ) {
        if (target.isFixed) throw AppUserException("لا يمكن تعديل صلاحيات الحساب الثابت")
        val cleaned = PermissionCatalog.sanitize(newPermissions)
        if (target.isAdminAccount) {
            val staysAdmin = target.userType.trim().lowercase() == AppUserTypes.ADMIN ||
                "all" in cleaned
            if (!staysAdmin) {
                if (isCurrent(target, currentUsername)) {
                    throw AppUserException("لا يمكن تخفيض صلاحيات الحساب المستخدم حالياً")
                }
                if (isLastActiveAdmin(target, accounts)) {
                    throw AppUserException("لا يمكن تخفيض آخر مدير نشط")
                }
            }
            if (cleaned.isEmpty()) throw AppUserException("لا يمكن إفراغ صلاحيات مدير")
        }
    }
}
