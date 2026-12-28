package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import com.marina.marina.data.local.entity.SyncConflictEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface SyncConflictsDao {
    /** الظاهرة فقط: المخفية تاريخياً (hidden_at) لا تُعرض ولا تُعدّ. */
    @Query("SELECT * FROM sync_conflicts WHERE hidden_at IS NULL ORDER BY id DESC")
    fun getAll(): Flow<List<SyncConflictEntity>>

    @Query("SELECT * FROM sync_conflicts WHERE hidden_at IS NULL ORDER BY id DESC")
    suspend fun getAllOnce(): List<SyncConflictEntity>

    /** الكل شاملاً المخفية — للتصدير/التقرير الكامل بعلامة إخفاء. */
    @Query("SELECT * FROM sync_conflicts ORDER BY id DESC")
    fun getAllIncludingHidden(): Flow<List<SyncConflictEntity>>

    @Query("SELECT * FROM sync_conflicts ORDER BY id DESC")
    suspend fun getAllOnceIncludingHidden(): List<SyncConflictEntity>

    /**
     * إخفاء ضجيج العلامة الداخلية التاريخي بالضبط
     * (`dropped_fields:__upload_booking_totals` وحده — أي حقل
     * مجهول مرافق يبقي الصف ظاهراً). بلا حذف، وقابل للتكرار
     * (قاعدة مستعادة من نسخة أقدم/أحدث على حد سواء).
     */
    @Query("""
        UPDATE sync_conflicts SET hidden_at = :hiddenAt
        WHERE hidden_at IS NULL
          AND resolution = 'dropped_fields:__upload_booking_totals'
    """)
    suspend fun hideInternalDroppedFlagConflicts(hiddenAt: Long): Int

    /**
     * إخفاء `adoption_failed:merged` لنفس (كيان، UUID) فقط، ويُستدعى
     * حصراً بعد تحقق: اعتماد نسخة الخادم طُبّق محلياً فعلاً
     * (SyncIngestorRegistry Applied) أو رفع لاحق نظيف مطبَّق لنفس
     * الصف (OutboxRepository). بلا تحقق يبقى الصف ظاهراً.
     */
    @Query("""
        UPDATE sync_conflicts SET hidden_at = :hiddenAt
        WHERE hidden_at IS NULL
          AND targetTable = :targetTable AND uuid = :uuid
          AND resolution = 'adoption_failed:merged'
    """)
    suspend fun hideAdoptionFailedMerged(
        targetTable: String,
        uuid: String,
        hiddenAt: Long
    ): Int

    @Query("SELECT * FROM sync_conflicts WHERE id = :id")
    suspend fun getById(id: Long): SyncConflictEntity?

    @Query("""
        SELECT EXISTS(
            SELECT 1 FROM sync_conflicts
            WHERE hidden_at IS NULL AND logId = 0
              AND targetTable = :targetTable AND uuid = :uuid
              AND resolution = 'last_write_wins'
              AND localPayload = :localPayload AND remotePayload = :remotePayload
        )
    """)
    suspend fun hasPullConflict(
        targetTable: String,
        uuid: String,
        localPayload: String,
        remotePayload: String
    ): Boolean

    /**
     * نفس الصف والحسم والخطأ مسجل ظاهراً أصلاً — لا تعارض مكرر لكل
     * إعادة. المخفي تاريخياً لا يمنع تسجيلاً جديداً مرئياً لنفس
     * الحسم إن عاد الفشل بعد إخفائه بتحقق سابق.
     */
    @Query("""
        SELECT EXISTS(
            SELECT 1 FROM sync_conflicts
            WHERE hidden_at IS NULL
              AND targetTable = :targetTable AND uuid = :uuid
              AND resolution = :resolution AND localPayload = :localPayload
              AND remotePayload = :remotePayload
        )
    """)
    suspend fun hasConflict(
        targetTable: String,
        uuid: String,
        resolution: String,
        localPayload: String,
        remotePayload: String
    ): Boolean

    /**
     * تنظيف المكرر التاريخي الظاهر: يُبقى الأقدم لكل (كيان، UUID،
     * حسم، حمولة محلية، خطأ) ويُحذف ما عداه — 5 تعارضات لأربعة
     * صفوف مدفونة بخطأ العقد نفسه تصبح سجلاً واحداً لكل صف.
     * المخفية تاريخياً خارج التنظيف كلياً: لا تُحذف، ولا تسبق
     * ظاهراً جديداً مطابقاً فتحذفه.
     */
    @Query("""
        DELETE FROM sync_conflicts
        WHERE hidden_at IS NULL AND id NOT IN (
            SELECT MIN(id) FROM sync_conflicts
            WHERE hidden_at IS NULL
            GROUP BY targetTable, uuid, resolution, localPayload, remotePayload
        )
    """)
    suspend fun deleteDuplicateConflicts(): Int

    /**
     * تنظيف تعارض dead-letter تاريخي لصف وصل الخادم فعلاً (نجاح رفع
     * مطبَّق أو سحب نسخته): يُحذف سجل الدفن وحده، ولا يُمس أي تعارض
     * حقيقي آخر لنفس الصف (lost_race/superseded/دمج...).
     */
    @Query("""
        DELETE FROM sync_conflicts
        WHERE targetTable = :targetTable AND uuid = :uuid
          AND substr(resolution, 1, 12) = 'dead_letter:'
    """)
    suspend fun deleteResolvedDeadLetterConflicts(targetTable: String, uuid: String): Int

    /**
     * تنظيف تعارضات dead-letter اليتيمة: لا صف outbox غير مسلَّم ولا
     * مدفوناً لنفس (كيان، UUID) — أي أن الصف سُلّم ونُظّف من الطابور
     * (وصل الخادم) أو تجاهله المستخدم صراحة، فبقاء سجل الدفن ضجيج
     * تاريخي (2026-12-20: 4 تعارضات لصفوف وصلت ومدفونها صفر).
     * ما زال معلّقاً أو مدفوناً يبقى تعارضه ظاهراً حتى يحسم.
     */
    @Query("""
        DELETE FROM sync_conflicts
        WHERE substr(resolution, 1, 12) = 'dead_letter:'
          AND NOT EXISTS (
              SELECT 1 FROM outbox
              WHERE outbox.entity = sync_conflicts.targetTable
                AND outbox.local_uuid = sync_conflicts.uuid
                AND (outbox.delivered_to_primary = 0
                     OR outbox.primary_processing_status = 'failed')
          )
    """)
    suspend fun deleteOrphanedDeadLetterConflicts(): Int

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(entity: SyncConflictEntity): Long

    @Query("DELETE FROM sync_conflicts WHERE id = :id")
    suspend fun delete(id: Long)

    @Query("DELETE FROM sync_conflicts")
    suspend fun clearAll()
}
