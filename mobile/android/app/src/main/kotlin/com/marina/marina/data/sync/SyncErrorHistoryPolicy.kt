package com.marina.marina.data.sync

import com.marina.marina.data.remote.SyncErrorRecord

/**
 * سياسة سجل أخطاء المزامنة: تجميع المتكرر بدل تراكمه صفاً لكل محاولة،
 * وسقف لعدد السجلات المميزة، وانتهاء تلقائي للقديم.
 *
 * الدافع (2026-12-20): تقرير جهاز حمل 32 خطأ، أغلبها فشل DNS نفسه
 * متكرراً كل دورة رفع/سحب، فطغى الضجيج على أي خطأ حقيقي جديد.
 * الآن يظهر الخطأ الواحد بسجل واحد وعدّاد تكرار وأول/آخر وقت.
 */
object SyncErrorHistoryPolicy {

    /** أقصى سجلات مميزة محفوظة (بعد التجميع). */
    const val MAX_RECORDS = 40

    /** انتهاء السجل إن لم يتكرر خلال هذه المدة. */
    const val RETENTION_MILLIS = 14L * 24 * 60 * 60 * 1000

    /**
     * مفتاح التجميع: الأعطال العابرة المعروفة تُجمَّع بفئتها عبر
     * العمليات (DNS في الرفع والسحب عطل واحد)، وغيرها بعمليته ونصه
     * المطبَّع (الأرقام متغيرة فلا تمنع التجميع).
     */
    fun categoryKey(record: SyncErrorRecord): String {
        val message = record.message.lowercase()
        return when {
            "unable to resolve host" in message ||
                "no address associated" in message ||
                "تعذر حل اسم" in message ||
                "(dns)" in message -> "dns"
            "expense_kind" in message || "0015" in message -> "expense_kind_contract"
            "timeout" in message || "timed out" in message ||
                "انتهت مهلة" in message -> "timeout"
            "ssl" in message || "tls" in message ||
                "certificate" in message -> "tls"
            else -> record.operation + ":" +
                message.replace(Regex("\\d+"), "#").take(160)
        }
    }

    private fun firstAt(record: SyncErrorRecord): Long =
        if (record.firstOccurredAtMillis > 0) record.firstOccurredAtMillis
        else record.occurredAtMillis

    private fun countOf(record: SyncErrorRecord): Int =
        if (record.repeatCount > 0) record.repeatCount else 1

    /**
     * ضغط قائمة محفوظة (منها إرثية مكررة قبل التجميع): دمج كل فئة في
     * سجل واحد بعدّاد مجموع وأول/آخر وقت، حذف المنتهي، وترتيب
     * الأحدث أولاً بسقف [MAX_RECORDS].
     */
    fun compact(history: List<SyncErrorRecord>, nowMillis: Long): List<SyncErrorRecord> {
        val cutoff = nowMillis - RETENTION_MILLIS
        return history
            .filter { it.occurredAtMillis >= cutoff }
            .groupBy { categoryKey(it) }
            .values
            .map { group ->
                val latest = group.maxByOrNull { it.occurredAtMillis }!!
                latest.copy(
                    firstOccurredAtMillis = group.minOf { firstAt(it) },
                    repeatCount = group.sumOf { countOf(it) }
                )
            }
            .sortedByDescending { it.occurredAtMillis }
            .take(MAX_RECORDS)
    }

    /** تسجيل خطأ جديد فوق قائمة قائمة مع التجميع والانتهاء والسقف. */
    fun record(
        history: List<SyncErrorRecord>,
        entry: SyncErrorRecord,
        nowMillis: Long
    ): List<SyncErrorRecord> = compact(listOf(entry) + history, nowMillis)
}
