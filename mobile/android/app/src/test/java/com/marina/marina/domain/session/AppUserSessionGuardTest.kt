package com.marina.marina.domain.session

import com.marina.marina.domain.model.AppUserAccount
import com.marina.marina.domain.model.AuthUser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AppUserSessionGuardTest {

    private val session = AuthUser(
        username = "reception",
        fullName = "استقبال",
        userType = "employee",
        cloudUserId = "uuid-1",
        permissions = listOf("bookings.view"),
        credentialsVersion = 3
    )

    private fun account(
        active: Boolean = true,
        version: Int = 3,
        permissions: Set<String> = setOf("bookings.view", "payments.create")
    ) = AppUserAccount(
        localUuid = "uuid-1",
        username = "reception",
        fullName = "استقبال",
        userType = "employee",
        permissions = permissions,
        active = active,
        credentialsVersion = version
    )

    @Test
    fun `active account keeps session with live permissions`() {
        val decision = AppUserSessionGuard.evaluate(session, account())
        assertTrue(decision is AppUserSessionGuard.Decision.Keep)
        assertEquals(
            setOf("bookings.view", "payments.create"),
            (decision as AppUserSessionGuard.Decision.Keep).user.permissions.toSet()
        )
    }

    @Test
    fun `disabled deleted or credential change cuts session`() {
        assertEquals(
            AppUserSessionGuard.Decision.Cut,
            AppUserSessionGuard.evaluate(session, account(active = false))
        )
        assertEquals(
            AppUserSessionGuard.Decision.Cut,
            AppUserSessionGuard.evaluate(session, null)
        )
        assertEquals(
            AppUserSessionGuard.Decision.Cut,
            AppUserSessionGuard.evaluate(session, account(version = 4))
        )
    }

    @Test
    fun `built in admin session is untouched`() {
        val admin = AuthUser(username = "admin", userType = "admin", permissions = listOf("all"))
        assertEquals(
            AppUserSessionGuard.Decision.Keep(admin),
            AppUserSessionGuard.evaluate(admin, null)
        )
    }
}
