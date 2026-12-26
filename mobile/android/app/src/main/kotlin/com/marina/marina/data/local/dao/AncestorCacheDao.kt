package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import com.marina.marina.data.local.entity.AncestorCacheEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface AncestorCacheDao {
    @Query("SELECT * FROM ancestor_cache ORDER BY id DESC")
    fun getAll(): Flow<List<AncestorCacheEntity>>

    @Query("SELECT * FROM ancestor_cache ORDER BY id DESC")
    suspend fun getAllOnce(): List<AncestorCacheEntity>

    @Query("SELECT * FROM ancestor_cache WHERE id = :id")
    suspend fun getById(id: Long): AncestorCacheEntity?

    @Query(
        "SELECT * FROM ancestor_cache WHERE entity = :entity AND localUuid = :localUuid " +
            "ORDER BY capturedAt DESC, id DESC LIMIT 1"
    )
    suspend fun getByIdentity(entity: String, localUuid: String): AncestorCacheEntity?

    @Query("DELETE FROM ancestor_cache WHERE entity = :entity AND localUuid = :localUuid")
    suspend fun deleteByIdentity(entity: String, localUuid: String)

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(entity: AncestorCacheEntity): Long

    @Query("DELETE FROM ancestor_cache WHERE id = :id")
    suspend fun delete(id: Long)

    @Query("DELETE FROM ancestor_cache")
    suspend fun clearAll()
}
