package com.marina.marina.domain.model

import android.os.Parcelable
import kotlinx.parcelize.Parcelize

@Parcelize
data class AuthUser(
    val id: Int = 0,
    val username: String = "",
    val fullName: String = "",
    val userType: String = "",
    val cloudUserId: String? = null,
    val permissions: List<String> = emptyList()
) : Parcelable {
    val name: String get() = if (fullName.isNotEmpty()) fullName else username
    val isAdmin: Boolean get() = userType == "admin" || permissions.contains("all")

    /**
     * Dart `AuthLocalStore.isManagerialRole` + `AuthUser.canManageRecords`:
     * تعديل/حذف السجلات الموجودة (وإلغاء الدفعات) مقيّد بالدور —
     * admin أو manager أو supervisor أو صلاحية 'all'.
     */
    val canManageRecords: Boolean
        get() = userType == "admin" || userType == "manager" ||
            userType == "supervisor" || permissions.contains("all")

    /**
     * إلغاء دفعة (void) — قواعد المنح (قرار توافق موثّق 2026-12-16):
     *  • المدير/`all`: دائماً.
     *  • المفتاح الصريح `payments.void`: يمنح أي دور (تحكّم المالك).
     *  • الدور الإداري (manager/supervisor): يبقى مانحاً كما كان قبل
     *    المفتاح الجديد حتى لا تنكسر الحسابات القائمة — لسحب الإلغاء
     *    من مشرف/مدير فرعي يُغيَّر دوره وتُمنح مفاتيحه صراحةً.
     *  • مفتاح `payments` القديم و`payments.delete` لا يمنحان الإلغاء
     *    ضمنياً: لم يمنحاه تاريخياً (كان قيد دور)، والحذف ≠ إلغاء
     *    محاسبي بأثر تدقيق، فلا توسعة صامتة لصلاحية حساسة.
     */
    val canVoidPayments: Boolean
        get() = isAdmin || canManageRecords ||
            PermissionCatalog.PAYMENTS_VOID in permissions

    /**
     * خصم مبلغ — كان للمدير فقط، فالتوافق يقتضي ألا يرثه أحد ضمنياً:
     * المدير/`all` أو المفتاح الصريح `payments.discount` فقط؛ لا
     * الدور الإداري ولا مفتاح `payments` القديم ولا `payments.delete`.
     */
    val canDiscountPayments: Boolean
        get() = isAdmin || PermissionCatalog.PAYMENTS_DISCOUNT in permissions

    /**
     * Dart `AuthLocalStore.canPerform(module, action)` حرفياً:
     * view/create متاحان لكل مستخدم يملك دخول الوحدة، بينما
     * update/delete يتطلبان دوراً إدارياً (canManageRecords) **أو**
     * منح المفتاح الدقيق `module.action` صراحةً في المصفوفة.
     */
    fun canPerform(module: String, action: String): Boolean {
        // العمليتان الحساسيتان لهما قواعدهما الصريحة أعلاه، لا قاعدة
        // update/delete العامة (التي كانت ستمنح الخصم لكل إداري).
        if (module == "payments" && action == "void") return canVoidPayments
        if (module == "payments" && action == "discount") return canDiscountPayments
        if (isAdmin) return true
        val canEnter = permissions.contains(module) ||
            permissions.any { it.startsWith("$module.") }
        if (!canEnter) return false
        if (action == "view" || action == "create") return true
        return canManageRecords || permissions.contains("$module.$action")
    }

    /** Dart `canAccessModule` — visibility gate for whole screens. */
    fun canAccessModule(module: String): Boolean =
        isAdmin || permissions.contains("all") || permissions.any { it == module || it.startsWith("$module.") }
}
