package com.marina.marina.presentation.dashboard

import com.marina.marina.navigation.Screen
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

class DashboardTodayPaymentsNavigationTest {
    @Test
    fun todayPaymentsCardOpensCashAndFinance() {
        assertEquals(Screen.Finance.route, DashboardTodayPaymentsRoute)
        assertEquals("finance", DashboardTodayPaymentsRoute)
        assertNotEquals(Screen.Payments.route, DashboardTodayPaymentsRoute)
    }
}
