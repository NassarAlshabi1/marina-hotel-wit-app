package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.ExpenseEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface ExpensesDao {
    @Query("SELECT * FROM expenses WHERE deleted_at IS NULL ORDER BY date DESC")
    fun getAll(): Flow<List<ExpenseEntity>>

    @Query("SELECT * FROM expenses WHERE deleted_at IS NULL ORDER BY date DESC")
    suspend fun getAllOnce(): List<ExpenseEntity>

    @Query("SELECT * FROM expenses WHERE id = :id AND deleted_at IS NULL")
    suspend fun getById(id: Long): ExpenseEntity?

    @Query("SELECT * FROM expenses WHERE expense_type LIKE :search ESCAPE '\' AND deleted_at IS NULL ORDER BY date DESC")
    fun search(search: String): Flow<List<ExpenseEntity>>

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(expense: ExpenseEntity): Long

    @Update
    suspend fun update(expense: ExpenseEntity)

    @Query("UPDATE expenses SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int
    @Query("SELECT * FROM expenses WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): ExpenseEntity?

    /**
     * Report query ported from Dart `ExpensesDao.listFilteredByHotelDay`
     * (expenses_dao.dart:111-174): hotel-day range with a one-day lower and
     * two-day upper calendar cushion for legacy `date` values; the repository
     * resolves exact hotel-day keys. Includes optional type/search filters.
     */
    @Query(
        """
        SELECT * FROM expenses
        WHERE deleted_at IS NULL
          AND (:fromHotelDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) >= :fromHotelDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = '' AND
                   (date >= date(:fromHotelDay, '-1 day')
                    OR date NOT GLOB '????-??-??*')))
          AND (:toHotelDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <= :toHotelDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = '' AND
                   (:toHotelDayExclusive IS NULL
                    OR date < :toHotelDayExclusive
                    OR date NOT GLOB '????-??-??*')))
          AND (:expenseType IS NULL
               OR (:isSalaryType = 1 AND (expense_kind IN ('salary_advance','salary_installment','salary_withdrawal','salary_deduction','unclassified') OR (expense_kind IS NULL AND expense_type IN ('رواتب','سحب راتب','سحب من الراتب','سلفة','خصم راتب','خصم من الراتب','خصم','غياب'))))
               OR (:isSalaryType = 0 AND expense_type = :expenseType))
          AND (:excludeAdvance = 0 OR (COALESCE(expense_kind, '') != 'salary_advance' AND (expense_kind IS NOT NULL OR expense_type != 'سلفة')))
          AND (:search IS NULL
               OR description LIKE '%' || :search || '%' ESCAPE '\'
               OR expense_type LIKE '%' || :search || '%' ESCAPE '\')
        ORDER BY date DESC
        """
    )
    suspend fun listFilteredByHotelDay(
        fromHotelDay: String?,
        toHotelDay: String?,
        toHotelDayExclusive: String?,
        expenseType: String?,
        isSalaryType: Boolean,
        excludeAdvance: Boolean = false,
        search: String? = null
    ): List<ExpenseEntity>

    /** البحث الشامل — كل الصفوف بما فيها المحذوفة ناعمياً (تدقيق المدير). */
    @Query("SELECT * FROM expenses")
    suspend fun listAllIncludingDeleted(): List<ExpenseEntity>

    /** ترقيع الرابط العكسي للسحب (هجرة 0011) — لا يُمس أي طابع زمني للمصروف. */
    @Query(
        "UPDATE expenses SET withdrawal_uuid = :uuid " +
            "WHERE id = :id AND (withdrawal_uuid IS NULL OR withdrawal_uuid <> :uuid)"
    )
    suspend fun setWithdrawalUuid(id: Long, uuid: String): Int

    /**
     * مرشّحو مصروفات يوم فندقي واحد بدل SUM ببادئة التاريخ التقويمي:
     * مفتاح مخزّن مطابق بعد trim، أو مفتاح فارغ مع تاريخ ضمن وسادة
     * ‎-1/+2 يوم (حدّ 14:01) أو تاريخ غير ISO. مجموعة فوقية مقصودة —
     * المستودع يطبّق resolvePaymentHotelDayKey حرفياً بعدها فلا
     * يُحسب مصروف 09:00 صباحاً في يومه التقويمي بل الفندقي السابق.
     */
    @Query(
        """
        SELECT * FROM expenses
        WHERE deleted_at IS NULL
          AND (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = :hotelDayKey
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND ((date >= date(:hotelDayKey, '-1 day')
                         AND date < date(:hotelDayKey, '+2 days'))
                        OR date NOT GLOB '????-??-??*')))
        ORDER BY date DESC
        """
    )
    fun watchByHotelDayCandidates(hotelDayKey: String): Flow<List<ExpenseEntity>>

    /** أنواع المصروفات المميزة لقائمة تقرير المصروفات بدل تحميل الجدول (بند 16). */
    @Query("SELECT DISTINCT expense_type FROM expenses WHERE deleted_at IS NULL")
    suspend fun listDistinctExpenseTypes(): List<String>

    /** صفحة بحث شامل مقيدة: حياة/نطاق يوم فندقي في SQL + LIMIT (بند 16). */
    @Query(
        """
        SELECT * FROM expenses
        WHERE (:includeDeleted = 1 OR deleted_at IS NULL)
          AND (:fromDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) >= :fromDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND (date >= date(:fromDay, '-1 day')
                        OR date NOT GLOB '????-??-??*')))
          AND (:toDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <= :toDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND (date < date(:toDay, '+2 days')
                        OR date NOT GLOB '????-??-??*')))
        ORDER BY date DESC, id DESC
        LIMIT :limit OFFSET :offset
        """
    )
    suspend fun searchPage(
        includeDeleted: Boolean,
        fromDay: String?,
        toDay: String?,
        limit: Int,
        offset: Int
    ): List<ExpenseEntity>
}
