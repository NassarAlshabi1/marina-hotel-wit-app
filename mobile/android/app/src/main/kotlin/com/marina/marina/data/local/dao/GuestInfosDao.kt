package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.GuestInfoEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface GuestInfosDao {
    @Query("SELECT * FROM guest_infos WHERE deleted_at IS NULL ORDER BY id DESC")
    fun getAll(): Flow<List<GuestInfoEntity>>

    @Query("SELECT * FROM guest_infos WHERE deleted_at IS NULL ORDER BY id DESC")
    suspend fun getAllOnce(): List<GuestInfoEntity>

    @Query("SELECT * FROM guest_infos WHERE id = :id")
    suspend fun getById(id: Long): GuestInfoEntity?

    @Query("SELECT * FROM guest_infos WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): GuestInfoEntity?

    @Query("SELECT * FROM guest_infos WHERE deleted_at IS NULL AND (guest_name LIKE :pattern ESCAPE '\' OR guest_phone LIKE :pattern ESCAPE '\' OR id_number LIKE :pattern ESCAPE '\') ORDER BY id DESC")
    fun search(pattern: String): Flow<List<GuestInfoEntity>>

    @Query("SELECT * FROM guest_infos WHERE room_number = :roomNumber AND deleted_at IS NULL ORDER BY id DESC")
    suspend fun getByRoom(roomNumber: String): List<GuestInfoEntity>

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(entity: GuestInfoEntity): Long

    @Update
    suspend fun update(entity: GuestInfoEntity)

    @Query("UPDATE guest_infos SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int

    @Query("DELETE FROM guest_infos WHERE id = :id")
    suspend fun delete(id: Long)

    /** البحث الشامل — كل الصفوف بما فيها المحذوفة ناعمياً (تدقيق المدير). */
    @Query("SELECT * FROM guest_infos")
    suspend fun listAllIncludingDeleted(): List<GuestInfoEntity>

    /** صفحة بحث شامل مقيدة بالحياة + LIMIT (بند 16). */
    @Query(
        """
        SELECT * FROM guest_infos
        WHERE (:includeDeleted = 1 OR deleted_at IS NULL)
        ORDER BY id DESC
        LIMIT :limit OFFSET :offset
        """
    )
    suspend fun searchPage(includeDeleted: Boolean, limit: Int, offset: Int): List<GuestInfoEntity>
}
