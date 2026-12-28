package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.SalaryWithdrawalEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface SalaryWithdrawalsDao {

    @Query("SELECT * FROM salary_withdrawals WHERE deleted_at IS NULL ORDER BY withdraw_date DESC")
    fun getAll(): Flow<List<SalaryWithdrawalEntity>>

    @Query("SELECT * FROM salary_withdrawals WHERE deleted_at IS NULL ORDER BY withdraw_date DESC")
    suspend fun getAllOnce(): List<SalaryWithdrawalEntity>

    @Query("SELECT * FROM salary_withdrawals WHERE id = :id AND deleted_at IS NULL LIMIT 1")
    suspend fun getById(id: Long): SalaryWithdrawalEntity?

    @Query("SELECT * FROM salary_withdrawals WHERE deleted_at IS NULL AND employee_id = :employeeId ORDER BY withdraw_date DESC")
    fun getByEmployee(employeeId: Long): Flow<List<SalaryWithdrawalEntity>>

    /**
     * مرشّحو يوم فندقي: مفتاح مطابق بعد trim، أو مفتاح فارغ ولحظة سحب
     * ضمن وسادة اليوم (ميلي أو ثوانٍ إرثية). مجموعة فوقية — المستدعي
     * يحسم بـresolveWithdrawalHotelDayKey حرفياً.
     */
    @Query(
        """
        SELECT * FROM salary_withdrawals
        WHERE deleted_at IS NULL
          AND (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = :hotelDayKey
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND ((withdraw_date >= :fromMillis AND withdraw_date < :toMillisExclusive)
                        OR (withdraw_date >= :fromMillis / 1000
                            AND withdraw_date < :toMillisExclusive / 1000
                            AND withdraw_date < 100000000000))))
        ORDER BY withdraw_date DESC
        """
    )
    fun getByHotelDayCandidates(
        hotelDayKey: String,
        fromMillis: Long,
        toMillisExclusive: Long
    ): Flow<List<SalaryWithdrawalEntity>>

    @Query("SELECT COALESCE(SUM(amount), 0) FROM salary_withdrawals WHERE deleted_at IS NULL AND employee_id = :employeeId")
    suspend fun getTotalForEmployee(employeeId: Long): Double

    @Query("SELECT COALESCE(SUM(amount), 0) FROM salary_withdrawals WHERE deleted_at IS NULL AND withdrawal_type = :type AND employee_id = :employeeId")
    suspend fun getTotalForEmployeeByType(employeeId: Long, type: String): Double

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(withdrawal: SalaryWithdrawalEntity): Long

    @Update
    suspend fun update(withdrawal: SalaryWithdrawalEntity)

    @Query("SELECT * FROM salary_withdrawals WHERE deleted_at IS NULL AND expense_uuid = :expenseUuid")
    suspend fun getByExpenseUuid(expenseUuid: String): List<SalaryWithdrawalEntity>

    @Query("SELECT * FROM salary_withdrawals WHERE deleted_at IS NULL AND reason = :reason LIMIT 1")
    suspend fun getByReason(reason: String): SalaryWithdrawalEntity?

    /**
     * Dart saveFromExpense/deleteByExpenseId — بحث المرجع الواسع
     * (`reason LIKE '%exp_<id>%'`) يُصفّى في Kotlin بمطابقة exp_<id>(?!\d)
     * (expense_reason_matcher.dart) — يشمل السجلات التي يحمل reason فيها
     * نصاً إضافياً حول المرجع (عقد الطريقة 2 في Dart).
     */
    @Query("SELECT * FROM salary_withdrawals WHERE deleted_at IS NULL AND reason LIKE '%' || :ref || '%'")
    suspend fun getByReasonLike(ref: String): List<SalaryWithdrawalEntity>

    @Query("UPDATE salary_withdrawals SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int

    // ✅ (2026-09-24) سحب المزامنة: إيجاد الصف المحلي بمفتاح local_uuid
    // (توجيه سجلات pull عبر _entity — عقد الـ worker).
    @Query("SELECT * FROM salary_withdrawals WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): SalaryWithdrawalEntity?

    /** البحث الشامل — كل الصفوف بما فيها المحذوفة ناعمياً (تدقيق المدير). */
    @Query("SELECT * FROM salary_withdrawals")
    suspend fun listAllIncludingDeleted(): List<SalaryWithdrawalEntity>

    /**
     * سحبيات نطاق تقرير المصروفات (بند 16) بدل كل السحبيات: مفتاح يوم
     * ضمن النطاق، أو بلا مفتاح وتاريخ سحب ضمن حدود ميلي يمرّرها
     * المستدعي بوسادة حول حدود اليوم الفندقي ثم يصفّي حرفياً.
     */
    @Query(
        """
        SELECT * FROM salary_withdrawals
        WHERE deleted_at IS NULL
          AND ((TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) >= :fromHotelDay
                AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <= :toHotelDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND ((withdraw_date >= :fromMillis AND withdraw_date < :toMillisExclusive)
                        OR (withdraw_date >= :fromMillis / 1000
                            AND withdraw_date < :toMillisExclusive / 1000
                            AND withdraw_date < 100000000000))))
        ORDER BY withdraw_date DESC
        """
    )
    suspend fun listByHotelDayRange(
        fromHotelDay: String,
        toHotelDay: String,
        fromMillis: Long,
        toMillisExclusive: Long
    ): List<SalaryWithdrawalEntity>

    /** صفحة بحث شامل مقيدة بالحياة + LIMIT؛ نطاق اليوم يُحسم حرفياً في الخدمة (بند 16). */
    @Query(
        """
        SELECT * FROM salary_withdrawals
        WHERE (:includeDeleted = 1 OR deleted_at IS NULL)
        ORDER BY withdraw_date DESC, id DESC
        LIMIT :limit OFFSET :offset
        """
    )
    suspend fun searchPage(
        includeDeleted: Boolean,
        limit: Int,
        offset: Int
    ): List<SalaryWithdrawalEntity>
}
