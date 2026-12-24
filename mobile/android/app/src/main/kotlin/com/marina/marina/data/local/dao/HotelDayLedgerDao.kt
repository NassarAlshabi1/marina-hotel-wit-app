package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.HotelDayLedgerEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface HotelDayLedgerDao {
    @Query("SELECT * FROM hotel_day_ledger WHERE deleted_at IS NULL ORDER BY id DESC")
    fun getAll(): Flow<List<HotelDayLedgerEntity>>

    @Query("SELECT * FROM hotel_day_ledger WHERE deleted_at IS NULL ORDER BY id DESC")
    suspend fun getAllOnce(): List<HotelDayLedgerEntity>

    @Query("SELECT * FROM hotel_day_ledger WHERE id = :id")
    suspend fun getById(id: Long): HotelDayLedgerEntity?

    @Query("SELECT * FROM hotel_day_ledger WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): HotelDayLedgerEntity?

    /**
     * المفتاح الطبيعي لسجل اليوم الفندقي (فريد بـidx_ledger_day) — يُشمل
     * المحذوف ناعمياً حتى يُحدَّث بدل إنشاء صف ثانٍ لنفس اليوم، وتُستخدمه
     * أيضاً شبكة الاستيعاب لدمج ما يصل من الأجهزة الأخرى.
     */
    @Query("SELECT * FROM hotel_day_ledger WHERE hotel_day_key = :hotelDayKey LIMIT 1")
    suspend fun getByHotelDayKeyIncludingDeleted(hotelDayKey: String): HotelDayLedgerEntity?

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(entity: HotelDayLedgerEntity): Long

    @Update
    suspend fun update(entity: HotelDayLedgerEntity)

    @Query("UPDATE hotel_day_ledger SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int

    @Query("DELETE FROM hotel_day_ledger WHERE id = :id")
    suspend fun delete(id: Long)
}
