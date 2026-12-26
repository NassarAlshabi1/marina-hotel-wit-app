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
    val permissions: List<String> = emptyList(),
    /**
     * نسخة اعتمادات حساب `app_users` لحظة الدخول — استعادة الجلسة
     * تقارنها بالحالية فتقطع الجلسة عند تغيير كلمة/صلاحيات/تفعيل
     * (كلها تزيد credentials_version). 0 = لقطة قبل هذا العقد أو
     * حساب غير app_users (مدمج/Worker).
     */
    val credentialsVersion: Int = 0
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

    /** المدير كامل في التسوية: admin/`all` أو دور manager، بلا مفتاح. */
    val isSettlementManager: Boolean
        get() = isAdmin || userType.trim().lowercase() == "manager"

    /**
     * خصم/زيادة مبلغ (خطة التسوية 4.1/7): المدير كامل ولو بلا
     * مفتاح `payments.discount`، أو صاحب المفتاح الصريح. لا
     * المشرف ولا مفتاح `payments` القديم ولا `payments.delete`.
     */
    val canDiscountPayments: Boolean
        get() = isSettlementManager ||
            PermissionCatalog.PAYMENTS_DISCOUNT in permissions

    /** عرض التخفيض/الزيادة بحسب الصلاحية، وللمدير عرض كامل. */
    val canViewPriceAdjustments: Boolean
        get() = canDiscountPayments

    /**
     * تصحيح/إلغاء/سريان تعديل سعر بأثر رجعي: للمدير الكامل فقط
     * (ولو بلا مفتاح الخصم)؛ صاحب المفتاح وحده يغيّر من اليوم/
     * المستقبل ويوقف من اليوم، ولا يمسّ الماضي.
     */
    val canRetroactivePriceCorrection: Boolean
        get() = isSettlementManager

    /**
     * تأكيد كتابات مساعد Cloudflare AI: admin/manager فقط، مطابقة
     * لبوابة الـWorker (`handleAiRequest`) — المشرف مستبعد رغم
     * [canManageRecords]. البوابة المحلية تمنع تنفيذ خطة معلّقة
     * بحساب موظف حتى لو كان توكن خدمة المزامنة بدور admin؛
     * والخادم يبقى الحسم الثاني عند وصول الطلب.
     */
    val canConfirmAiWrites: Boolean
        get() = isAdmin || userType.trim().lowercase() == "manager"

    /**
     * رفع/حذف إعداد Telegram المركزي: admin/manager فقط، مطابقة
     * لبوابة الـWorker (`PUT`/`DELETE /api/telegram-config` —
     * staff ‏403). المشرف والموظف لا يريان زر الحذف ولا يحذفان؛
     * الجلب وحده متاح لكل مصادَق ليعمل الإعداد على كل جهاز.
     */
    val canManageTelegramConfig: Boolean
        get() = isAdmin || userType.trim().lowercase() == "manager"

    /**
     * عرض التخفيض/الزيادة (قرار المالك 2026-12-22): بحسب الصلاحية —
     * صاحب `payments.discount` يرى التفاصيل، وللمدير (`manager`)
     * عرض كامل ولو بلا مفتاح الخصم، والمدير العام/`all` كذلك.
     * العرض لا يمنح التعديل: التعديل/الإلغاء يبقيان بـ
     * [canDiscountPayments] حصراً، فمدير بلا مفتاح يرى ولا يعدّل.
     */
    val canViewPriceAdjustments: Boolean
        get() = canDiscountPayments || userType == "manager"

    /**
     * تأكيد كتابات مساعد Cloudflare AI: admin/manager فقط، مطابقة
     * لبوابة الـWorker (`handleAiRequest`) — المشرف مستبعد رغم
     * [canManageRecords]. البوابة المحلية تمنع تنفيذ خطة معلّقة
     * بحساب موظف حتى لو كان توكن خدمة المزامنة بدور admin؛
     * والخادم يبقى الحسم الثاني عند وصول الطلب.
     */
    val canConfirmAiWrites: Boolean
        get() = isAdmin || userType.trim().lowercase() == "manager"

    /**
     * رفع/حذف إعداد Telegram المركزي: admin/manager فقط، مطابقة
     * لبوابة الـWorker (`PUT`/`DELETE /api/telegram-config` —
     * staff ‏403). المشرف والموظف لا يريان زر الحذف ولا يحذفان؛
     * الجلب وحده متاح لكل مصادَق ليعمل الإعداد على كل جهاز.
     */
    val canManageTelegramConfig: Boolean
        get() = isAdmin || userType.trim().lowercase() == "manager"

    /**
     * سداد دين كامل/جزئي — قواعد المنح (2026-12-16):
     *  • المدير/`all` أو المفتاح الصريح `debts.settle`: دائماً (محصّل
     *    يُمنح السداد دون تعديل سجل الدين).
     *  • من يملك `debts.update` فعلياً عبر [canPerform] (مفتاح دقيق أو
     *    دور إداري مع دخول الوحدة): يملك السداد أصلاً من حوار تعديل
     *    الدين (المدفوع/المسدد)، فحجبه عن زر السداد مسرحية لا حماية.
     *  • مفتاح `debts` القديم وحده و`debts.view`/`create` لغير الإداري:
     *    لا سداد ضمنياً.
     */
    val canSettleDebts: Boolean
        get() = isAdmin || PermissionCatalog.DEBTS_SETTLE in permissions ||
            canPerform("debts", "update")

    /**
     * سلفة/سحب/خصم موظف (نقد يخرج، ويُنشئ مصروف راتب مرآة) — كنموذج
     * الخصم: المدير/`all` أو المفتاح الصريح `employees.withdraw` فقط.
     * لا الدور الإداري ولا `employees.update` ولا مفتاح الوحدة القديم
     * يمنحونه ضمنياً؛ تعديل بيانات موظف ≠ صرف مال له. الحارس نفسه
     * يغطي مسار مصروف «رواتب» في شاشة المصروفات فلا التفاف.
     */
    val canWithdrawEmployee: Boolean
        get() = isAdmin || PermissionCatalog.EMPLOYEES_WITHDRAW in permissions

    /**
     * إنجاز ملاحظة (تعليمها «تم القراءة»): المدير/`all` أو المفتاح
     * الصريح `notes.complete`، أو من يملك `notes.update` فعلياً عبر
     * [canPerform] (محرر الملاحظات ينجزها طبيعياً). مفتاح `notes`
     * القديم و`notes.view`/`create` لغير الإداري لا يمنحانه ضمنياً.
     */
    val canCompleteNotes: Boolean
        get() = isAdmin || PermissionCatalog.NOTES_COMPLETE in permissions ||
            canPerform("notes", "update")

    /**
     * تسجيل مغادرة من شاشة المدفوعات (عادية أو مبكرة بمردودها):
     * المدير/`all` أو المفتاح الصريح `bookings.checkout` (استقبال
     * يغادر دون تعديل حجز كامل)، أو من يملك `bookings.update` فعلياً
     * عبر [canPerform] — يملك إكمال الحجز من محرر الحجز أصلاً.
     * مفتاح `bookings` القديم و`bookings.view`/`create` لغير الإداري
     * لا يمنحانه ضمنياً.
     */
    val canCheckoutBookings: Boolean
        get() = isAdmin || PermissionCatalog.BOOKINGS_CHECKOUT in permissions ||
            canPerform("bookings", "update")

    /**
     * Dart `AuthLocalStore.canPerform(module, action)` حرفياً:
     * view/create متاحان لكل مستخدم يملك دخول الوحدة، بينما
     * update/delete يتطلبان دوراً إدارياً (canManageRecords) **أو**
     * منح المفتاح الدقيق `module.action` صراحةً في المصفوفة.
     */
    fun canPerform(module: String, action: String): Boolean {
        // العمليات الحساسة لها قواعدها الصريحة أعلاه، لا قاعدة
        // update/delete العامة (التي كانت ستمنح الخصم لكل إداري).
        if (module == "payments" && action == "void") return canVoidPayments
        if (module == "payments" && action == "discount") return canDiscountPayments
        if (module == "debts" && action == "settle") return canSettleDebts
        if (module == "employees" && action == "withdraw") return canWithdrawEmployee
        if (module == "notes" && action == "complete") return canCompleteNotes
        if (module == "bookings" && action == "checkout") return canCheckoutBookings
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
