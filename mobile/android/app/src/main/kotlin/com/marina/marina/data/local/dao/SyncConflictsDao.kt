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

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insert(entity: SyncConflictEntity): Long

    @Query("DELETE FROM sync_conflicts WHERE id = :id")
    suspend fun delete(id: Long)

    @Query("DELETE FROM sync_conflicts")
    suspend fun clearAll()
}
