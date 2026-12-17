package com.marina.marina.components

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.navigation.Screen

/**
 * SidebarDestinations contract — the side navigation must keep pointing at
 * real, unique top-level routes, otherwise the drawer would navigate to a
 * dead route and the screen would go blank (a regression class we want CI
 * to catch before any device sees it).
 */
class SidebarDestinationsTest {

    @Test
    fun `every sidebar route is a real Screen route`() {
        val knownRoutes = setOf(
            Screen.Dashboard.route, Screen.Rooms.route, Screen.Bookings.route,
            Screen.Payments.route, Screen.Debts.route,
            Screen.Expenses.route, Screen.Inventory.route, Screen.Finance.route,
            Screen.Reports.route, Screen.Notes.route, Screen.Blacklist.route,
            Screen.Information.route, Screen.AIChat.route, Screen.Settings.route
        )
        SidebarDestinations.forEach { destination ->
            assertTrue(
                "unknown route: ${destination.route}",
                destination.route in knownRoutes
            )
        }
    }

    @Test
    fun `routes are unique — no double entries`() {
        assertEquals(
            SidebarDestinations.size,
            SidebarDestinations.map { it.route }.toSet().size
        )
    }

    @Test
    fun `labels are unique and non-blank`() {
        SidebarDestinations.forEach { destination ->
            assertTrue("blank label for ${destination.route}", destination.label.isNotBlank())
        }
        assertEquals(
            SidebarDestinations.size,
            SidebarDestinations.map { it.label }.toSet().size
        )
    }

    @Test
    fun `all fourteen top-level modules are reachable from the sidebar`() {
        assertEquals(14, SidebarDestinations.size)
        val routes = SidebarDestinations.map { it.route }.toSet()
        // The complete set of top-level modules (detail/argument routes
        // excluded — they are only reachable from within a module).
        // الموظفون ليسوا في الشريط الجانبي — تُفتح شاشتهم من الإعدادات
        // (بطاقة «إدارة الموظفين» في قسم إدارة البيانات، نظير Dart).
        listOf(
            Screen.Dashboard, Screen.Rooms, Screen.Bookings, Screen.Payments,
            Screen.Debts, Screen.Expenses, Screen.Inventory,
            Screen.Finance, Screen.Reports, Screen.Notes, Screen.Blacklist,
            Screen.Information, Screen.AIChat, Screen.Settings
        ).forEach { screen ->
            assertTrue("sidebar is missing ${screen.route}", screen.route in routes)
        }
    }

    @Test
    fun `settings entry hidden without settings permission`() {
        fun routesFor(user: AuthUser?) =
            visibleSidebarDestinations(user).map { it.route }
        val employee = AuthUser(username = "e", userType = "employee",
            permissions = listOf("rooms", "payments"))
        assertTrue(Screen.Settings.route !in routesFor(employee))
        // كل مدخل بوحدة صلاحياته كما Dart: rooms+payments فقط يظهران.
        assertEquals(
            setOf(Screen.Rooms.route, Screen.Payments.route),
            routesFor(employee).toSet()
        )
        // غياب الجلسة يُخفي كل المداخل المقيّدة.
        assertTrue(routesFor(null).isEmpty())
        // صلاحية settings أو المدير/all تُظهره.
        val withSettings = employee.copy(permissions = employee.permissions + "settings.view")
        assertTrue(Screen.Settings.route in routesFor(withSettings))
        val admin = AuthUser(username = "a", userType = "admin")
        assertEquals(SidebarDestinations.size, routesFor(admin).size)
        val all = employee.copy(permissions = listOf("all"))
        assertEquals(SidebarDestinations.size, routesFor(all).size)
    }

    @Test
    fun `employees screen lives in settings, not the sidebar`() {
        // مسار الموظفين يبقى مسجلاً وقابلاً للوصول (الإعدادات → إدارة الموظفين)
        // لكنه لا يعود وجهة في القائمة الجانبية الثابتة.
        assertEquals("employees", Screen.Employees.route)
        assertTrue(Screen.Employees.route !in SidebarDestinations.map { it.route })
    }

    @Test
    fun `employees entry only for employees without settings`() {
        fun routesFor(user: AuthUser?) =
            visibleSidebarDestinations(user).map { it.route }

        // يملك employees دون settings: مدخل جانبي واحد، بعد المصروفات.
        val employeesOnly = AuthUser(
            username = "hr", userType = "employee",
            permissions = listOf("employees.view")
        )
        val routes = routesFor(employeesOnly)
        assertEquals(1, routes.count { it == Screen.Employees.route })
        // بلا وحدة expenses لا مدخل مصروفات أصلاً؛ الموظفون وحدهم.
        assertEquals(listOf(Screen.Employees.route), routes)
        assertTrue(Screen.Settings.route !in routes)
        // مفتاح السلفة وحده دخول employees أيضاً.
        val withdrawOnly = employeesOnly.copy(
            permissions = listOf("employees.withdraw")
        )
        assertTrue(Screen.Employees.route in routesFor(withdrawOnly))

        // يملك الاثنين أو settings فقط: من بطاقة الإعدادات كما كان.
        val both = employeesOnly.copy(
            permissions = listOf("employees", "settings.view")
        )
        assertTrue(Screen.Employees.route !in routesFor(both))
        assertTrue(Screen.Settings.route in routesFor(both))
        val settingsOnly = employeesOnly.copy(permissions = listOf("settings"))
        assertTrue(Screen.Employees.route !in routesFor(settingsOnly))

        // المدير/all: بلا مدخل مشروط (الإعدادات تكفي) ولا تكرار.
        val admin = AuthUser(username = "a", userType = "admin")
        assertTrue(Screen.Employees.route !in routesFor(admin))
        val all = employeesOnly.copy(permissions = listOf("all"))
        assertTrue(Screen.Employees.route !in routesFor(all))

        // لا employees ولا settings، وغياب الجلسة: لا مدخل.
        val neither = employeesOnly.copy(permissions = listOf("rooms", "payments"))
        assertTrue(Screen.Employees.route !in routesFor(neither))
        assertTrue(Screen.Employees.route !in routesFor(null))
    }
}
