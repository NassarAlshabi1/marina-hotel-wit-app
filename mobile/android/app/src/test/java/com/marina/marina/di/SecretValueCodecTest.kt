package com.marina.marina.di

import javax.crypto.KeyGenerator
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * تشفير قيم الأسرار AES-GCM (بند أمن 5) بمفتاح برمجي: رحلة
 * ذهاب/عودة، IV عشوائي، مفتاح آخر/فساد = غياب لا نص مشفر.
 * Robolectric لأجل android.util.Base64 فقط.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class SecretValueCodecTest {

    private fun key() = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()

    @Test
    fun roundTripPreservesSecret() {
        val key = key()
        val encoded = SecretValueCodec.encrypt(key, "synthetic-token-قيمة")
        assertTrue(SecretValueCodec.isEncrypted(encoded))
        assertFalse(encoded.contains("synthetic-token"))
        assertEquals("synthetic-token-قيمة", SecretValueCodec.decrypt(key, encoded))
    }

    @Test
    fun randomIvMakesCiphertextsDiffer() {
        val key = key()
        assertNotEquals(
            SecretValueCodec.encrypt(key, "same"),
            SecretValueCodec.encrypt(key, "same")
        )
    }

    @Test
    fun wrongKeyOrTamperingYieldsNullNotCiphertext() {
        val encoded = SecretValueCodec.encrypt(key(), "secret")
        assertNull(SecretValueCodec.decrypt(key(), encoded))
        val tampered = encoded.dropLast(4) + "AAAA"
        assertNull(SecretValueCodec.decrypt(key(), tampered))
        assertNull(SecretValueCodec.decrypt(key(), "plain-legacy-value"))
        assertNull(SecretValueCodec.decrypt(key(), SecretValueCodec.PREFIX + "!!!"))
    }

    /**
     * انحدار إغلاق 1.0.0.207 عند الفتح: مفتاح AndroidKeystore
     * باشتراط التشفير العشوائي يرفض IV المستدعي، فالتشفير يجب أن
     * يترك توليد IV للـCipher ويخزّن IV المولّد (12 بايت) في
     * الصيغة نفسها، وفشل التشفير يعود null لا استثناءً يقتل الإقلاع.
     * المفتاح البرمجي هنا لا يحاكي رفض Keystore نفسه؛ يثبّت الصيغة
     * ومسار عدم الرمي، والتحقق الحاسم على جهاز بمفتاح Keystore.
     */
    @Test
    fun encryptStoresCipherGeneratedIvAndFailureYieldsNull() {
        val key = key()
        val encoded = SecretValueCodec.encrypt(key, "legacy-token")
        val raw = android.util.Base64.decode(
            encoded.removePrefix(SecretValueCodec.PREFIX),
            android.util.Base64.NO_WRAP
        )
        assertTrue(raw.size > 12)
        assertEquals("legacy-token", SecretValueCodec.decrypt(key, encoded))

        val incompatibleKey = javax.crypto.spec.SecretKeySpec(ByteArray(8), "DES")
        assertNull(SecretValueCodec.encryptOrNull(incompatibleKey, "legacy-token"))
        assertEquals(
            "legacy-token",
            SecretValueCodec.decrypt(
                key,
                SecretValueCodec.encryptOrNull(key, "legacy-token")!!
            )
        )
    }

    @Test
    fun secretKeySetCoversKnownSecretPreferences() {
        val expected = setOf(
            "auth_token", "current_user_json", "session_issued_at_ms",
            "fcm_token", "cf_password_override_secure",
            "cf_d1_api_token", "telegram_bot_token", "telegram_chat_id"
        )
        assertEquals(expected, EncryptedSharedPreferencesManager.SECRET_KEYS)
    }
}
