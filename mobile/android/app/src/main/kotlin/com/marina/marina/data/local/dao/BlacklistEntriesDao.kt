package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.BlacklistEntryEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface BlacklistEntriesDao {
    @Query("SELECT * FROM blacklist_entries WHERE deleted_at IS NULL ORDER BY id DESC")
    fun getAll(): Flow<List<BlacklistEntryEntity>>

    @Query("SELECT * FROM blacklist_entries WHERE deleted_at IS NULL ORDER BY id DESC")
    suspend fun getAllOnce(): List<BlacklistEntryEntity>

    @Query("SELECT * FROM blacklist_entries WHERE id = :id")
    suspend fun getById(id: Long): BlacklistEntryEntity?

    @Query("SELECT * FROM blacklist_entries WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): BlacklistEntryEntity?

    @Query("SELECT * FROM blacklist_entries WHERE deleted_at IS NULL AND active = 1 ORDER BY id DESC")
    fun getActive(): Flow<List<BlacklistEntryEntity>>

    @Query("SELECT * FROM blacklist_entries WHERE deleted_at IS NULL AND active = 1 AND (name LIKE :pattern ESCAPE '\' OR phone LIKE :pattern ESCAPE '\' OR national_id LIKE :pattern ESCAPE '\' OR nationality LIKE :pattern ESCAPE '\') ORDER BY id DESC")
    fun searchActive(pattern: String): Flow<List<BlacklistEntryEntity>>

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(entity: BlacklistEntryEntity): Long

    @Update
    suspend fun update(entity: BlacklistEntryEntity)

    @Query("UPDATE blacklist_entries SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int

    @Query("DELETE FROM blacklist_entries WHERE id = :id")
    suspend fun delete(id: Long)

    /** صفحة بحث شامل مقيدة: غير المحذوفة فقط (عقد getAllOnce) + LIMIT (بند 16). */
    @Query(
        """
        SELECT * FROM blacklist_entries
        WHERE deleted_at IS NULL
        ORDER BY id DESC
        LIMIT :limit OFFSET :offset
        """
    )
    suspend fun searchPage(limit: Int, offset: Int): List<BlacklistEntryEntity>
}
