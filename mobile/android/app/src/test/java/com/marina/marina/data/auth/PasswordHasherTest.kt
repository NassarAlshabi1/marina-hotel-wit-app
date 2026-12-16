package com.marina.marina.data.auth

import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * توافق PBKDF2 مع `password_hasher.dart`: نفس الصيغة
 * `pbkdf2_sha256$100000$salt_b64$hash_b64` (salt 16، hash 32،
 * كلمة المرور بايتات UTF-8) فتتحقق حسابات Dart هنا والعكس.
 * متجهات التوافق محسوبة مستقلاً (PBKDF2-HMAC-SHA256 قياسي).
 */
class PasswordHasherTest {

    @Test
    fun `hash format matches Dart`() {
        val stored = PasswordHasher.hash("1234")
        val parts = stored.split('$')
        assertEquals(4, parts.size)
        assertEquals("pbkdf2_sha256", parts[0])
        assertEquals("100000", parts[1])
        assertEquals(16, Base64.getDecoder().decode(parts[2]).size)
        assertEquals(32, Base64.getDecoder().decode(parts[3]).size)
        assertTrue(PasswordHasher.isHashed(stored))
    }

    @Test
    fun `verify roundtrip and wrong password`() {
        val stored = PasswordHasher.hash("marina2026")
        assertTrue(PasswordHasher.verify("marina2026", stored))
        assertFalse(PasswordHasher.verify("marina2027", stored))
        assertFalse(PasswordHasher.verify("", stored))
        assertFalse(PasswordHasher.verify("marina2026", ""))
        assertFalse(PasswordHasher.verify("marina2026", null))
    }

    @Test
    fun `salts are random per hash`() {
        assertTrue(PasswordHasher.hash("1234") != PasswordHasher.hash("1234"))
    }

    @Test
    fun `cross-platform vector ascii`() {
        // salt = البايتات 0..15 — نفس ما ينتجه Dart/pointycastle.
        val stored = "pbkdf2_sha256\$100000\$AAECAwQFBgcICQoLDA0ODw==\$" +
            "hp5sg1DFvrCsw5n7qsO2DSIEM4lrJqZHc00NjxWG4fo="
        assertTrue(PasswordHasher.verify("1234", stored))
        assertFalse(PasswordHasher.verify("12345", stored))
        assertEquals(
            stored,
            PasswordHasher.hashWithSalt("1234", ByteArray(16) { it.toByte() }, 100_000)
        )
    }

    @Test
    fun `cross-platform vector arabic password utf8`() {
        val stored = "pbkdf2_sha256\$100000\$AAECAwQFBgcICQoLDA0ODw==\$" +
            "/DsHHba4MCP3yrBC2UsWrbOYD62w3wkOY6jVjbdJpyY="
        assertTrue(PasswordHasher.verify("كلمةسر123", stored))
        assertFalse(PasswordHasher.verify("كلمةسر124", stored))
    }

    @Test
    fun `legacy plaintext verifies but is not hashed`() {
        assertTrue(PasswordHasher.verify("old-pass", "old-pass"))
        assertFalse(PasswordHasher.verify("old-pass", "other"))
        assertFalse(PasswordHasher.isHashed("old-pass"))
        assertFalse(PasswordHasher.isHashed(null))
    }

    @Test
    fun `malformed stored values never verify`() {
        assertFalse(PasswordHasher.verify("1234", "pbkdf2_sha256\$abc\$!!\$??"))
        assertFalse(PasswordHasher.verify("1234", "pbkdf2_sha256\$100000\$onlythree"))
        assertFalse(PasswordHasher.verify("1234", "pbkdf2_sha256\$0\$AAECAwQFBgcICQoLDA0ODw==\$hp5sg1DFvrCsw5n7qsO2DSIEM4lrJqZHc00NjxWG4fo="))
        assertFalse(PasswordHasher.verify("1234", "pbkdf2_sha256\$-5\$AAECAwQFBgcICQoLDA0ODw==\$hp5sg1DFvrCsw5n7qsO2DSIEM4lrJqZHc00NjxWG4fo="))
    }

    @Test
    fun `local session tokens are recognized as local not worker jwt`() {
        val token = LocalSessionToken.forAppUser("uuid-1")
        assertTrue(LocalSessionToken.isLocal(token))
        assertTrue(LocalSessionToken.isAppUserToken(token))
        assertTrue(LocalSessionToken.isLocal(LocalAdminAuth.LOCAL_ADMIN_TOKEN))
        assertFalse(LocalSessionToken.isLocal("eyJhbGciOiJIUzI1NiJ9.worker.jwt"))
        assertFalse(LocalSessionToken.isLocal(null))
        assertFalse(LocalSessionToken.isLocal(""))
        assertFalse(LocalSessionToken.isAppUserToken("local:app-user:"))
    }
}
