package com.marina.marina.navigation

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * عقد التنقل الجانبي العلوي: كل قسم يهبط نفسه، بلا نسخ مكدسة
 * وبلا إحياء شاشة فرعية فوق قسمها، والرجوع ينتهي بالجذر
 * (اللوحة، أو أول قسم مسموح لمن لا يملكها).
 */
class TopLevelNavigationTest {

    private fun action(stack: List<String>, target: String) =
        topLevelNavAction(stack, target)

    @Test
    fun `selecting another section replaces it above dashboard`() {
        assertEquals(
            TopLevelNavAction.Navigate(Screen.Bookings.route, Screen.Dashboard.route),
            action(listOf("dashboard", "rooms"), Screen.Bookings.route)
        )
    }

    @Test
    fun `selecting dashboard pops back to the existing dashboard`() {
        assertEquals(
            TopLevelNavAction.PopTo(Screen.Dashboard.route),
            action(listOf("dashboard", "rooms"), Screen.Dashboard.route)
        )
    }

    @Test
    fun `selecting the current section is a no-op preserving its state`() {
        assertEquals(
            TopLevelNavAction.NoOp,
            action(listOf("dashboard", "rooms"), Screen.Rooms.route)
        )
        assertEquals(
            TopLevelNavAction.NoOp,
            action(listOf("dashboard"), Screen.Dashboard.route)
        )
    }

    @Test
    fun `settings sub-screen does not resurrect above settings`() {
        // إعدادات←موظفون ثم اختيار «الإعدادات»: رجوع للإعدادات
        // نفسها وإزالة الموظفين، لا نسخة ثانية ولا بقاء فوقها.
        assertEquals(
            TopLevelNavAction.PopTo(Screen.Settings.route),
            action(listOf("dashboard", "settings", "employees"), Screen.Settings.route)
        )
        // واختيار اللوحة من الموظفين يزيل الاثنين معاً.
        assertEquals(
            TopLevelNavAction.PopTo(Screen.Dashboard.route),
            action(listOf("dashboard", "settings", "employees"), Screen.Dashboard.route)
        )
        // وقسم آخر من الموظفين يهبط فوق اللوحة فقط.
        assertEquals(
            TopLevelNavAction.Navigate(Screen.Rooms.route, Screen.Dashboard.route),
            action(listOf("dashboard", "settings", "employees"), Screen.Rooms.route)
        )
    }

    @Test
    fun `search above reports returns to reports itself`() {
        assertEquals(
            TopLevelNavAction.PopTo(Screen.Reports.route),
            action(listOf("dashboard", "reports", "global_search"), Screen.Reports.route)
        )
    }

    @Test
    fun `debts above a payment does not trap bookings selection`() {
        // حجوزات←دفع حجز←ديون ثم اختيار «الحجوزات»: الحجوزات
        // نفسها، لا الديون ولا شاشة الدفع من جديد.
        assertEquals(
            TopLevelNavAction.PopTo(Screen.Bookings.route),
            action(
                listOf("dashboard", "bookings", "booking_payment/{bookingId}", "debts"),
                Screen.Bookings.route
            )
        )
    }

    @Test
    fun `user without dashboard anchors on the first allowed section`() {
        // الجذر غرف (أول مسموح): قسم جديد فوقه والرجوع إليه،
        // واختياره نفسه رجوع إليه لا popUpTo لوحة غائبة.
        assertEquals(
            TopLevelNavAction.Navigate(Screen.Debts.route, Screen.Rooms.route),
            action(listOf("rooms", "bookings"), Screen.Debts.route)
        )
        assertEquals(
            TopLevelNavAction.PopTo(Screen.Rooms.route),
            action(listOf("rooms", "bookings"), Screen.Rooms.route)
        )
    }

    @Test
    fun `duplicated current section is rebuilt as a single copy`() {
        assertEquals(
            TopLevelNavAction.Navigate(Screen.Inventory.route, Screen.Dashboard.route),
            action(
                listOf("dashboard", "inventory", "settings", "inventory"),
                Screen.Inventory.route
            )
        )
        assertEquals(
            TopLevelNavAction.Navigate(Screen.Dashboard.route, null, clearStack = true),
            action(listOf("dashboard", "rooms", "dashboard"), Screen.Dashboard.route)
        )
    }

    @Test
    fun `empty stack navigates without an anchor`() {
        assertEquals(
            TopLevelNavAction.Navigate(Screen.Rooms.route, null),
            action(emptyList(), Screen.Rooms.route)
        )
    }
}
