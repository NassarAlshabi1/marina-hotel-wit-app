package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.PriceAdjustmentEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface PriceAdjustmentsDao {
    @Query("SELECT * FROM price_adjustments WHERE deleted_at IS NULL ORDER BY id DESC")
    fun getAll(): Flow<List<PriceAdjustmentEntity>>

    @Query("SELECT * FROM price_adjustments WHERE deleted_at IS NULL ORDER BY id DESC")
    suspend fun getAllOnce(): List<PriceAdjustmentEntity>

    @Query("SELECT * FROM price_adjustments WHERE id = :id")
    suspend fun getById(id: Long): PriceAdjustmentEntity?

    @Query("SELECT * FROM price_adjustments WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): PriceAdjustmentEntity?

    @Query(
        "SELECT * FROM price_adjustments WHERE target_type = :targetType " +
            "AND target_uuid = :targetUuid AND deleted_at IS NULL " +
            "ORDER BY created_at DESC, id DESC"
    )
    suspend fun getByTarget(targetType: String, targetUuid: String): List<PriceAdjustmentEntity>

    @Query(
        "SELECT * FROM price_adjustments WHERE hotel_day_key >= :startHotelDay " +
            "AND hotel_day_key <= :endHotelDay AND deleted_at IS NULL " +
            "ORDER BY hotel_day_key ASC, created_at ASC, id ASC"
    )
    suspend fun getByHotelDayRange(
        startHotelDay: String,
        endHotelDay: String
    ): List<PriceAdjustmentEntity>

    /** آخر تغيير سعر غرفة غير معكوس — لسعر مستقبلي السريان. */
    @Query(
        "SELECT * FROM price_adjustments WHERE target_type = 'room' " +
            "AND target_uuid = :roomUuid AND is_reversed = 0 " +
            "AND deleted_at IS NULL ORDER BY created_at DESC, id DESC LIMIT 1"
    )
    suspend fun latestForRoom(roomUuid: String): PriceAdjustmentEntity?

    /** آخر تغييرات أسعار غرف كثيرة دفعة واحدة — الأحدث لكل غرفة يُختار في الذاكرة. */
    @Query(
        "SELECT * FROM price_adjustments WHERE target_type = 'room' " +
            "AND target_uuid IN (:roomUuids) AND is_reversed = 0 " +
            "AND deleted_at IS NULL ORDER BY created_at DESC, id DESC"
    )
    suspend fun latestForRooms(
        roomUuids: List<String>
    ): List<PriceAdjustmentEntity>

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(entity: PriceAdjustmentEntity): Long

    @Update
    suspend fun update(entity: PriceAdjustmentEntity)

    @Query("UPDATE price_adjustments SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int

    @Query("DELETE FROM price_adjustments WHERE id = :id")
    suspend fun delete(id: Long)
}
