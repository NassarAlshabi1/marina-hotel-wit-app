package com.marina.marina.presentation.dashboard

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.LocalDate

class DomainRenewalReminderTest {
    private fun daysBefore(days: Long): LocalDate =
        DomainRenewalReminder.EXPIRY.minusDays(days)

    @Test
    fun `hidden when more than 120 days remain`() {
        val state = DomainRenewalReminder.stateOn(daysBefore(121))
        assertEquals(DomainRenewalReminder.Level.NONE, state.level)
        assertFalse(state.visible)
    }

    @Test
    fun `levels escalate as expiry approaches`() {
        assertEquals(
            DomainRenewalReminder.Level.INFO,
            DomainRenewalReminder.stateOn(daysBefore(120)).level
        )
        assertEquals(
            DomainRenewalReminder.Level.WARNING,
            DomainRenewalReminder.stateOn(daysBefore(90)).level
        )
        assertEquals(
            DomainRenewalReminder.Level.URGENT,
            DomainRenewalReminder.stateOn(daysBefore(30)).level
        )
        assertEquals(
            DomainRenewalReminder.Level.CRITICAL,
            DomainRenewalReminder.stateOn(daysBefore(7)).level
        )
        assertEquals(
            DomainRenewalReminder.Level.CRITICAL,
            DomainRenewalReminder.stateOn(DomainRenewalReminder.EXPIRY).level
        )
        assertEquals(
            DomainRenewalReminder.Level.EXPIRED,
            DomainRenewalReminder.stateOn(DomainRenewalReminder.EXPIRY.plusDays(1)).level
        )
    }

    @Test
    fun `message names domain expiry and english numerals`() {
        val state = DomainRenewalReminder.stateOn(daysBefore(30))
        assertTrue(state.visible)
        assertEquals(30L, state.daysLeft)
        assertTrue(state.message.contains("adenmarina.dpdns.org"))
        assertTrue(state.message.contains("2027-09-28"))
        assertTrue(state.message.contains("30"))
    }
}
