package com.marina.marina.data.sync

/**
 * قرار التسوية (Reconciliation) عند الرفض الخادمي الدائم — P0-15/P0.5 من
 * `cloudflare_sync_plan.md` §4-⑥:
 *
 *  • LOCAL_ADOPT  — المحلي أحدث ⇒ bump vector_clock وإعادة الإرسال.
 *  • SERVER_ADOPT — الخادم أحدث ⇒ اعتماد نسخة الخادم محلياً (عبر ingestor).
 *  • MANUAL       — تعارض متزامن (طابعان متساويان ونفس النسخة) أو بيانات
 *                   ناقصة ⇒ تسجيل في sync_conflicts للمراجعة اليدوية.
 *
 * قرار نقي بلا IO — قابل للاختبار وحداً (ReconciliationDecisionTest).
 */
enum class ReconciliationAction {
    LOCAL_ADOPT,
    SERVER_ADOPT,
    MANUAL,
}

object SyncReconciliation {

    /**
     * يقرر مصير الصف المرفوض دائماً بمقارنة طابع LWW والنسخة بين النسختين.
     *
     * @param localLastModifiedSec طابع آخر تعديل محلي بالثواني (من حمولة outbox).
     * @param localVersion نسخة الصف المحلي.
     * @param remoteLastModifiedSec طابع النسخة الخادمية بالثواني — null إن لم
     *        يصل صف خادمي مع الرفض ⇒ لا مقياس مقارنة ⇒ MANUAL (الآمن افتراضياً).
     * @param remoteVersion نسخة الصف الخادمي — null يعامل صفراً.
     */
    fun decide(
        localLastModifiedSec: Long?,
        localVersion: Int?,
        remoteLastModifiedSec: Long?,
        remoteVersion: Int?,
        localVectorClock: String? = null,
        remoteVectorClock: String? = null
    ): ReconciliationAction {
        // ساعة محلية مصفّرة تاريخ مفقود لا تعديل منافس: اعتماد الخادم
        // تلقائياً بدل MANUAL/تسجيل تعارض وهمي، أياً كان الطابعان.
        if (VectorClock.isZeroedLocalClock(localVectorClock, remoteVectorClock)) {
            return ReconciliationAction.SERVER_ADOPT
        }
        if (localLastModifiedSec == null || remoteLastModifiedSec == null) return ReconciliationAction.MANUAL
        return when {
            localLastModifiedSec > remoteLastModifiedSec -> ReconciliationAction.LOCAL_ADOPT
            remoteLastModifiedSec > localLastModifiedSec -> ReconciliationAction.SERVER_ADOPT
            (localVersion ?: 0) > (remoteVersion ?: 0) -> ReconciliationAction.LOCAL_ADOPT
            (remoteVersion ?: 0) > (localVersion ?: 0) -> ReconciliationAction.SERVER_ADOPT
            // كسر التعادل الثالث: هيمنة ساعة المتجهة (نفس مصفوفة
            // ReconciliationDecisionTest القائمة — LOCAL_ADOPT حين تهيمن
            // ساعة المحلي، SERVER_ADOPT حين تهيمن ساعة الخادم).
            localVectorClock != null && remoteVectorClock != null &&
                VectorClock.dominates(localVectorClock, remoteVectorClock) &&
                !VectorClock.dominates(remoteVectorClock, localVectorClock) ->
                ReconciliationAction.LOCAL_ADOPT
            localVectorClock != null && remoteVectorClock != null &&
                VectorClock.dominates(remoteVectorClock, localVectorClock) &&
                !VectorClock.dominates(localVectorClock, remoteVectorClock) ->
                ReconciliationAction.SERVER_ADOPT
            else -> ReconciliationAction.MANUAL
        }
    }

    /**
     * bump vector_clock للنسخة المحلية قبل إعادة الإرسال بعد LOCAL_ADOPT —
     * يزيد عدّاد الجهاز الكاتب (أو مفتاح `reconciliation`) درجة واحدة، ويحافظ
     * على بنيته كـ JSON object كدلالة الخطة §2.
     */
    fun bumpVectorClock(currentJson: String?, deviceId: String): String {
        val clock = try {
            val parsed = com.google.gson.JsonParser.parseString(currentJson ?: "{}")
            if (parsed.isJsonObject) parsed.asJsonObject else null
        } catch (_: Exception) {
            null
        } ?: com.google.gson.JsonObject().also { it.addProperty("epoch", 0L) }

        val key = deviceId.ifBlank { "reconciliation" }
        val current = clock.get(key)?.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
        clock.addProperty(key, current + 1)
        // مفتاح تمييز إضافي حتى تختصر المقارنة على الخادم أن هذه نسخة متزايدة.
        val bumps = clock.get("reconciliation")?.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
        clock.addProperty("reconciliation", bumps + 1)
        return clock.toString()
    }

    /**
     * عدد محاولات الرفع بعد التسوية المخزنة في vector_clock — حارس الحلقة:
     * تجاوز السقف يعني أن الإعادة بلا فائدة والقرار يصبح MANUAL نهائياً.
     */
    fun reconciliationBumps(vectorClockJson: String?): Int = try {
        val parsed = com.google.gson.JsonParser.parseString(vectorClockJson ?: "{}")
        if (parsed.isJsonObject) {
            parsed.asJsonObject.get("reconciliation")
                ?.takeIf { it.isJsonPrimitive }?.asLong ?: 0L
        } else {
            0L
        }
    } catch (_: Exception) {
        0L
    }.toInt()
}
