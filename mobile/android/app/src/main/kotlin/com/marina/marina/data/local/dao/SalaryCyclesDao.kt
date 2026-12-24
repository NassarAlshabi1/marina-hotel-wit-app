package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.SalaryCycleEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface SalaryCyclesDao {
    @Query("SELECT * FROM salary_cycles WHERE deleted_at IS NULL ORDER BY id DESC")
    fun getAll(): Flow<List<SalaryCycleEntity>>

    @Query("SELECT * FROM salary_cycles WHERE deleted_at IS NULL ORDER BY id DESC")
    suspend fun getAllOnce(): List<SalaryCycleEntity>

    @Query("SELECT * FROM salary_cycles WHERE id = :id")
    suspend fun getById(id: Long): SalaryCycleEntity?

    @Query("SELECT * FROM salary_cycles WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): SalaryCycleEntity?

    @Query("SELECT * FROM salary_cycles WHERE LOWER(local_uuid) = LOWER(:localUuid) ORDER BY id ASC")
    suspend fun getByLocalUuidCandidates(localUuid: String): List<SalaryCycleEntity>

    @Query("SELECT * FROM salary_cycles WHERE cycle_key = :cycleKey AND deleted_at IS NULL LIMIT 1")
    suspend fun getByKey(cycleKey: String): SalaryCycleEntity?

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(entity: SalaryCycleEntity): Long

    @Update
    suspend fun update(entity: SalaryCycleEntity)

    @Query("UPDATE salary_cycles SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int

    @Query("DELETE FROM salary_cycles WHERE id = :id")
    suspend fun delete(id: Long)

    /**
     * ✅ (2026-09-25) ظلّ هوية الخادم — ترجمة FK عند السحب (تكافؤ
     * IdResolver.resolveSalaryCycle رجل serverId في Dart): cycle_id
     * على السلك قد يحمل id خادمياً لدورة سُحبت سابقاً.
     */
    @Query("SELECT * FROM salary_cycles WHERE server_id = :serverId ORDER BY id ASC")
    suspend fun getByServerIdCandidates(serverId: Long): List<SalaryCycleEntity>

    @Query("SELECT * FROM salary_cycles WHERE server_id = :serverId LIMIT 1")
    suspend fun getByServerIdIncludingDeleted(serverId: Long): SalaryCycleEntity?
}
