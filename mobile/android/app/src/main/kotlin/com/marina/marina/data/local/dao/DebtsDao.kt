package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.DebtEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface DebtsDao {
    // Dart debts_dao.dart l.56-63 — every list query excludes soft-deleted rows.
    @Query("SELECT * FROM debts WHERE is_settled = 0 AND deleted_at IS NULL ORDER BY date_recorded DESC")
    fun getUnsettled(): Flow<List<DebtEntity>>

    @Query("SELECT * FROM debts WHERE deleted_at IS NULL ORDER BY date_recorded DESC")
    fun getAll(): Flow<List<DebtEntity>>

    @Query("SELECT * FROM debts WHERE booking_local_id = :bookingId AND deleted_at IS NULL ORDER BY date_recorded DESC")
    fun getByBooking(bookingId: Long): Flow<List<DebtEntity>>

    /** اتحاد الربطين (booking_local_id | booking_uuid_cache) — دين مسحوب بـUUID فقط لا يختفي. */
    @Query(
        "SELECT * FROM debts WHERE deleted_at IS NULL AND " +
            "(booking_local_id = :bookingId OR " +
            "(:bookingUuid IS NOT NULL AND :bookingUuid <> '' AND booking_uuid_cache = :bookingUuid)) " +
            "ORDER BY date_recorded ASC"
    )
    suspend fun getByBookingOrUuidOnce(bookingId: Long, bookingUuid: String?): List<DebtEntity>

    @Query("SELECT * FROM debts WHERE id = :id")
    suspend fun getById(id: Long): DebtEntity?

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insert(debt: DebtEntity): Long

    @Update
    suspend fun update(debt: DebtEntity)

    @Query("UPDATE debts SET paid_amount = :paidAmount, remaining_amount = :remainingAmount, is_settled = :isSettled, payment_date = :paymentDate, updated_at = :updatedAt, last_modified = :lastModified, version = version + 1 WHERE id = :id")
    suspend fun updateSettlement(id: Long, paidAmount: Double, remainingAmount: Double, isSettled: Int, paymentDate: String, updatedAt: Long, lastModified: Long): Int

    @Query("UPDATE debts SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int
    @Query("SELECT * FROM debts WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): DebtEntity?

    /** البحث الشامل — كل الصفوف بما فيها المحذوفة ناعمياً (تدقيق المدير). */
    @Query("SELECT * FROM debts")
    suspend fun listAllIncludingDeleted(): List<DebtEntity>

    /** الديون المرتبطة محلياً والناقصة هوية الحجز العابرة للأجهزة (هجرة 0005). */
    @Query(
        "SELECT d.id AS id, d.local_uuid AS localUuid, b.local_uuid AS bookingUuid " +
            "FROM debts d JOIN bookings b ON b.id = d.booking_local_id " +
            "WHERE (d.booking_uuid_cache IS NULL OR d.booking_uuid_cache = '') " +
            "AND d.deleted_at IS NULL " +
            "AND b.local_uuid IS NOT NULL AND b.local_uuid <> ''"
    )
    suspend fun listMissingBookingUuid(): List<UuidBackfillRow>

    /** ترقيع ذاكرة الربط فقط — لا يُمس أي طابع زمني للدين نفسه. */
    @Query(
        "UPDATE debts SET booking_uuid_cache = :uuid " +
            "WHERE id = :id AND (booking_uuid_cache IS NULL OR booking_uuid_cache = '')"
    )
    suspend fun setBookingUuidCache(id: Long, uuid: String): Int

    /**
     * ربط محلي مشتق من UUID فقط (معالجة ليلية ⑥): دين يحمل
     * booking_uuid_cache بلا booking_local_id صحيح يُربط بصف الحجز
     * المحلي صاحب ذلك UUID — الرقم المحلي لا يأتي من السلك أبداً.
     */
    @Query(
        "UPDATE debts SET booking_local_id = :bookingLocalId " +
            "WHERE booking_uuid_cache = :bookingUuid " +
            "AND (booking_local_id IS NULL OR booking_local_id != :bookingLocalId)"
    )
    suspend fun relinkBookingLocalId(bookingUuid: String, bookingLocalId: Long): Int
}
