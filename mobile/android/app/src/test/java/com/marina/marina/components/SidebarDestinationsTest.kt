package com.marina.marina.components

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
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
    fun `employees never in sidebar for anyone`() {
        fun routesFor(user: AuthUser?) =
            visibleSidebarDestinations(user).map { it.route }
        // حتى من يملك employees دون settings: لا مدخل جانبي —
        // الشاشة من الإعدادات فقط بأمر المالك 2026-12-21.
        val employeesOnly = AuthUser(
            username = "hr", userType = "employee",
            permissions = listOf("employees.view")
        )
        assertTrue(Screen.Employees.route !in routesFor(employeesOnly))
        val both = employeesOnly.copy(
            permissions = listOf("employees", "settings.view")
        )
        assertTrue(Screen.Employees.route !in routesFor(both))
        assertTrue(Screen.Settings.route in routesFor(both))
        val admin = AuthUser(username = "a", userType = "admin")
        assertTrue(Screen.Employees.route !in routesFor(admin))
        assertTrue(Screen.Employees.route !in routesFor(null))
    }

    @Test
    fun `initial route is dashboard only for those who may open it`() {
        val admin = AuthUser(username = "a", userType = "admin")
        assertEquals(Screen.Dashboard.route, initialRouteFor(admin))
        val withDashboard = AuthUser(
            username = "d", userType = "employee",
            permissions = listOf("dashboard.view", "rooms.view")
        )
        assertEquals(Screen.Dashboard.route, initialRouteFor(withDashboard))
        // بلا صلاحية لوحة: أول قسم مسموح جذراً، لا لوحة محجوبة.
        val roomsOnly = AuthUser(
            username = "e", userType = "employee",
            permissions = listOf("payments.view", "rooms.view")
        )
        assertEquals(Screen.Rooms.route, initialRouteFor(roomsOnly))
        // بلا أي قسم/جلسة: اللوحة المحجوبة (فيها تسجيل الخروج).
        val none = AuthUser(username = "n", userType = "employee")
        assertEquals(Screen.Dashboard.route, initialRouteFor(none))
        assertEquals(Screen.Dashboard.route, initialRouteFor(null))
    }

    @Test
    fun `denied back never targets the current screen or login`() {
        val settingsOnly = AuthUser(
            username = "s", userType = "employee",
            permissions = listOf("settings.view")
        )
        // أول مرئي هو القائمة السوداء؛ من عليها ينتقل لغيرها.
        assertEquals(
            Screen.AIChat.route,
            deniedBackTarget(settingsOnly, Screen.Blacklist.route)
        )
        assertEquals(
            Screen.Blacklist.route,
            deniedBackTarget(settingsOnly, Screen.Dashboard.route)
        )
        // قسم وحيد مسموح وهو الحالي: لا وجهة (بقاء، لا حلقة).
        val roomsOnly = AuthUser(
            username = "e", userType = "employee",
            permissions = listOf("rooms.view")
        )
        assertNull(deniedBackTarget(roomsOnly, Screen.Rooms.route))
        assertNull(deniedBackTarget(null, Screen.Dashboard.route))
    }

    @Test
    fun `sub-screens highlight their sidebar parent`() {
        listOf(
            Screen.Employees, Screen.Guests,
            Screen.SettingsUsers, Screen.Maintenance
        ).forEach { screen ->
            assertEquals(
                screen.route,
                Screen.Settings.route,
                sidebarHighlightRoute(screen.route)
            )
        }
        assertEquals(
            Screen.Reports.route,
            sidebarHighlightRoute(Screen.GlobalSearch.route)
        )
        // الوجهات الجانبية تبرز ذاتها، والفرعية بلا هيكل لا تبرز شيئاً.
        SidebarDestinations.forEach { destination ->
            assertEquals(destination.route, sidebarHighlightRoute(destination.route))
        }
        assertEquals(
            Screen.BookingPayment.route,
            sidebarHighlightRoute(Screen.BookingPayment.route)
        )
        assertNull(sidebarHighlightRoute(null))
    }
}
