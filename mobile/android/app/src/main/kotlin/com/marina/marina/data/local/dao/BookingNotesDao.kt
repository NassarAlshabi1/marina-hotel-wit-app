package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.BookingNoteEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface BookingNotesDao {
    @Query("SELECT * FROM booking_notes WHERE is_active = 1 ORDER BY created_at DESC")
    fun getAll(): Flow<List<BookingNoteEntity>>

    @Query("SELECT * FROM booking_notes WHERE booking_id = :bookingId AND is_active = 1 ORDER BY created_at DESC")
    fun getByBooking(bookingId: Long): Flow<List<BookingNoteEntity>>

    /**
     * ملاحظات حجز باتحاد الربطين (booking_id المحلي أو
     * booking_uuid_cache العابر للأجهزة) وغير المحذوفة — نظير Dart
     * `watchByBooking` (deleted_at IS NULL، بلا شرط is_active) مع
     * إغلاق فجوة ملاحظة مسحوبة بـUUID فقط. لحذف الحجز/الضيف المرتبط.
     */
    @Query(
        "SELECT * FROM booking_notes WHERE deleted_at IS NULL AND " +
            "(booking_id = :bookingId OR " +
            "(:bookingUuid IS NOT NULL AND :bookingUuid <> '' AND booking_uuid_cache = :bookingUuid)) " +
            "ORDER BY created_at DESC"
    )
    suspend fun getByBookingOrUuidOnce(
        bookingId: Long,
        bookingUuid: String?
    ): List<BookingNoteEntity>

    /** حذف ناعم — نظير Dart `BookingNotesDao.softDelete` (قبر + طوابع). */
    @Query(
        "UPDATE booking_notes SET deleted_at = :deletedAt, updated_at = :updatedAt, " +
            "last_modified = :lastModified, last_modified_epoch = :lastModified, " +
            "version = version + 1 WHERE id = :id"
    )
    suspend fun softDelete(
        id: Long,
        deletedAt: Long,
        updatedAt: Long,
        lastModified: Long
    ): Int

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(note: BookingNoteEntity): Long

    @Update
    suspend fun update(note: BookingNoteEntity)

    @Query("UPDATE booking_notes SET is_active = 0, updated_at = :updatedAt WHERE id = :id")
    suspend fun deactivate(id: Long, updatedAt: Long): Int

    // ✅ (2026-09-24) سحب المزامنة: إيجاد الصف المحلي بمفتاح local_uuid
    // (توجيه سجلات pull عبر _entity — عقد الـ worker).
    @Query("SELECT * FROM booking_notes WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): BookingNoteEntity?

    /** الملاحظات الناقصة UUID حجزها — JOIN على bookings.booking_id (مفتاح محلي). */
    @Query(
        "SELECT n.id AS id, n.local_uuid AS localUuid, b.local_uuid AS bookingUuid " +
            "FROM booking_notes n JOIN bookings b ON b.id = n.booking_id " +
            "WHERE (n.booking_uuid_cache IS NULL OR n.booking_uuid_cache = '') " +
            "AND n.deleted_at IS NULL AND b.local_uuid IS NOT NULL AND b.local_uuid <> ''"
    )
    suspend fun listMissingBookingUuid(): List<UuidBackfillRow>

    /** كتابة العمود فقط — بلا لمس last_modified ولا بيانات المزامنة. */
    @Query("UPDATE booking_notes SET booking_uuid_cache = :uuid WHERE id = :id")
    suspend fun setBookingUuidCache(id: Long, uuid: String): Int
}
