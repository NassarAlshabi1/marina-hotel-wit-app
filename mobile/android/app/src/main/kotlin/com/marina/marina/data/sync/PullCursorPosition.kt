package com.marina.marina.data.sync

/**
 * ✅ (مراجعة UUID والمزامنة 2026-12-30 — W7) موضع مؤشر السحب المركّب.
 *
 * العقد القديم: مؤشر رقمي واحد (updated_at) بشرط «لا تُقطع الصفحة داخل
 * مجموعة صفوف تتشارك الطابع نفسه» — وهو ما يفرض على الخادم سقف
 * MAX_PULL_WINDOW (20,000 صف) لمجموعة واحدة. العقد المركّب يضيف
 * local_uuid آخر صف سُلِّم، فيصبح لكل صف موضع فريد (updated_at, local_uuid)
 * بترتيب SQL نفسه، وتستأنف الصفحة التالية بعده بالضبط، فيجوز القطع
 * داخل المجموعة بلا سقف — دون تعديل أي صف على الخادم.
 *
 * المقارنة هنا تطابق SQLite حرفياً: ترتيب BINARY على UTF-8 هو ترتيب
 * نقاط الشيفرات، وهو ما تفعله [String.compareTo] في Kotlin (وحدات UTF-16
 * بترتيبها الرقمي) — وليس المقارنة اللغوية (locale-aware).
 */
data class PullCursorPosition(val updatedAt: Long, val localUuid: String?) {

    /** هذا الموضع يأتي **بعد** [other] بصرامة (تقدّم حقيقي). */
    fun isAfter(other: PullCursorPosition): Boolean = compare(other) > 0

    /** هذا الموضع يأتي **قبل** [other] (تراجع — مرفوض دائماً). */
    fun isBefore(other: PullCursorPosition): Boolean = compare(other) < 0

    fun compare(other: PullCursorPosition): Int {
        if (updatedAt != other.updatedAt) return updatedAt.compareTo(other.updatedAt)
        return (localUuid ?: "").compareTo(other.localUuid ?: "")
    }

    override fun toString(): String =
        if (localUuid == null) "$updatedAt" else "$updatedAt/$localUuid"

    companion object {
        /** null/فارغ = لا مكوّن ثانٍ (الموضع على حدّ طابق فقط). */
        fun of(updatedAt: Long, localUuid: String?): PullCursorPosition =
            PullCursorPosition(updatedAt, localUuid?.takeIf { it.isNotBlank() })
    }
}
