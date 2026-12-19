package com.marina.marina.data.auth

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * LocalAdminAuth tests — the login screen's built-in administrator rule.
 *
 * Contract: the fixed local `admin` account (username trimmed, password
 * exact, verified against its PBKDF2 hash) unlocks the app locally with
 * no network round-trip; anything else falls through to the app_users /
 * remote Worker login flow. The real password never appears in tests:
 * the matching rule is exercised through the stored-hash seam with a
 * test-only credential, and the shipped hash is only checked to reject
 * the retired default password.
 */
class LocalAdminAuthTest {

    // PBKDF2 hash of a test-only password (not the shipped credential).
    private val testHash = "pbkdf2_sha256\$100000\$bWFyaW5hLXRlc3Qtc2FsdA==\$H4pW1rhJErZgkC5wCcFkrVRBcAH8R+i9hd+RpY7UQvI="
    private val testPassword = "test-only-local-password"

    @Test
    fun `built-in admin matches its password`() {
        assertTrue(LocalAdminAuth.matches("admin", testPassword, testHash))
    }

    @Test
    fun `username is trimmed before matching`() {
        assertTrue(LocalAdminAuth.matches("  admin  ", testPassword, testHash))
    }

    @Test
    fun `wrong password does not match`() {
        assertFalse(LocalAdminAuth.matches("admin", testPassword.uppercase(), testHash))
        assertFalse(LocalAdminAuth.matches("admin", "$testPassword ", testHash))
        assertFalse(LocalAdminAuth.matches("admin", "1234", testHash))
        assertFalse(LocalAdminAuth.matches("admin", "", testHash))
    }

    @Test
    fun `other usernames do not match`() {
        // username is case-sensitive
        assertFalse(LocalAdminAuth.matches("Admin", testPassword, testHash))
        assertFalse(LocalAdminAuth.matches("manager", testPassword, testHash))
        assertFalse(LocalAdminAuth.matches("", testPassword, testHash))
    }

    @Test
    fun `retired default password is rejected by shipped hash`() {
        assertFalse(LocalAdminAuth.matches("admin", "admin"))
    }

    @Test
    fun `local admin token is recognized`() {
        assertTrue(LocalAdminAuth.isLocalAdminToken(LocalAdminAuth.LOCAL_ADMIN_TOKEN))
        assertFalse(LocalAdminAuth.isLocalAdminToken(null))
        assertFalse(LocalAdminAuth.isLocalAdminToken(""))
        assertFalse(LocalAdminAuth.isLocalAdminToken("eyJhbGciOiJIUzI1NiJ9.worker.jwt"))
    }

    @Test
    fun `documented credential is a stable hash not plain text`() {
        assertEquals("admin", LocalAdminAuth.ADMIN_USERNAME)
        assertTrue(PasswordHasher.isHashed(LocalAdminAuth.ADMIN_PASSWORD_HASH))
        assertTrue(
            LocalAdminAuth.ADMIN_PASSWORD_HASH.startsWith("pbkdf2_sha256\$100000\$")
        )
    }
}
