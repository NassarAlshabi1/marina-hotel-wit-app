package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.RoomEntity
import kotlinx.coroutines.flow.Flow


/** عدّا إشغال مركز التقارير: مجموع ومشغولة في SQL (بند 16). */
data class RoomOccupancyCountsRow(
    val totalRooms: Int,
    val busyRooms: Int
)

@Dao
interface RoomsDao {
    @Query("SELECT * FROM rooms WHERE deleted_at IS NULL ORDER BY room_number")
    fun getAll(): Flow<List<RoomEntity>>

    @Query("SELECT * FROM rooms WHERE deleted_at IS NULL ORDER BY room_number")
    suspend fun getAllOnce(): List<RoomEntity>

    @Query("SELECT * FROM rooms WHERE id = :id")
    suspend fun getById(id: Long): RoomEntity?

    @Query("SELECT * FROM rooms WHERE room_number = :roomNumber AND deleted_at IS NULL")
    suspend fun getByNumber(roomNumber: String): RoomEntity?

    /** دفعة واحدة لغرف بأرقامها (تقارير/Telegram) بدل استعلام لكل حجز. */
    @Query(
        "SELECT * FROM rooms WHERE deleted_at IS NULL " +
            "AND room_number IN (:roomNumbers)"
    )
    suspend fun getByNumbers(roomNumbers: List<String>): List<RoomEntity>

    @Query("SELECT * FROM rooms WHERE room_number = :roomNumber")
    suspend fun getByNumberIncludingDeleted(roomNumber: String): RoomEntity?

    @Query("SELECT * FROM rooms WHERE deleted_at IS NULL AND (room_number LIKE :search ESCAPE '\' OR type LIKE :search ESCAPE '\' OR status LIKE :search ESCAPE '\') ORDER BY room_number")
    fun search(search: String): Flow<List<RoomEntity>>

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(room: RoomEntity): Long

    @Update
    suspend fun update(room: RoomEntity)

    @Query("UPDATE rooms SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int

    @Query("DELETE FROM rooms WHERE id = :id")
    suspend fun delete(id: Long)
    @Query("SELECT * FROM rooms WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): RoomEntity?

    /**
     * Targeted status update used by the Dashboard room-options dialog.
     *
     * ✅ (2026-10-06) يرفع `version` أيضاً — نظير `updateById`/`updateByNumber`
     * في `rooms_dao.dart` (`version: Value(existing.version + 1)`)، و`version`
     * هو كاسر التعادل الوحيد في قرار الـ Worker (`incomingVersionWins`).
     * والطوابع تُمرَّر بالثواني من المستودع (عقد `Time.nowEpoch`).
     */
    @Query(
        "UPDATE rooms SET status = :status, updated_at = :updatedAt, last_modified = :lastModified, version = version + 1 WHERE id = :id"
    )
    suspend fun updateStatus(id: Long, status: String, updatedAt: Long, lastModified: Long): Int

    /** البحث الشامل — كل الصفوف بما فيها المحذوفة ناعمياً (تدقيق المدير). */
    @Query("SELECT * FROM rooms")
    suspend fun listAllIncludingDeleted(): List<RoomEntity>

    /**
     * إشغال مركز التقارير بمسند StatusUtils.isRoomOccupied: استبعاد
     * حالات الاكتمال أولاً ثم حالات الإشغال، بتطبيع trim/lowercase.
     */
    @Query(
        """
        SELECT COUNT(*) AS totalRooms,
               COALESCE(SUM(CASE
                   WHEN LOWER(TRIM(REPLACE(REPLACE(status, CHAR(9), ' '), CHAR(10), ' '))) IN (
                       'مكتمل', 'مكتملة', 'completed', 'checked_out', 'checked out')
                   THEN 0
                   WHEN LOWER(TRIM(REPLACE(REPLACE(status, CHAR(9), ' '), CHAR(10), ' '))) IN (
                       'محجوزة', 'محجوز', 'مشغولة', 'occupied',
                       'محجوز temporarily', 'نشط', 'active', 'مؤقت', 'provisional')
                   THEN 1 ELSE 0 END), 0) AS busyRooms
        FROM rooms
        WHERE deleted_at IS NULL
        """
    )
    fun watchOccupancyCounts(): Flow<RoomOccupancyCountsRow>

    /** صفحة بحث شامل مقيدة بالحياة + LIMIT (بند 16). */
    @Query(
        """
        SELECT * FROM rooms
        WHERE (:includeDeleted = 1 OR deleted_at IS NULL)
        ORDER BY room_number ASC, id ASC
        LIMIT :limit OFFSET :offset
        """
    )
    suspend fun searchPage(includeDeleted: Boolean, limit: Int, offset: Int): List<RoomEntity>
}
