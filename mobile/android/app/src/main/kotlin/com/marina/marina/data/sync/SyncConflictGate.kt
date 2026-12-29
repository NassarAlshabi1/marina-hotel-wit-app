package com.marina.marina.data.sync

import com.google.gson.JsonElement
import com.google.gson.JsonParser
import com.marina.marina.domain.util.HotelTimeEngine
import java.math.BigDecimal

/**
 * بوابة محتوى قبل تسجيل تعارض مزامنة مرئي.
 *
 * تسجيل التعارض كان يتم بمجرد تزامن الساعتين (VectorClock) قبل أي مقارنة
 * محتوى، فامتلأت شاشة التشخيص وعدّادها بتعارضات وهمية فروقها مشتقة
 * (حقول محسوبة تُعاد اشتقاقها محلياً على كل جهاز) أو وصفية (طوابع/نسخة/
 * ساعة/أصل) فقط — لا عمل مستخدم يُفقد فيها. هذه البوابة تقارن الحمولتين
 * بعد حذف تلك الحقول: لا فرق جوهري ⇒ لا تسجيل (يبقى حسم LWW ودمج
 * الساعتين كما هما)، وفرق جوهري ⇒ يُسجَّل التعارض كالمعتاد.
 *
 * محذوف من المقارنة:
 *  • الحقول المحسوبة للحجز بصيغتيها camelCase وsnake_case
 *    ([HotelTimeEngine.bookingComputedFields] — نفس مجموعة
 *    `stripComputedFields` على مسار الرفع).
 *  • الوصفية: `version`، `created_at*`/`updated_at*`/`last_modified*`
 *    (بما فيها `_iso`/`_epoch` ونظائرها camelCase)، `vector_clock`،
 *    `idempotency_key`، `server_id`، `sync_*`، `origin`، `device_id`.
 *  • الهوية الرقمية المحلية: `id` وكل مفتاح رقمي `*_id`/`*Id` — الربط
 *    بالـUUID حصراً (مبدأ المالك) والرقمي فضاء جهاز واحد يُشتق محلياً
 *    من رفيقه الـUUID، فاختلافه وحده ليس فرق محتوى. `local_uuid` نفسه
 *    هوية الصف لا محتواه (الدمج بالمفتاح الطبيعي قد يختلف فيه).
 *
 * التطبيع عند المقارنة: غائب = null = نص فارغ، الأرقام بقيمتها
 * (100 = 100.0 = "100")، الأعلام 1/0 = true/false، الـUUID بصيغتيه
 * (شرطات/مضغوط، بلا حساسية حالة)، ونصوص JSON بمحتواها لا بترتيب مفاتيحها.
 */
object SyncConflictGate {

    /** هل بين الحمولتين فرق محتوى جوهري يستحق تسجيل تعارض مرئي؟ */
    fun hasSubstantiveDifference(
        local: Map<String, Any?>,
        remote: Map<String, Any?>
    ): Boolean {
        val left = substantiveFields(local)
        val right = substantiveFields(remote)
        return (left.keys + right.keys).any { key ->
            !valuesEqual(left[key], right[key])
        }
    }

    private fun substantiveFields(payload: Map<String, Any?>): Map<String, Any?> =
        payload.filterKeys { key -> !isNonSubstantiveKey(key) }

    /**
     * حقول تنتهي بـ`_id`/`Id` لكنها محتوى جوهري لا رقماً محلياً: الرقم
     * الوطني في القائمة السوداء، وروابط دورة الراتب العابرة (UUID)،
     * ومنسوب مستلم الدفعة. استثناؤها من قاعدة «كل *_id وصفي» — كان فرق
     * الرقم الوطني وحده يُعدّ غير جوهري فيُستبدل الصف بلا تعارض مرئي.
     */
    private val SUBSTANTIVE_ID_LIKE_KEYS: Set<String> = setOf(
        "national_id", "nationalId",
        "to_cycle_id", "toCycleId",
        "from_cycle_id", "fromCycleId",
        "received_by_cloud_id", "receivedByCloudId"
    )

    private fun isNonSubstantiveKey(key: String): Boolean =
        key in COMPUTED_KEYS ||
            key in DESCRIPTIVE_KEYS ||
            key == "id" ||
            ((key.endsWith("_id") || key.endsWith("Id")) && key !in SUBSTANTIVE_ID_LIKE_KEYS) ||
            key.startsWith("created_at") || key.startsWith("createdAt") ||
            key.startsWith("updated_at") || key.startsWith("updatedAt") ||
            key.startsWith("last_modified") || key.startsWith("lastModified") ||
            key.startsWith("sync_") || key.startsWith("sync")

    private val DESCRIPTIVE_KEYS: Set<String> = setOf(
        "version",
        "vector_clock", "vectorClock",
        "idempotency_key", "idempotencyKey",
        "server_id", "serverId",
        "origin",
        "device_id", "deviceId",
        "local_uuid", "localUuid"
    )

    /** المحسوبة بصيغتيها — snake بنفس قاعدة HotelTimeEngine الداخلية. */
    private val COMPUTED_KEYS: Set<String> =
        HotelTimeEngine.bookingComputedFields +
            HotelTimeEngine.bookingComputedFields.map { field ->
                buildString {
                    field.forEachIndexed { index, ch ->
                        val prev = if (index > 0) field[index - 1] else null
                        if (ch.isUpperCase() && prev != null &&
                            (prev.isLowerCase() || prev.isDigit())
                        ) append('_')
                        append(ch.lowercaseChar())
                    }
                }
            }

    private fun valuesEqual(a: Any?, b: Any?): Boolean {
        val left = normalizeScalar(a)
        val right = normalizeScalar(b)
        if (left == null || right == null) return left == null && right == null
        return when {
            left is Boolean && right is Boolean -> left == right
            left is Boolean && right is Number ->
                (right.toLong() == 1L) == left && (right.toLong() == 0L || right.toLong() == 1L)
            left is Number && right is Boolean -> valuesEqual(right, left)
            left is Boolean && right is String ->
                right.trim().lowercase().let { it == "true" || it == "1" } == left &&
                    right.trim().lowercase() in setOf("true", "false", "1", "0")
            left is String && right is Boolean -> valuesEqual(right, left)
            left is Number && right is Number -> numbersEqual(left, right)
            left is Number && right is String ->
                parseNumber(right)?.let { numbersEqual(left, it) } ?: false
            left is String && right is Number -> valuesEqual(right, left)
            left is String && right is String -> stringsEqual(left, right)
            left is Map<*, *> && right is Map<*, *> -> mapsEqual(left, right)
            left is List<*> && right is List<*> ->
                left.size == right.size &&
                    left.zip(right).all { (x, y) -> valuesEqual(x, y) }
            else -> left == right
        }
    }

    /** نص فارغ = غائب؛ بقية القيم كما هي (التطبيع الزوجي في [valuesEqual]). */
    private fun normalizeScalar(value: Any?): Any? =
        if (value is String && value.isBlank()) null else value

    private fun mapsEqual(a: Map<*, *>, b: Map<*, *>): Boolean {
        val left = a.entries.associate { it.key.toString() to it.value }
        val right = b.entries.associate { it.key.toString() to it.value }
        return (left.keys + right.keys).all { key -> valuesEqual(left[key], right[key]) }
    }

    private fun stringsEqual(a: String, b: String): Boolean {
        val left = a.trim()
        val right = b.trim()
        if (left == right) return true
        if (isUuidLike(left) && isUuidLike(right)) {
            return left.replace("-", "").lowercase() ==
                right.replace("-", "").lowercase()
        }
        // نص JSON (adjustments مثلاً): المحتوى لا ترتيب المفاتيح/المسافات.
        val leftJson = parseJson(left)
        val rightJson = parseJson(right)
        if (leftJson != null && rightJson != null) return valuesEqual(leftJson, rightJson)
        return false
    }

    private fun isUuidLike(value: String): Boolean =
        UUID_REGEX.matches(value) || COMPACT_UUID_REGEX.matches(value)

    private fun parseJson(text: String): Any? {
        if (!text.startsWith("{") && !text.startsWith("[")) return null
        return try {
            jsonToKotlin(JsonParser.parseString(text))
        } catch (_: Exception) {
            null
        }
    }

    private fun jsonToKotlin(element: JsonElement): Any? = when {
        element.isJsonNull -> null
        element.isJsonObject ->
            element.asJsonObject.entrySet().associate { it.key to jsonToKotlin(it.value) }
        element.isJsonArray -> element.asJsonArray.map { jsonToKotlin(it) }
        element.isJsonPrimitive -> {
            val primitive = element.asJsonPrimitive
            when {
                primitive.isBoolean -> primitive.asBoolean
                primitive.isNumber -> primitive.asBigDecimal
                else -> primitive.asString
            }
        }
        else -> null
    }

    private fun numbersEqual(a: Number, b: Number): Boolean =
        toBigDecimal(a).compareTo(toBigDecimal(b)) == 0

    private fun parseNumber(text: String): BigDecimal? =
        text.trim().takeIf { NUMERIC_REGEX.matches(it) }?.let {
            try {
                BigDecimal(it)
            } catch (_: NumberFormatException) {
                null
            }
        }

    private fun toBigDecimal(value: Number): BigDecimal = when (value) {
        is BigDecimal -> value
        else -> BigDecimal(value.toString())
    }

    private val UUID_REGEX =
        Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
    private val COMPACT_UUID_REGEX = Regex("^[0-9a-fA-F]{32}$")
    private val NUMERIC_REGEX = Regex("^-?\\d+(\\.\\d+)?$")
}
