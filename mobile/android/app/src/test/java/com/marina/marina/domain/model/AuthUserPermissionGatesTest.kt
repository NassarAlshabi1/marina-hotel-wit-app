package com.marina.marina.domain.model

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * بوابات الصلاحيات الدقيقة (2026-12-16): إلغاء دفعة/خصم بمفتاحين
 * صريحين، الدخول إلى الإعدادات، والإضافة/التعديل/الحذف عبر
 * [AuthUser.canPerform] — مع قواعد المنح الضمني الموثقة: المدير/`all`
 * يملك الكل، الدور الإداري يبقي إلغاء الدفعة توافقاً، ومفتاح
 * `payments` القديم و`payments.delete` لا يمنحان أياً منهما ضمنياً.
 *
 * والبوابات المربوطة لاحقاً في اليوم نفسه: سداد دين (`debts.settle`)،
 * سلفة/سحب موظف (`employees.withdraw` صريح فقط)، إنجاز ملاحظة
 * (`notes.complete`)، تسجيل مغادرة (`bookings.checkout`) — مفتاح
 * الوحدة القديم وحده لا يمنح أياً منها لغير الإداري.
 */
class AuthUserPermissionGatesTest {

    private fun user(type: String, vararg permissions: String) = AuthUser(
        username = "u", userType = type, permissions = permissions.toList()
    )

    @Test
    fun `admin and all keep everything`() {
        val admin = user("admin")
        val all = user("employee", "all")
        listOf(admin, all).forEach { u ->
            assertTrue(u.canVoidPayments)
            assertTrue(u.canDiscountPayments)
            assertTrue(u.canPerform("payments", "void"))
            assertTrue(u.canPerform("payments", "discount"))
            assertTrue(u.canAccessModule("settings"))
            assertTrue(u.canPerform("bookings", "delete"))
            assertTrue(u.canSettleDebts)
            assertTrue(u.canWithdrawEmployee)
            assertTrue(u.canCompleteNotes)
            assertTrue(u.canCheckoutBookings)
            assertTrue(u.canPerform("debts", "settle"))
            assertTrue(u.canPerform("employees", "withdraw"))
            assertTrue(u.canPerform("notes", "complete"))
            assertTrue(u.canPerform("bookings", "checkout"))
        }
    }

    @Test
    fun `explicit void key grants any role, discount key likewise`() {
        val employee = user("employee", "payments.view", "payments.void")
        assertTrue(employee.canVoidPayments)
        assertTrue(employee.canPerform("payments", "void"))
        assertFalse(employee.canDiscountPayments)

        val accountant = user("accountant", "payments.discount")
        assertTrue(accountant.canDiscountPayments)
        assertTrue(accountant.canPerform("payments", "discount"))
        assertFalse(accountant.canVoidPayments)
    }

    @Test
    fun `manager full without key supervisor never discount`() {
        // خطة التسوية 4.1/7: المدير كامل ولو بلا payments.discount.
        assertTrue(user("manager").canDiscountPayments)
        assertTrue(user("manager").canRetroactivePriceCorrection)
        assertTrue(user("manager").canVoidPayments)
        // المشرف وحده لا يرث الخصم ولا الرجعي.
        assertFalse(user("supervisor").canDiscountPayments)
        assertFalse(user("supervisor").canRetroactivePriceCorrection)
        assertTrue(user("supervisor").canVoidPayments)
    }

    @Test
    fun `price adjustments shown by permission and manager sees full`() {
        // المدير كامل عرضاً وتعديلاً ولو بلا مفتاح الخصم.
        val manager = user("manager", "payments.view")
        assertTrue(manager.canViewPriceAdjustments)
        assertTrue(manager.canDiscountPayments)
        // صاحب مفتاح الخصم يرى بأي دور.
        assertTrue(user("accountant", "payments.discount").canViewPriceAdjustments)
        assertTrue(user("admin").canViewPriceAdjustments)
        assertTrue(user("employee", "all").canViewPriceAdjustments)
        // بلا مفتاح: موظف/مشرف/مفتاح وحدة قديم لا يرون التخفيض أو الزيادة.
        assertFalse(user("employee", "payments.view").canViewPriceAdjustments)
        assertFalse(user("supervisor", "payments.view").canViewPriceAdjustments)
        assertFalse(user("employee", "payments").canViewPriceAdjustments)
        assertFalse(user("employee").canViewPriceAdjustments)
    }

    @Test
    fun `ai write confirmation is admin or manager only`() {
        // مطابقة بوابة الـWorker: المشرف مستبعد رغم دوره الإداري،
        // ومفاتيح الوحدات لا تمنح تأكيد كتابات المساعد.
        assertTrue(user("admin").canConfirmAiWrites)
        assertTrue(user("manager").canConfirmAiWrites)
        assertTrue(user("employee", "all").canConfirmAiWrites)
        assertFalse(user("supervisor", "settings").canConfirmAiWrites)
        assertFalse(user("employee", "settings").canConfirmAiWrites)
        assertFalse(user("accountant", "payments.discount").canConfirmAiWrites)
    }

    @Test
    fun `telegram config delete is admin or manager only`() {
        // مطابقة عقد DELETE /api/telegram-config الخادمي:
        // الموظف والمشرف لا يريان الحذف ولا يحذفان.
        assertTrue(user("admin").canManageTelegramConfig)
        assertTrue(user("manager").canManageTelegramConfig)
        assertTrue(user("employee", "all").canManageTelegramConfig)
        assertFalse(user("supervisor", "settings").canManageTelegramConfig)
        assertFalse(user("employee", "settings").canManageTelegramConfig)
        assertFalse(user("accountant").canManageTelegramConfig)
    }

    @Test
    fun `price adjustments shown by permission and manager sees full`() {
        // المدير عرض كامل ولو بلا مفتاح الخصم — عرض فقط لا تعديل.
        val manager = user("manager", "payments.view")
        assertTrue(manager.canViewPriceAdjustments)
        assertFalse(manager.canDiscountPayments)
        // صاحب مفتاح الخصم يرى بأي دور.
        assertTrue(user("accountant", "payments.discount").canViewPriceAdjustments)
        assertTrue(user("admin").canViewPriceAdjustments)
        assertTrue(user("employee", "all").canViewPriceAdjustments)
        // بلا مفتاح: موظف/مشرف/مفتاح وحدة قديم لا يرون التخفيض أو الزيادة.
        assertFalse(user("employee", "payments.view").canViewPriceAdjustments)
        assertFalse(user("supervisor", "payments.view").canViewPriceAdjustments)
        assertFalse(user("employee", "payments").canViewPriceAdjustments)
        assertFalse(user("employee").canViewPriceAdjustments)
    }

    @Test
    fun `ai write confirmation is admin or manager only`() {
        // مطابقة بوابة الـWorker: المشرف مستبعد رغم دوره الإداري،
        // ومفاتيح الوحدات لا تمنح تأكيد كتابات المساعد.
        assertTrue(user("admin").canConfirmAiWrites)
        assertTrue(user("manager").canConfirmAiWrites)
        assertTrue(user("employee", "all").canConfirmAiWrites)
        assertFalse(user("supervisor", "settings").canConfirmAiWrites)
        assertFalse(user("employee", "settings").canConfirmAiWrites)
        assertFalse(user("accountant", "payments.discount").canConfirmAiWrites)
    }

    @Test
    fun `telegram config delete is admin or manager only`() {
        // مطابقة عقد DELETE /api/telegram-config الخادمي:
        // الموظف والمشرف لا يريان الحذف ولا يحذفان.
        assertTrue(user("admin").canManageTelegramConfig)
        assertTrue(user("manager").canManageTelegramConfig)
        assertTrue(user("employee", "all").canManageTelegramConfig)
        assertFalse(user("supervisor", "settings").canManageTelegramConfig)
        assertFalse(user("employee", "settings").canManageTelegramConfig)
        assertFalse(user("accountant").canManageTelegramConfig)
    }

    @Test
    fun `legacy payments module key and delete imply neither void nor discount`() {
        val legacyModule = user("employee", "payments")
        assertFalse(legacyModule.canVoidPayments)
        assertFalse(legacyModule.canDiscountPayments)
        // لكنه يبقى مانحاً لدخول الوحدة والعرض والإضافة كـDart حرفياً؛
        // التعديل/الحذف لغير الإداري يحتاجان المفتاح الدقيق صراحةً.
        assertTrue(legacyModule.canPerform("payments", "create"))
        assertFalse(legacyModule.canPerform("payments", "update"))
        assertFalse(legacyModule.canPerform("payments", "delete"))

        val deleter = user("employee", "payments.delete")
        assertFalse(deleter.canVoidPayments)
        assertFalse(deleter.canDiscountPayments)
        assertTrue(deleter.canPerform("payments", "delete"))
    }

    @Test
    fun `settings entry needs settings permission`() {
        assertTrue(user("employee", "settings").canAccessModule("settings"))
        assertTrue(user("employee", "settings.view").canAccessModule("settings"))
        assertFalse(user("employee", "rooms", "payments").canAccessModule("settings"))
        assertFalse(user("manager", "dashboard").canAccessModule("settings"))
        assertFalse(user("employee").canAccessModule("settings"))
    }

    @Test
    fun `crud gates follow canPerform across main domains`() {
        val viewer = user(
            "employee",
            "bookings.view", "rooms.view", "debts.view", "notes.view",
            "employees.view", "payments.view"
        )
        // Dart: دخول الوحدة يمنح العرض والإضافة، والتعديل/الحذف يحتاجان
        // مفتاحاً دقيقاً أو دوراً إدارياً.
        listOf("bookings", "rooms", "debts", "notes", "employees", "payments").forEach { module ->
            assertTrue("$module create", viewer.canPerform(module, "create"))
            assertFalse("$module update", viewer.canPerform(module, "update"))
            assertFalse("$module delete", viewer.canPerform(module, "delete"))
        }
        // بلا دخول وحدة لا إضافة أصلاً.
        assertFalse(viewer.canPerform("expenses", "create"))

        val editor = user("employee", "rooms.update", "notes.delete", "debts.create")
        assertTrue(editor.canPerform("rooms", "update"))
        assertFalse(editor.canPerform("rooms", "delete"))
        assertTrue(editor.canPerform("notes", "delete"))
        assertTrue(editor.canPerform("debts", "create"))
        assertFalse(editor.canPerform("debts", "update"))

        // الإداري بدخول الوحدة يعدّل ويحذف كما كان (توافق Dart).
        val supervisor = user("supervisor", "employees.view")
        assertTrue(supervisor.canPerform("employees", "update"))
        assertTrue(supervisor.canPerform("employees", "delete"))
    }

    @Test
    fun `explicit fine keys grant each new gate to any role`() {
        val collector = user("employee", "debts.settle")
        assertTrue(collector.canSettleDebts)
        assertTrue(collector.canPerform("debts", "settle"))
        assertFalse(collector.canWithdrawEmployee)

        val cashier = user("accountant", "employees.withdraw")
        assertTrue(cashier.canWithdrawEmployee)
        assertTrue(cashier.canPerform("employees", "withdraw"))
        assertFalse(cashier.canSettleDebts)

        val receiver = user("employee", "notes.complete")
        assertTrue(receiver.canCompleteNotes)
        assertTrue(receiver.canPerform("notes", "complete"))

        val reception = user("employee", "bookings.checkout")
        assertTrue(reception.canCheckoutBookings)
        assertTrue(reception.canPerform("bookings", "checkout"))
        assertFalse(reception.canCompleteNotes)
    }

    @Test
    fun `legacy module keys and view create imply none of the new gates`() {
        val legacy = user(
            "employee", "debts", "employees", "notes", "bookings"
        )
        assertFalse(legacy.canSettleDebts)
        assertFalse(legacy.canWithdrawEmployee)
        assertFalse(legacy.canCompleteNotes)
        assertFalse(legacy.canCheckoutBookings)

        val viewerCreator = user(
            "employee",
            "debts.view", "debts.create", "employees.view", "employees.create",
            "notes.view", "notes.create", "bookings.view", "bookings.create"
        )
        assertFalse(viewerCreator.canSettleDebts)
        assertFalse(viewerCreator.canWithdrawEmployee)
        assertFalse(viewerCreator.canCompleteNotes)
        assertFalse(viewerCreator.canCheckoutBookings)
        // لكن إنشاء الدين نفسه يبقى بـdebts.create (دخول الوحدة).
        assertTrue(viewerCreator.canPerform("debts", "create"))
        assertFalse(user("employee", "payments.create").canPerform("debts", "create"))
    }

    @Test
    fun `update holders keep settle complete checkout but never withdraw`() {
        // من يعدّل الدين/الملاحظة/الحجز يملك الإجراء من شاشته أصلاً.
        assertTrue(user("employee", "debts.update").canSettleDebts)
        assertTrue(user("employee", "notes.update").canCompleteNotes)
        assertTrue(user("employee", "bookings.update").canCheckoutBookings)
        // تعديل بيانات موظف لا يصرف مالاً له: withdraw صريح فقط.
        assertFalse(user("employee", "employees.update").canWithdrawEmployee)
        assertFalse(user("employee", "employees.delete").canWithdrawEmployee)
        // حذف/تعديل وحدة أخرى لا يسرّب بوابة.
        assertFalse(user("employee", "debts.delete").canSettleDebts)
        assertFalse(user("employee", "notes.delete").canCompleteNotes)
        assertFalse(user("employee", "bookings.delete").canCheckoutBookings)
    }

    @Test
    fun `managerial role with module entry keeps update implied gates only`() {
        listOf("manager", "supervisor").forEach { type ->
            val managerial = user(
                type, "debts.view", "employees.view", "notes.view", "bookings.view"
            )
            assertTrue("$type settle", managerial.canSettleDebts)
            assertTrue("$type complete", managerial.canCompleteNotes)
            assertTrue("$type checkout", managerial.canCheckoutBookings)
            // نقد الموظفين لا يورث من الدور الإداري (كنموذج الخصم).
            assertFalse("$type withdraw", managerial.canWithdrawEmployee)
            // بلا دخول وحدة لا بوابة ضمنية أصلاً.
            val noEntry = user(type)
            assertFalse("$type no-entry settle", noEntry.canSettleDebts)
            assertFalse("$type no-entry checkout", noEntry.canCheckoutBookings)
        }
    }
}
