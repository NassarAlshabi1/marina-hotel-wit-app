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
    fun `managerial role keeps void for compatibility but never discount`() {
        listOf("manager", "supervisor").forEach { type ->
            val managerial = user(type, "payments.view")
            assertTrue("$type void", managerial.canVoidPayments)
            assertFalse("$type discount", managerial.canDiscountPayments)
            // حتى بلا أي مفتاح مدفوعات: قيد الدور القديم كما كان.
            assertTrue(user(type).canVoidPayments)
        }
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
}
