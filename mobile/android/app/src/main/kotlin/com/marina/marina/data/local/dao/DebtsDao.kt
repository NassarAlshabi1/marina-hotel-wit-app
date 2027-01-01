package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.DebtEntity
import kotlinx.coroutines.flow.Flow


/** ملخص ديون غير مسددة لمركز التقارير: COUNT/SUM في SQL (بند 16). */
data class DebtUnsettledSummaryRow(
    val debtCount: Int,
    val totalRemaining: Double
)

@Dao
interface DebtsDao {
    // Dart debts_dao.dart l.56-63 — every list query excludes soft-deleted rows.
    @Query("SELECT * FROM debts WHERE is_settled = 0 AND deleted_at IS NULL ORDER BY date_recorded DESC")
    fun getUnsettled(): Flow<List<DebtEntity>>

    @Query("SELECT * FROM debts WHERE deleted_at IS NULL ORDER BY date_recorded DESC")
    fun getAll(): Flow<List<DebtEntity>>

    @Query("SELECT * FROM debts WHERE booking_local_id = :bookingId AND deleted_at IS NULL ORDER BY date_recorded DESC")
    fun getByBooking(bookingId: Long): Flow<List<DebtEntity>>

    /** اتحاد الربطين (booking_local_id | booking_uuid_cache) — دين مسحوب بـUUID فقط لا يختفي.
     *  ترتيب FIFO حاسم (created_at ثم id): توزيع السداد وعكسه والمصالحة
     *  (الأقدم أولاً/الأحدث أخيراً) يعتمدون عليه، وdate_recorded وحده
     *  بلا حسم عند تساوي اليوم. */
    @Query(
        "SELECT * FROM debts WHERE deleted_at IS NULL AND " +
            "(booking_local_id = :bookingId OR " +
            "(:bookingUuid IS NOT NULL AND :bookingUuid <> '' AND booking_uuid_cache = :bookingUuid)) " +
            "ORDER BY created_at ASC, id ASC"
    )
    suspend fun getByBookingOrUuidOnce(bookingId: Long, bookingUuid: String?): List<DebtEntity>

    /** نسخة متدفقة باتحاد الربطين من معرّف الحجز وحده — شاشة المدفوعات
     *  لا تراقب جدول الديون كله فلا تعيد التركيب عند دين نزيل آخر. */
    @Query(
        "SELECT * FROM debts WHERE deleted_at IS NULL AND " +
            "(booking_local_id = :bookingId OR booking_uuid_cache = " +
            "(SELECT local_uuid FROM bookings WHERE id = :bookingId " +
            "AND local_uuid IS NOT NULL AND local_uuid <> '')) " +
            "ORDER BY date_recorded ASC"
    )
    fun watchByBooking(bookingId: Long): Flow<List<DebtEntity>>

    @Query("SELECT * FROM debts WHERE id = :id")
    suspend fun getById(id: Long): DebtEntity?

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(debt: DebtEntity): Long

    @Update
    suspend fun update(debt: DebtEntity)

    @Query("UPDATE debts SET paid_amount = :paidAmount, remaining_amount = :remainingAmount, is_settled = :isSettled, payment_date = :paymentDate, updated_at = :updatedAt, last_modified = :lastModified, version = version + 1 WHERE id = :id")
    suspend fun updateSettlement(id: Long, paidAmount: Double, remainingAmount: Double, isSettled: Int, paymentDate: String, updatedAt: Long, lastModified: Long): Int

    @Query("UPDATE debts SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int
    @Query("SELECT * FROM debts WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): DebtEntity?

    @Query("SELECT * FROM debts WHERE debt_uuid = :debtUuid AND deleted_at IS NULL LIMIT 1")
    suspend fun getByDebtUuid(debtUuid: String): DebtEntity?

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

    /**
     * غير المسددة بمسند التحويل حرفياً (isSettled = is_settled == 1
     * في EntityMappers، فغير المسدد is_settled <> 1) وغير المحذوفة.
     */
    @Query(
        """
        SELECT COUNT(*) AS debtCount,
               COALESCE(SUM(remaining_amount), 0.0) AS totalRemaining
        FROM debts
        WHERE deleted_at IS NULL AND is_settled <> 1
        """
    )
    fun watchUnsettledSummary(): Flow<DebtUnsettledSummaryRow>

    /**
     * مرشّحو تقرير ديون نطاق (بند 16): تاريخ دفع ضمن وسادة ‎-1/+2 يوم
     * حول النطاق أو غير ISO؛ المستدعي يحسم مفتاح اليوم الفندقي حرفياً.
     */
    @Query(
        """
        SELECT * FROM debts
        WHERE deleted_at IS NULL
          AND ((payment_date >= date(:fromHotelDay, '-1 day')
                AND payment_date < date(:toHotelDay, '+2 days'))
               OR payment_date NOT GLOB '????-??-??*')
        ORDER BY payment_date DESC
        """
    )
    suspend fun listByPaymentDateCushion(
        fromHotelDay: String,
        toHotelDay: String
    ): List<DebtEntity>

    /** صفحة بحث شامل: مرشّحو نطاق يوم فندقي بوسادة ‎-1/+2 في SQL + LIMIT؛ الخدمة تحسم المفتاح حرفياً. */
    @Query(
        """
        SELECT * FROM debts
        WHERE (:includeDeleted = 1 OR deleted_at IS NULL)
          AND (:fromDay IS NULL
               OR payment_date >= date(:fromDay, '-1 day')
               OR payment_date NOT GLOB '????-??-??*')
          AND (:toDay IS NULL
               OR payment_date < date(:toDay, '+2 days')
               OR payment_date NOT GLOB '????-??-??*')
        ORDER BY payment_date DESC, id DESC
        LIMIT :limit OFFSET :offset
        """
    )
    suspend fun searchPage(
        includeDeleted: Boolean,
        fromDay: String?,
        toDay: String?,
        limit: Int,
        offset: Int
    ): List<DebtEntity>
}
