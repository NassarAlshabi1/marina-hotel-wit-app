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

    @Query("SELECT * FROM expenses WHERE expense_type LIKE :search AND deleted_at IS NULL ORDER BY date DESC")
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
     * Live total of expenses for a hotel day, ported 1:1 from the Flutter
     * app's expenses repo. Legacy rows without `hotel_day_key` fall back to
     * matching `date LIKE 'yyyy-MM-dd%'`. Salary-advance cash-outs count as
     * today's expenses (same contract as the Flutter `todayExpensesProvider`).
     */
    @Query(
        """
        SELECT COALESCE(SUM(amount), 0.0) FROM expenses
        WHERE deleted_at IS NULL
          AND (hotel_day_key = :hotelDayKey
               OR (hotel_day_key IS NULL AND date LIKE :hotelDayKeyPrefix))
        """
    )
    fun watchTotalByHotelDayKey(hotelDayKey: String, hotelDayKeyPrefix: String): Flow<Double>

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
               OR hotel_day_key IS NOT NULL AND hotel_day_key >= :fromHotelDay
               OR (hotel_day_key IS NULL AND
                   (date >= date(:fromHotelDay, '-1 day')
                    OR date NOT GLOB '????-??-??*')))
          AND (:toHotelDay IS NULL
               OR hotel_day_key IS NOT NULL AND hotel_day_key <= :toHotelDay
               OR (hotel_day_key IS NULL AND
                   (:toHotelDayExclusive IS NULL
                    OR date < :toHotelDayExclusive
                    OR date NOT GLOB '????-??-??*')))
          AND (:expenseType IS NULL
               OR (:isSalaryType = 1 AND (expense_kind IN ('salary_advance','salary_installment','salary_withdrawal','salary_deduction','unclassified') OR (expense_kind IS NULL AND expense_type IN ('رواتب','سحب راتب','سحب من الراتب','سلفة','خصم راتب','خصم من الراتب','خصم','غياب'))))
               OR (:isSalaryType = 0 AND expense_type = :expenseType))
          AND (:excludeAdvance = 0 OR (COALESCE(expense_kind, '') != 'salary_advance' AND (expense_kind IS NOT NULL OR expense_type != 'سلفة')))
          AND (:search IS NULL
               OR description LIKE '%' || :search || '%'
               OR expense_type LIKE '%' || :search || '%')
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
     * مجموع مصروفات يوم المالية SUM في SQL (بند 7/16) بمسند شاشة
     * المالية حرفياً: مفتاح مطابق، أو مفتاح NULL/فارغ وتاريخ يبدأ
     * بالمفتاح. يختلف عن watchTotalByHotelDayKey الذي لا يقبل المفتاح
     * الفارغ '' — لا يُستبدل أحدهما بالآخر.
     */
    @Query(
        """
        SELECT COALESCE(SUM(amount), 0.0) FROM expenses
        WHERE deleted_at IS NULL
          AND (hotel_day_key = :hotelDayKey
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND date LIKE :hotelDayKeyPrefix))
        """
    )
    fun watchFinanceTotalByHotelDayKey(hotelDayKey: String, hotelDayKeyPrefix: String): Flow<Double>

    /** أنواع المصروفات المميزة لقائمة تقرير المصروفات بدل تحميل الجدول (بند 16). */
    @Query("SELECT DISTINCT expense_type FROM expenses WHERE deleted_at IS NULL")
    suspend fun listDistinctExpenseTypes(): List<String>

    /** صفحة بحث شامل مقيدة: حياة/نطاق يوم فندقي في SQL + LIMIT (بند 16). */
    @Query(
        """
        SELECT * FROM expenses
        WHERE (:includeDeleted = 1 OR deleted_at IS NULL)
          AND (:fromDay IS NULL
               OR (hotel_day_key IS NOT NULL AND hotel_day_key >= :fromDay)
               OR (hotel_day_key IS NULL AND date >= :fromDay))
          AND (:toDay IS NULL
               OR (hotel_day_key IS NOT NULL AND hotel_day_key <= :toDay)
               OR (hotel_day_key IS NULL AND date <= :toDay))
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
