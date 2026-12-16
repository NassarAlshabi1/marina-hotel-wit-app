package com.marina.marina.domain.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** كتالوج الصلاحيات نظير `permission_catalog.dart`: 13 وحدة × 4 عمليات
 *  + عمليتان خاصتان للمدفوعات (إلغاء دفعة/خصم). */
class PermissionCatalogTest {

    @Test
    fun `thirteen modules in Dart order and four actions`() {
        assertEquals(
            listOf(
                "dashboard", "rooms", "bookings", "payments", "debts", "expenses",
                "finance", "reports", "inventory", "employees", "notes",
                "information", "settings"
            ),
            PermissionCatalog.moduleKeys
        )
        assertEquals(listOf("view", "create", "update", "delete"), PermissionCatalog.actionKeys)
        assertEquals(13 + 13 * 4 + 2, PermissionCatalog.editorKeys.size)
        assertEquals(
            listOf("rooms.view", "rooms.create", "rooms.update", "rooms.delete"),
            PermissionCatalog.keysForModule("rooms")
        )
        // العمليتان الحساسيتان للمدفوعات فقط، بعد الأربع الأساسية.
        assertEquals(
            listOf(
                "payments.view", "payments.create", "payments.update",
                "payments.delete", "payments.void", "payments.discount"
            ),
            PermissionCatalog.keysForModule("payments")
        )
        assertEquals(
            listOf("void", "discount"),
            PermissionCatalog.specialActions["payments"]?.map { it.key }
        )
    }

    @Test
    fun `arabic labels`() {
        assertEquals("لوحة التحكم", PermissionCatalog.moduleLabel("dashboard"))
        assertEquals("المعلومية", PermissionCatalog.moduleLabel("information"))
        assertEquals("عرض", PermissionCatalog.actionLabel("view"))
        assertEquals("المدفوعات", PermissionCatalog.labelFor("payments"))
        assertEquals("حذف المدفوعات", PermissionCatalog.labelFor("payments.delete"))
        assertEquals("إلغاء دفعة", PermissionCatalog.labelFor("payments.void"))
        assertEquals("خصم", PermissionCatalog.labelFor("payments.discount"))
        assertEquals("إلغاء دفعة", PermissionCatalog.actionLabel("void"))
        assertEquals("كل الصلاحيات", PermissionCatalog.labelFor("all"))
        assertEquals("unknown", PermissionCatalog.labelFor("unknown"))
    }

    @Test
    fun `module summary rules`() {
        assertEquals("الكل", PermissionCatalog.moduleSummary("rooms", setOf("rooms")))
        assertEquals("الكل", PermissionCatalog.moduleSummary("rooms", setOf("all")))
        assertEquals(
            "الكل",
            PermissionCatalog.moduleSummary(
                "rooms",
                setOf("rooms.view", "rooms.create", "rooms.update", "rooms.delete")
            )
        )
        assertEquals(
            "عرض، تعديل",
            PermissionCatalog.moduleSummary("rooms", setOf("rooms.view", "rooms.update"))
        )
        // أربع المدفوعات الأساسية بلا الخاصتين ليست «الكل» بعد الآن.
        assertEquals(
            "عرض، إضافة، تعديل، حذف",
            PermissionCatalog.moduleSummary(
                "payments",
                setOf("payments.view", "payments.create", "payments.update", "payments.delete")
            )
        )
        assertEquals(
            "الكل",
            PermissionCatalog.moduleSummary(
                "payments",
                PermissionCatalog.keysForModule("payments").toSet()
            )
        )
        assertEquals(
            "إلغاء دفعة، خصم",
            PermissionCatalog.moduleSummary(
                "payments", setOf("payments.void", "payments.discount")
            )
        )
        assertNull(PermissionCatalog.moduleSummary("rooms", setOf("payments")))
        assertNull(PermissionCatalog.moduleSummary("rooms", emptySet()))
    }

    @Test
    fun `summarize and summary line`() {
        assertEquals(
            listOf("الغرف: عرض", "المدفوعات: الكل"),
            PermissionCatalog.summarize(setOf("payments", "rooms.view"))
        )
        assertEquals("كل الصلاحيات", PermissionCatalog.summaryLine(setOf("all")))
        assertEquals("بدون صلاحيات", PermissionCatalog.summaryLine(emptySet()))
        assertEquals(
            "لوحة التحكم: الكل",
            PermissionCatalog.summaryLine(setOf("dashboard"))
        )
    }

    @Test
    fun `sanitize drops unknown keys and orders by catalog`() {
        assertEquals(
            setOf("dashboard", "rooms.view", "payments"),
            PermissionCatalog.sanitize(
                listOf("payments", "bogus", "rooms.view", "dashboard", "rooms.fly", " payments ")
            )
        )
        assertEquals(setOf("all", "rooms"), PermissionCatalog.sanitize(listOf("rooms", "all")))
        // المفاتيح الخاصة الجديدة تنجو من التنقية (تُخزَّن وتتزامن).
        assertEquals(
            setOf("payments.void", "payments.discount"),
            PermissionCatalog.sanitize(listOf("payments.discount", "payments.void", "rooms.void"))
        )
        assertTrue(PermissionCatalog.sanitize(listOf("nope")).isEmpty())
    }

    @Test
    fun `user type labels and normalize`() {
        assertEquals("مدير", AppUserTypes.label("admin"))
        assertEquals("مدير فرعي", AppUserTypes.label("manager"))
        assertEquals("مشرف", AppUserTypes.label("supervisor"))
        assertEquals("محاسب", AppUserTypes.label("accountant"))
        assertEquals("موظف", AppUserTypes.label("employee"))
        assertEquals("مستخدم", AppUserTypes.label(""))
        assertEquals("employee", AppUserTypes.normalize("bogus"))
        assertEquals("admin", AppUserTypes.normalize(" Admin "))
        assertEquals(
            listOf("employee", "supervisor", "accountant", "manager"),
            AppUserTypes.addable
        )
    }

    @Test
    fun `auth user canPerform follows Dart precise keys`() {
        val employee = AuthUser(
            username = "sami", userType = "employee",
            permissions = listOf("rooms.view", "payments.delete")
        )
        assertTrue(employee.canPerform("rooms", "view"))
        assertTrue(employee.canPerform("rooms", "create"))
        assertTrue(!employee.canPerform("rooms", "delete"))
        // المفتاح الدقيق يمنح الحذف لغير الإداري (قاعدة Dart).
        assertTrue(employee.canPerform("payments", "delete"))
        assertTrue(!employee.canPerform("debts", "view"))
        assertTrue(employee.canAccessModule("rooms"))
        assertTrue(!employee.canAccessModule("debts"))

        val supervisor = AuthUser(
            username = "sup", userType = "supervisor", permissions = listOf("rooms")
        )
        assertTrue(supervisor.canPerform("rooms", "delete"))

        val admin = AuthUser(username = "boss", userType = "admin")
        assertTrue(admin.isAdmin)
        assertTrue(admin.canPerform("settings", "delete"))
    }
}
