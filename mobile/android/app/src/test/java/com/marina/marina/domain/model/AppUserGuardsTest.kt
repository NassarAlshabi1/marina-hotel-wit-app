package com.marina.marina.domain.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * قواعد حماية حسابات app_users: محجوز/مكرر بلا حساسية حالة (تحسين عن
 * Dart)، كلمة مرور ≥4 + تأكيد، لا حذف/تعطيل/تخفيض آخر مدير نشط أو
 * الحساب الحالي، ولا إفراغ صلاحيات مدير.
 */
class AppUserGuardsTest {

    private fun account(
        username: String,
        userType: String = "employee",
        permissions: Set<String> = setOf("dashboard"),
        active: Boolean = true
    ) = AppUserAccount(
        localUuid = "uuid-$username",
        username = username,
        fullName = username,
        userType = userType,
        permissions = permissions,
        active = active
    )

    private fun expectBlocked(messagePart: String, block: () -> Unit) {
        try {
            block()
            fail("كان يجب أن يُمنع: $messagePart")
        } catch (e: AppUserException) {
            assertTrue(
                "رسالة «${e.message}» لا تحتوي «$messagePart»",
                e.message?.contains(messagePart) == true
            )
        }
    }

    @Test
    fun `reserved username rejected case-insensitively`() {
        listOf("admin", "Admin", "ADMIN", " admin ").forEach { name ->
            expectBlocked("محجوز") {
                AppUserGuards.validateCreate(
                    "مدير", name, "1234", "1234", "employee", setOf("dashboard"), emptyList()
                )
            }
        }
    }

    @Test
    fun `duplicate username rejected case-insensitively`() {
        val existing = listOf(account("Sami"))
        listOf("sami", "SAMI", " Sami ").forEach { name ->
            expectBlocked("موجود مسبقاً") {
                AppUserGuards.validateCreate(
                    "سامي", name, "1234", "1234", "employee", setOf("dashboard"), existing
                )
            }
        }
    }

    @Test
    fun `create validation mirrors Dart`() {
        expectBlocked("الاسم مطلوب") {
            AppUserGuards.validateCreate(" ", "sami", "1234", "1234", "employee", setOf("dashboard"), emptyList())
        }
        expectBlocked("اسم المستخدم مطلوب") {
            AppUserGuards.validateCreate("سامي", " ", "1234", "1234", "employee", setOf("dashboard"), emptyList())
        }
        expectBlocked("4 أرقام") {
            AppUserGuards.validateCreate("سامي", "sami", "123", "123", "employee", setOf("dashboard"), emptyList())
        }
        expectBlocked("غير متطابقتين") {
            AppUserGuards.validateCreate("سامي", "sami", "1234", "1235", "employee", setOf("dashboard"), emptyList())
        }
        expectBlocked("صلاحية واحدة على الأقل") {
            AppUserGuards.validateCreate("سامي", "sami", "1234", "1234", "employee", emptySet(), emptyList())
        }
        // إنشاء سليم لا يرمي.
        AppUserGuards.validateCreate(
            "سامي", "sami", "1234", "1234", "employee", setOf("dashboard"), emptyList()
        )
    }

    @Test
    fun `last active admin cannot be deleted deactivated or demoted`() {
        val boss = account("boss", userType = "admin", permissions = setOf("dashboard"))
        val sami = account("sami")
        val accounts = listOf(boss, sami)
        assertEquals(1, AppUserGuards.activeAdminCount(accounts))

        expectBlocked("آخر مدير نشط") { AppUserGuards.validateDelete(boss, accounts, "admin") }
        expectBlocked("آخر مدير نشط") {
            AppUserGuards.validateSetActive(boss, false, accounts, "admin")
        }
        expectBlocked("آخر مدير نشط") {
            AppUserGuards.validateUpdate(
                boss, "boss", "employee", setOf("dashboard"), "", "", accounts, "admin"
            )
        }
        // بوجود مدير نشط ثانٍ يسمح الحذف/التعطيل/التخفيض.
        val boss2 = account("boss2", permissions = setOf("all"))
        val two = listOf(boss, boss2, sami)
        AppUserGuards.validateDelete(boss, two, "admin")
        AppUserGuards.validateSetActive(boss, false, two, "admin")
        AppUserGuards.validateUpdate(
            boss, "boss", "employee", setOf("dashboard"), "", "", two, "admin"
        )
        // مدير معطّل لا يُحتسب نشطاً.
        val inactiveBoss = boss2.copy(active = false)
        assertEquals(1, AppUserGuards.activeAdminCount(listOf(boss, inactiveBoss)))
    }

    @Test
    fun `current account cannot be deleted deactivated or demoted`() {
        val boss = account("boss", userType = "admin", permissions = setOf("dashboard"))
        val boss2 = account("boss2", userType = "admin", permissions = setOf("dashboard"))
        val accounts = listOf(boss, boss2)
        expectBlocked("المستخدم حالياً") { AppUserGuards.validateDelete(boss, accounts, "Boss") }
        expectBlocked("المستخدم حالياً") {
            AppUserGuards.validateSetActive(boss, false, accounts, "boss")
        }
        expectBlocked("المستخدم حالياً") {
            AppUserGuards.validateUpdate(
                boss, "boss", "manager", setOf("dashboard"), "", "", accounts, "boss"
            )
        }
        // تعديل الاسم/كلمة المرور للحساب الحالي مسموح.
        AppUserGuards.validateUpdate(
            boss, "المدير", "admin", setOf("dashboard"), "5678", "5678", accounts, "boss"
        )
        // تفعيل الحساب الحالي مسموح دائماً.
        AppUserGuards.validateSetActive(boss, true, accounts, "boss")
    }

    @Test
    fun `admin permissions cannot be emptied but employee can`() {
        val boss = account("boss", permissions = setOf("all"))
        val boss2 = account("boss2", userType = "admin", permissions = setOf("dashboard"))
        val sami = account("sami")
        val accounts = listOf(boss, boss2, sami)

        // إفراغ مدير عبر المصفوفة الحية ممنوع.
        expectBlocked("مدير") {
            AppUserGuards.validatePermissionsSave(boss2, emptySet(), accounts, "admin")
        }
        // إزالة all من مدير بـall = تخفيض؛ يمنع لآخر مدير/الحالي فقط.
        AppUserGuards.validatePermissionsSave(boss, setOf("dashboard"), accounts, "admin")
        expectBlocked("المستخدم حالياً") {
            AppUserGuards.validatePermissionsSave(boss, setOf("dashboard"), accounts, "boss")
        }
        // إزالة جميع صلاحيات موظف مسموحة (زر Dart).
        AppUserGuards.validatePermissionsSave(sami, emptySet(), accounts, "admin")
    }

    @Test
    fun `fixed account is untouchable`() {
        val fixed = AppUserAccount.fixedAdmin()
        val accounts = listOf(account("sami"))
        expectBlocked("الثابت") { AppUserGuards.validateDelete(fixed, accounts, "admin") }
        expectBlocked("الثابت") { AppUserGuards.validateSetActive(fixed, false, accounts, "admin") }
        expectBlocked("الثابت") {
            AppUserGuards.validateUpdate(
                fixed, "x", "admin", setOf("all"), "", "", accounts, "admin"
            )
        }
        expectBlocked("الثابت") {
            AppUserGuards.validatePermissionsSave(fixed, emptySet(), accounts, "admin")
        }
    }
}
