package com.marina.marina.domain.repository

import com.marina.marina.domain.model.BlacklistAcknowledgement
import com.marina.marina.domain.model.BlacklistEntry
import com.marina.marina.domain.util.BlacklistNameMatcher
import kotlinx.coroutines.flow.Flow

interface BlacklistRepository {
    fun getActive(): Flow<List<BlacklistEntry>>
    fun searchActive(query: String): Flow<List<BlacklistEntry>>
    suspend fun getById(id: Long): BlacklistEntry?

    /**
     * أعلى تطابق منبِّه (مستوى مراجعة فأعلى) أو null. التشابه ليس
     * إثبات هوية ولا يمنع الحجز — التنبيه للمراجعة والتوثيق فقط.
     */
    suspend fun findBlacklistMatch(name: String): BlacklistEntry?

    /**
     * محرك الأجزاء بمواصفة المالك (عقد BlacklistNameMatcher):
     * كل النتائج ذات الدلالة مرتبة بالمستوى ثم الوزن، وتشمل
     * المؤشر الضعيف، وتطابق الهوية/الهاتف وحده ولو بلا جزء اسم
     * (هوية = مرتفع جدًا، هاتف = مرتفع على الأقل). الاسم الفارغ
     * لا يمنع فحص الهوية/الهاتف.
     */
    suspend fun findBlacklistMatches(
        name: String,
        nationalId: String? = null,
        phone: String? = null
    ): List<Pair<BlacklistEntry, BlacklistNameMatcher.Result>>

    /** إقرارات مراجعة موثّقة لحجز بالUUID (منع تكرار التنبيه). */
    suspend fun findAcknowledgements(
        bookingUuid: String
    ): List<BlacklistAcknowledgement>

    /** تسجيل إقرار مراجعة في تدقيق audit_logs المزامَن. */
    suspend fun recordAcknowledgement(ack: BlacklistAcknowledgement)

    /**
     * تسجيل إغلاق تنبيه قائم (خدمة التنبيهات) بالمستخدم والوقت في
     * التدقيق نفسه، بمفتاح bookingUuid × blacklistUuid.
     */
    suspend fun recordAlertDismissal(
        bookingUuid: String,
        blacklistUuid: String,
        performedBy: String
    )

    suspend fun insert(entry: BlacklistEntry): Long
    suspend fun update(entry: BlacklistEntry)
    suspend fun setActive(id: Long, active: Boolean)
    suspend fun softDelete(id: Long)
}
