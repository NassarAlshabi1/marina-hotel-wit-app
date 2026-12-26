package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface BookingPriceAdjustmentsDao {
    @Query("SELECT * FROM booking_price_adjustments WHERE deleted_at IS NULL ORDER BY id DESC")
    fun getAll(): Flow<List<BookingPriceAdjustmentEntity>>

    @Query("SELECT * FROM booking_price_adjustments WHERE deleted_at IS NULL ORDER BY id DESC")
    suspend fun getAllOnce(): List<BookingPriceAdjustmentEntity>

    @Query("SELECT * FROM booking_price_adjustments WHERE id = :id")
    suspend fun getById(id: Long): BookingPriceAdjustmentEntity?

    @Query("SELECT * FROM booking_price_adjustments WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): BookingPriceAdjustmentEntity?

    @Query("SELECT * FROM booking_price_adjustments WHERE booking_uuid = :bookingUuid AND is_active = 1 AND deleted_at IS NULL ORDER BY id DESC")
    suspend fun getActiveByBooking(bookingUuid: String): List<BookingPriceAdjustmentEntity>

    /**
     * نظير استعلام Dart `_fetchActiveAdjustments`: المطابقة باتحاد
     * (booking_local_id | booking_local_uuid | booking_uuid) — صفوف تعديلات
     * قديمة أو مسحوبة قد تحمل أحد روابط الأب فقط قبل حلّ بقية الروابط.
     */
    @Query(
        "SELECT * FROM booking_price_adjustments WHERE deleted_at IS NULL AND is_active = 1 AND " +
            "(booking_local_id = :bookingId OR " +
            "(:bookingUuid IS NOT NULL AND :bookingUuid != '' AND " +
            "(booking_local_uuid = :bookingUuid OR booking_uuid = :bookingUuid))) " +
            "ORDER BY id DESC"
    )
    suspend fun getActiveByBookingOrId(bookingId: Long, bookingUuid: String?): List<BookingPriceAdjustmentEntity>

    /** دفعة واحدة لتعديلات حجوزات كثيرة النشطة باتحاد روابطها. */
    @Query(
        "SELECT * FROM booking_price_adjustments WHERE deleted_at IS NULL " +
            "AND is_active = 1 AND (booking_local_id IN (:bookingIds) OR " +
            "booking_local_uuid IN (:bookingUuids) OR " +
            "booking_uuid IN (:bookingUuids)) ORDER BY id DESC"
    )
    suspend fun getActiveByBookingsOrIds(
        bookingIds: List<Long>,
        bookingUuids: List<String>
    ): List<BookingPriceAdjustmentEntity>

    /** كل التعديلات الحية (نشطة ومعطلة) لحجز — لحذفه الشامل بلا يتامى. */
    @Query(
        "SELECT * FROM booking_price_adjustments WHERE deleted_at IS NULL AND " +
            "(booking_local_id = :bookingId OR " +
            "(:bookingUuid IS NOT NULL AND :bookingUuid != '' AND " +
            "(booking_local_uuid = :bookingUuid OR booking_uuid = :bookingUuid))) " +
            "ORDER BY id ASC"
    )
    suspend fun getAllByBookingOrId(bookingId: Long, bookingUuid: String?): List<BookingPriceAdjustmentEntity>

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(entity: BookingPriceAdjustmentEntity): Long

    @Update
    suspend fun update(entity: BookingPriceAdjustmentEntity)

    @Query("UPDATE booking_price_adjustments SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int

    @Query("DELETE FROM booking_price_adjustments WHERE id = :id")
    suspend fun delete(id: Long)
}
