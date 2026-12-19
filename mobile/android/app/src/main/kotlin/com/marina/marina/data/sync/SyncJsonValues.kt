package com.marina.marina.data.sync

import com.google.gson.JsonArray
import com.google.gson.JsonElement
import com.google.gson.JsonNull
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import java.math.BigDecimal

/**
 * حدود JSON للمزامنة بلا فقدان صامت:
 *
 *  • `null` الصريح يبقى [JsonNull] حاضراً في الخريطة — حذفه كان يجعل
 *    المستوعب يملأ افتراضيات مكان مسحٍ مقصود في الصف الفائز، ويجعل
 *    قصد المسح في حمولة outbox يضيع عند إعادة التسلسل.
 *  • الأرقام لا تمرّ بـDouble: Gson الافتراضي يحوّل كل رقم في
 *    `Map<String, Any>` إلى Double فيفقد الدقة فوق 2^53 (طوابع/مبالغ
 *    ريالات كاملة/معرّفات كبيرة). الصحيح الذي يتسع في Long يبقى Long،
 *    وما عداه [BigDecimal] بنصّه الأصلي.
 *  • الحمولة التالفة ترمي [PayloadCorruptException] بدل التحول الصامت
 *    إلى عملية شبه فارغة تُنشئ أصفاراً على الخادم.
 */
object SyncJsonValues {

    /** حمولة outbox/سجل لا تُفك ككائن JSON — دفن موثّق لا إرسال أصفار. */
    class PayloadCorruptException(message: String, cause: Throwable? = null) :
        IllegalArgumentException(message, cause)

    /** قيمة JSON واحدة إلى قيمة Kotlin بلا فقدان null/دقة. */
    fun fromElement(element: JsonElement?): Any = when {
        element == null || element.isJsonNull -> JsonNull.INSTANCE
        element.isJsonObject -> fromObject(element.asJsonObject)
        element.isJsonArray -> fromArray(element.asJsonArray)
        element.isJsonPrimitive -> {
            val primitive = element.asJsonPrimitive
            when {
                primitive.isBoolean -> primitive.asBoolean
                primitive.isNumber -> number(primitive.asNumber.toString())
                else -> primitive.asString
            }
        }
        else -> JsonNull.INSTANCE
    }

    fun fromObject(obj: JsonObject): LinkedHashMap<String, Any> {
        val out = LinkedHashMap<String, Any>(obj.size())
        for ((key, value) in obj.entrySet()) {
            out[key] = fromElement(value)
        }
        return out
    }

    private fun fromArray(array: JsonArray): List<Any> =
        array.map { fromElement(it) }

    /** رقم بنصّه الأصلي: Long إن كان صحيحاً متسعاً، وإلا BigDecimal. */
    fun number(raw: String): Number {
        val decimal = try {
            BigDecimal(raw.trim())
        } catch (_: NumberFormatException) {
            return raw.toDoubleOrNull() ?: 0.0
        }
        return try {
            decimal.longValueExact()
        } catch (_: ArithmeticException) {
            decimal
        }
    }

    /**
     * فك صارم لحمولة كائن JSON مخزّنة: فارغ/غير كائن/JSON تالف =
     * [PayloadCorruptException]، لا خريطة فارغة صامتة.
     */
    fun parseObjectStrict(json: String): LinkedHashMap<String, Any> {
        if (json.isBlank()) {
            throw PayloadCorruptException("payload is blank")
        }
        val element = try {
            JsonParser.parseString(json)
        } catch (error: Exception) {
            throw PayloadCorruptException("payload is not valid JSON: ${error.message}", error)
        }
        if (!element.isJsonObject) {
            throw PayloadCorruptException("payload is not a JSON object")
        }
        return fromObject(element.asJsonObject)
    }

    /** هل القيمة null صريح حاضر (لا غياب مفتاح)؟ */
    fun isExplicitNull(value: Any?): Boolean = value is JsonNull
}
