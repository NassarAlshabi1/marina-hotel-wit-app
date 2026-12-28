package com.marina.marina.data.sync

import com.google.gson.JsonElement
import com.google.gson.JsonParser
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.data.remote.SyncErrorRecord
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * تقرير التعارضات والأخطاء القابل للنسخ دفعة واحدة، وفروق الحقول بين
 * اللقطتين المحلية والخادمية — منطق نقي قابل لاختبار الوحدة.
 */
object ConflictReport {

    data class FieldDiff(val field: String, val localValue: String, val serverValue: String)

    /** حقول وصفية/طوابع لا تُعرض كفروق جوهرية في الشاشة. */
    private val NOISE_FIELDS = setOf(
        "id", "server_id", "local_uuid", "vector_clock", "vectorClock",
        "version", "updated_at", "last_modified", "sync_timestamp",
        "sync_origin", "_entity", "_base"
    )

    fun parsePayload(json: String): Map<String, JsonElement>? = try {
        val element = JsonParser.parseString(json)
        if (element.isJsonObject) element.asJsonObject.entrySet().associate { it.key to it.value }
        else null
    } catch (_: Exception) {
        null
    }

    private fun render(value: JsonElement?): String = when {
        value == null -> "—"
        value.isJsonNull -> "فارغ"
        value.isJsonPrimitive && value.asJsonPrimitive.isString -> value.asString
        else -> value.toString()
    }

    /** الحقول المختلفة بين اللقطتين (بلا ضجيج الطوابع والهوية). */
    fun fieldDiffs(localPayload: String, remotePayload: String): List<FieldDiff> {
        val local = parsePayload(localPayload) ?: return emptyList()
        val remote = parsePayload(remotePayload) ?: return emptyList()
        val keys = (local.keys + remote.keys).filter { it !in NOISE_FIELDS }.sorted()
        return keys.mapNotNull { key ->
            val l = local[key]
            val r = remote[key]
            if (render(l) == render(r)) null
            else FieldDiff(key, render(l), render(r))
        }
    }

    fun conflictText(entry: SyncConflictEntity): String = buildString {
        appendLine("تعارض مزامنة")
        appendLine("الكيان: ${entry.targetTable}")
        appendLine("UUID: ${entry.uuid}")
        appendLine("السبب/الحسم: ${entry.resolution}")
        appendLine("وقت التسجيل: ${entry.createdAt}")
        entry.hiddenAt?.let { hiddenAt ->
            appendLine(
                "الحالة: مخفي تاريخياً منذ ${formatTime(hiddenAt)} " +
                    "(محفوظ للتصدير، لا يُعرض ولا يُعدّ في الشاشات)"
            )
        }
        val diffs = fieldDiffs(entry.localPayload, entry.remotePayload)
        if (diffs.isNotEmpty()) {
            appendLine("الحقول المختلفة (محلي ← خادم):")
            diffs.forEach { appendLine("- ${it.field}: ${it.localValue} ← ${it.serverValue}") }
        }
        appendLine("الحمولة المحلية:")
        appendLine(entry.localPayload)
        appendLine("الحمولة الخادمية/الخطأ:")
        append(entry.remotePayload)
    }

    fun errorText(entry: SyncErrorRecord): String = buildString {
        appendLine("خطأ مزامنة: ${entry.operation}")
        appendLine("آخر وقت: ${formatTime(entry.occurredAtMillis)}")
        if (entry.repeatCount > 1) {
            val first = if (entry.firstOccurredAtMillis > 0) entry.firstOccurredAtMillis
                else entry.occurredAtMillis
            appendLine("تكرر: ${entry.repeatCount} مرة منذ ${formatTime(first)}")
        }
        appendLine("آخر مؤشر سحب معتمد: ${entry.pullCursor}")
        entry.deviceId?.takeIf { it.isNotBlank() }?.let { appendLine("الجهاز: $it") }
        append("الخطأ: ${entry.message}")
    }

    fun deadLetterText(row: OutboxEntity): String = buildString {
        appendLine("صف مدفون (dead-letter)")
        appendLine("الكيان: ${row.entity} · العملية: ${row.op}")
        appendLine("UUID: ${row.localUuid}")
        appendLine("المحاولات: ${row.primaryAttempts} · وقت الإدراج: ${formatTime(row.clientTs)}")
        row.primaryLastError?.takeIf { it.isNotBlank() }?.let { appendLine("آخر خطأ: $it") }
        row.lastError?.takeIf { it.isNotBlank() && it != row.primaryLastError }
            ?.let { appendLine("خطأ: $it") }
        appendLine("الحمولة:")
        append(row.payload)
    }

    /** تقرير واحد كامل لكل التعارضات والأخطاء والصفوف المدفونة. */
    fun fullReport(
        conflicts: List<SyncConflictEntity>,
        errors: List<SyncErrorRecord>,
        deadLetter: List<OutboxEntity>,
        generatedAtMillis: Long
    ): String = buildString {
        appendLine("تقرير تعارضات وأخطاء المزامنة — مارينا")
        appendLine("أُنشئ: ${formatTime(generatedAtMillis)}")
        val hiddenCount = conflicts.count { it.hiddenAt != null }
        appendLine(
            "التعارضات: ${conflicts.size}" +
                (if (hiddenCount > 0) " (منها مخفية تاريخياً: $hiddenCount)" else "") +
                " · الأخطاء: ${errors.size} · الصفوف المدفونة: ${deadLetter.size}"
        )
        if (conflicts.isNotEmpty()) {
            appendLine()
            appendLine("===== التعارضات (${conflicts.size}) =====")
            conflicts.forEachIndexed { index, entry ->
                appendLine()
                appendLine("[تعارض ${index + 1}]")
                appendLine(conflictText(entry))
            }
        }
        if (errors.isNotEmpty()) {
            appendLine()
            appendLine("===== أخطاء المزامنة (${errors.size}) =====")
            errors.forEachIndexed { index, entry ->
                appendLine()
                appendLine("[خطأ ${index + 1}]")
                appendLine(errorText(entry))
            }
        }
        if (deadLetter.isNotEmpty()) {
            appendLine()
            appendLine("===== الصفوف المدفونة (${deadLetter.size}) =====")
            deadLetter.forEachIndexed { index, row ->
                appendLine()
                appendLine("[مدفون ${index + 1}]")
                appendLine(deadLetterText(row))
            }
        }
        if (conflicts.isEmpty() && errors.isEmpty() && deadLetter.isEmpty()) {
            appendLine()
            append("لا توجد تعارضات أو أخطاء أو صفوف مدفونة محفوظة.")
        }
    }

    fun formatTime(millis: Long): String =
        if (millis <= 0L) "وقت غير معروف"
        else SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }.format(Date(millis))
}
