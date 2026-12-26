package com.marina.marina.domain.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** كتالوج الصلاحيات نظير `permission_catalog.dart`: 13 وحدة × 4 عمليات
 *  + عمليات خاصة (إلغاء دفعة/خصم، سداد دين، سلفة/سحب، إنجاز ملاحظة،
 *  تسجيل مغادرة). */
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
        assertEquals(13 + 13 * 4 + 6, PermissionCatalog.editorKeys.size)
        // «تحديد كل الصلاحيات» = مفاتيح المحرر كلها بلا تكرار وبلا
        // مفتاح all الضمني الذي يجعل الحساب مديرًا فعليًا.
        assertEquals(
            PermissionCatalog.editorKeys.size,
            PermissionCatalog.editorKeys.toSet().size
        )
        assertTrue("all" !in PermissionCatalog.editorKeys)
        assertTrue(
            PermissionCatalog.editorKeys.containsAll(
                listOf(
                    "payments.void", "payments.discount", "debts.settle",
                    "employees.withdraw", "notes.complete", "bookings.checkout"
                )
            )
        )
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
        // العمليات الخاصة الجديدة بعد الأربع الأساسية في وحداتها.
        assertEquals(
            listOf("debts.view", "debts.create", "debts.update", "debts.delete", "debts.settle"),
            PermissionCatalog.keysForModule("debts")
        )
        assertEquals(
            listOf(
                "employees.view", "employees.create", "employees.update",
                "employees.delete", "employees.withdraw"
            ),
            PermissionCatalog.keysForModule("employees")
        )
        assertEquals(
            listOf("notes.view", "notes.create", "notes.update", "notes.delete", "notes.complete"),
            PermissionCatalog.keysForModule("notes")
        )
        assertEquals(
            listOf(
                "bookings.view", "bookings.create", "bookings.update",
                "bookings.delete", "bookings.checkout"
            ),
            PermissionCatalog.keysForModule("bookings")
        )
        assertEquals("debts.settle", PermissionCatalog.DEBTS_SETTLE)
        assertEquals("employees.withdraw", PermissionCatalog.EMPLOYEES_WITHDRAW)
        assertEquals("notes.complete", PermissionCatalog.NOTES_COMPLETE)
        assertEquals("bookings.checkout", PermissionCatalog.BOOKINGS_CHECKOUT)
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
        assertEquals("سداد دين", PermissionCatalog.labelFor("debts.settle"))
        assertEquals("سلفة / سحب", PermissionCatalog.labelFor("employees.withdraw"))
        assertEquals("إنجاز ملاحظة", PermissionCatalog.labelFor("notes.complete"))
        assertEquals("تسجيل مغادرة", PermissionCatalog.labelFor("bookings.checkout"))
        assertEquals("سداد دين", PermissionCatalog.actionLabel("settle"))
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
        // أربع الديون الأساسية بلا «سداد دين» ليست «الكل»، والسداد وحده يظهر.
        assertEquals(
            "عرض، إضافة، تعديل، حذف",
            PermissionCatalog.moduleSummary(
                "debts",
                setOf("debts.view", "debts.create", "debts.update", "debts.delete")
            )
        )
        assertEquals(
            "سداد دين",
            PermissionCatalog.moduleSummary("debts", setOf("debts.settle"))
        )
        assertEquals(
            "الكل",
            PermissionCatalog.moduleSummary(
                "employees", PermissionCatalog.keysForModule("employees").toSet()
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
        assertEquals(
            setOf(
                "bookings.checkout", "debts.settle",
                "employees.withdraw", "notes.complete"
            ),
            PermissionCatalog.sanitize(
                listOf(
                    "notes.complete", "employees.withdraw", "debts.settle",
                    "bookings.checkout", "rooms.settle", "debts.withdraw"
                )
            )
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

    @Test
    fun `granting a permission the grantor does not own is forbidden without change`() {
        val grantor = AuthUser(
            username = "sup", userType = "supervisor",
            permissions = listOf("rooms.view")
        )
        val existing = setOf("rooms.view")
        // منح مفتاح لا يملكه المانح: forbidden والمجموعة الأصلية كما هي.
        try {
            PermissionGrantGuard.requireCanGrant(
                grantor, existing, existing + "payments.discount"
            )
            fail("expected forbidden")
        } catch (e: IllegalArgumentException) {
            assertTrue(e.message!!.startsWith("forbidden"))
        }
        assertEquals(setOf("rooms.view"), existing)
        // الإبقاء على قائم والإزالة لا يحتاجان ملكية، والمدير يمنح الكل.
        PermissionGrantGuard.requireCanGrant(grantor, existing, existing)
        PermissionGrantGuard.requireCanGrant(grantor, existing, emptySet())
        PermissionGrantGuard.requireCanGrant(
            AuthUser(username = "boss", userType = "admin"),
            emptySet(), setOf("payments.discount", "settings.delete")
        )
    }

    @Test
    fun `orphan permission deleted from catalog is detected before publish`() {
        // مفتاح باقٍ في دور بعد حذفه من الكود: يُكشف لا يُسقط صامتًا.
        val rolePermissions = setOf("rooms.view", "legacy.module", "payments.refund")
        assertEquals(
            setOf("legacy.module", "payments.refund"),
            PermissionGrantGuard.orphanKeys(rolePermissions)
        )
        try {
            PermissionGrantGuard.requireNoOrphans(rolePermissions)
            fail("expected orphan failure")
        } catch (e: IllegalArgumentException) {
            assertTrue(e.message!!.contains("legacy.module"))
        }
        // مفاتيح الكتالوج الحالية وall ليست يتيمة.
        PermissionGrantGuard.requireNoOrphans(PermissionCatalog.editorKeys + "all")
    }
}
