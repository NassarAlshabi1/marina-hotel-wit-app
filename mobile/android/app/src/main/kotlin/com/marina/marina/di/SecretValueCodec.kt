package com.marina.marina.di

import android.util.Base64
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * تشفير قيم الأسرار في SharedPreferences بمفتاح AES-256 من
 * AndroidKeystore (مراجعة 2026-12-18 أمن 5): الاسم كان
 * EncryptedSharedPreferencesManager والقيم نصية صريحة — JWT
 * وجلسة وكلمة خدمة المزامنة وتوكن D1 ومفتاح Gemini مكشوفة لأي
 * استخراج/نقل جهاز.
 *
 * الصيغة: `enc:v1:` + Base64(IV عشوائي 12B ‖ AES-GCM ciphertext+tag).
 * المفاتيح (أسماء التفضيلات) تبقى ظاهرة؛ القيم وحدها مشفرة،
 * ومفتاح التشفير لا يغادر Keystore ولا يدخل أي نسخة احتياطية —
 * قيمة منقولة لجهاز آخر غير قابلة للفك (تُعامل غائبة فيُعاد
 * الدخول). هذا تخزين رموز جهاز، ليس تشفير نسخ احتياطي.
 *
 * قرار مكتبة: security-crypto موجودة بالتبعيات لكنها alpha
 * ومهجورة فعلياً؛ غلاف GCM قياسي رقيق هنا أبسط وأقابل للاختبار
 * بمفتاح برمجي في JVM.
 */
internal object SecretValueCodec {

    const val PREFIX = "enc:v1:"
    private const val IV_BYTES = 12
    private const val GCM_TAG_BITS = 128
    private const val TRANSFORMATION = "AES/GCM/NoPadding"

    fun isEncrypted(value: String?): Boolean = value?.startsWith(PREFIX) == true

    fun encrypt(key: SecretKey, plaintext: String): String {
        val iv = ByteArray(IV_BYTES).also { SecureRandom().nextBytes(it) }
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
        val ciphertext = cipher.doFinal(plaintext.toByteArray(Charsets.UTF_8))
        return PREFIX + Base64.encodeToString(iv + ciphertext, Base64.NO_WRAP)
    }

    /** null عند أي فساد/مفتاح مختلف — لا يُعاد النص المشفر كقيمة أبداً. */
    fun decrypt(key: SecretKey, encoded: String): String? {
        if (!isEncrypted(encoded)) return null
        return try {
            val raw = Base64.decode(encoded.removePrefix(PREFIX), Base64.NO_WRAP)
            if (raw.size <= IV_BYTES) return null
            val iv = raw.copyOfRange(0, IV_BYTES)
            val ciphertext = raw.copyOfRange(IV_BYTES, raw.size)
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
            String(cipher.doFinal(ciphertext), Charsets.UTF_8)
        } catch (_: Exception) {
            null
        }
    }
}
