package com.marina.marina.data.auth

import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * تشفير كلمات مرور مستخدمي التطبيق — نظير `password_hasher.dart` حرفياً:
 * PBKDF2-HMAC-SHA256، ‏100000 تكرار، salt ‏16 بايت، hash ‏32 بايت،
 * والصيغة المخزنة `pbkdf2_sha256$<iterations>$<salt_b64>$<hash_b64>`
 * فتتحقق كلمة مرور أُنشئت في Dart هنا والعكس (توافق عبر المنصات).
 *
 * التنفيذ يدوي فوق [Mac] على بايتات UTF-8 لكلمة المرور (كما
 * `utf8.encode` في Dart) بدل `PBEKeySpec` الذي يختلف ترميز أحرفه
 * بين مزوّدي Java/Android فيكسر كلمات المرور العربية عبر المنصات.
 */
object PasswordHasher {

    const val DEFAULT_ITERATIONS = 100_000
    private const val SALT_LENGTH = 16
    private const val HASH_LENGTH = 32
    private const val ALGORITHM_PREFIX = "pbkdf2_sha256"

    private val secureRandom = SecureRandom()

    /** تشفير كلمة مرور نصية → الصيغة المخزنة. */
    fun hash(password: String, iterations: Int = DEFAULT_ITERATIONS): String {
        val salt = ByteArray(SALT_LENGTH).also { secureRandom.nextBytes(it) }
        return hashWithSalt(password, salt, iterations)
    }

    /** حتمي للاختبارات/التوافق: نفس المدخلات تعطي نفس الصيغة في Dart وKotlin. */
    internal fun hashWithSalt(password: String, salt: ByteArray, iterations: Int): String {
        val derived = pbkdf2(password.toByteArray(Charsets.UTF_8), salt, iterations, HASH_LENGTH)
        val encoder = Base64.getEncoder()
        return "$ALGORITHM_PREFIX\$$iterations\$${encoder.encodeToString(salt)}\$${encoder.encodeToString(derived)}"
    }

    /**
     * التحقق من كلمة مرور مقابل قيمة مخزنة: صيغة PBKDF2 أعلاه، أو نص
     * صريح legacy (توافق الإصدارات السابقة كما في Dart) — مقارنة ثابتة
     * الزمن في الحالتين.
     */
    fun verify(password: String, stored: String?): Boolean {
        if (stored.isNullOrEmpty() || password.isEmpty()) return false
        if (!isHashed(stored)) {
            return MessageDigest.isEqual(
                password.toByteArray(Charsets.UTF_8),
                stored.toByteArray(Charsets.UTF_8)
            )
        }
        return try {
            val parts = stored.split('$')
            if (parts.size != 4 || parts[0] != ALGORITHM_PREFIX) return false
            val iterations = parts[1].toInt()
            if (iterations <= 0) return false
            val salt = Base64.getDecoder().decode(parts[2])
            val expected = Base64.getDecoder().decode(parts[3])
            if (salt.isEmpty() || expected.isEmpty()) return false
            val actual = pbkdf2(password.toByteArray(Charsets.UTF_8), salt, iterations, expected.size)
            MessageDigest.isEqual(expected, actual)
        } catch (_: Exception) {
            false
        }
    }

    /** هل القيمة المخزنة مشفّرة (وليست نصاً صريحاً legacy)؟ */
    fun isHashed(stored: String?): Boolean =
        stored?.startsWith("$ALGORITHM_PREFIX\$") == true

    /** PBKDF2 (RFC 2898) بـHMAC-SHA256 — كتلة واحدة تكفي لـ32 بايت لكن عام. */
    private fun pbkdf2(password: ByteArray, salt: ByteArray, iterations: Int, keyLength: Int): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(password, "HmacSHA256"))
        val hashLength = mac.macLength
        val blockCount = (keyLength + hashLength - 1) / hashLength
        val derived = ByteArray(blockCount * hashLength)
        var offset = 0
        for (block in 1..blockCount) {
            mac.update(salt)
            mac.update(
                byteArrayOf(
                    (block ushr 24).toByte(), (block ushr 16).toByte(),
                    (block ushr 8).toByte(), block.toByte()
                )
            )
            var u = mac.doFinal()
            val t = u.copyOf()
            repeat(iterations - 1) {
                u = mac.doFinal(u)
                for (i in t.indices) t[i] = (t[i].toInt() xor u[i].toInt()).toByte()
            }
            System.arraycopy(t, 0, derived, offset, hashLength)
            offset += hashLength
        }
        return derived.copyOf(keyLength)
    }
}
