package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import com.marina.marina.data.local.entity.SyncConflictEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface SyncConflictsDao {
    @Query("SELECT * FROM sync_conflicts ORDER BY id DESC")
    fun getAll(): Flow<List<SyncConflictEntity>>

    @Query("SELECT * FROM sync_conflicts ORDER BY id DESC")
    suspend fun getAllOnce(): List<SyncConflictEntity>

    @Query("SELECT * FROM sync_conflicts WHERE id = :id")
    suspend fun getById(id: Long): SyncConflictEntity?

    @Query("""
        SELECT EXISTS(
            SELECT 1 FROM sync_conflicts
            WHERE logId = 0 AND targetTable = :targetTable AND uuid = :uuid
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

    /** نفس الصف والحسم والخطأ مسجل أصلاً — لا تعارض مكرر لكل إعادة. */
    @Query("""
        SELECT EXISTS(
            SELECT 1 FROM sync_conflicts
            WHERE targetTable = :targetTable AND uuid = :uuid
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
     * تنظيف المكرر التاريخي: يُبقى الأقدم لكل (كيان، UUID، حسم،
     * حمولة محلية، خطأ) ويُحذف ما عداه — 5 تعارضات لأربعة صفوف
     * مدفونة بخطأ العقد نفسه تصبح سجلاً واحداً لكل صف.
     */
    @Query("""
        DELETE FROM sync_conflicts WHERE id NOT IN (
            SELECT MIN(id) FROM sync_conflicts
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
