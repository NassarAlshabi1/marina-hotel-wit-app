package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.EmployeeEntity
import kotlinx.coroutines.flow.Flow

/** Row of the Dart `financialHistoryCount` query (employees_repository.dart l.429-489). */
data class EmployeeFinancialHistoryCounts(
    val withdrawals: Int,
    val cycles: Int,
    val payments: Int,
    val carryOvers: Int,
    val expenses: Int
)


/** رابط موظف خفيف (id/UUID/اسم) لتقارير وبحث بدل كل أعمدة الموظفين (بند 16). */
data class EmployeeLinkRow(
    val id: Long,
    val localUuid: String,
    val name: String
)

@Dao
interface EmployeesDao {
    @Query("SELECT * FROM employees WHERE deleted_at IS NULL ORDER BY name")
    fun getAll(): Flow<List<EmployeeEntity>>

    @Query("SELECT * FROM employees WHERE deleted_at IS NULL ORDER BY name")
    suspend fun getAllOnce(): List<EmployeeEntity>

    @Query("SELECT * FROM employees WHERE id = :id AND deleted_at IS NULL")
    suspend fun getById(id: Long): EmployeeEntity?

    /** Include archived employees when resolving immutable financial history. */
    @Query("SELECT * FROM employees WHERE id = :id")
    suspend fun getByIdIncludingDeleted(id: Long): EmployeeEntity?

    @Query("SELECT * FROM employees WHERE name LIKE :search ESCAPE '\' AND deleted_at IS NULL ORDER BY name")
    fun search(search: String): Flow<List<EmployeeEntity>>

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(employee: EmployeeEntity): Long

    @Update
    suspend fun update(employee: EmployeeEntity)

    @Query("UPDATE employees SET status = :status, termination_date = :terminationDate, termination_reason = :terminationReason, updated_at = :updatedAt, last_modified = :lastModified, version = version + 1 WHERE id = :id")
    suspend fun terminate(id: Long, status: String, terminationDate: String?, terminationReason: String?, updatedAt: Long, lastModified: Long): Int

    @Query("UPDATE employees SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int
    @Query("SELECT * FROM employees WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): EmployeeEntity?

    @Query("SELECT * FROM employees WHERE LOWER(local_uuid) = LOWER(:localUuid) ORDER BY id ASC")
    suspend fun getByLocalUuidCandidates(localUuid: String): List<EmployeeEntity>

    /**
     * Dart `EmployeesRepository.reactivate` (employees_repository.dart
     * l.353-383): status -> `active`, termination date/reason cleared.
     */
    @Query(
        "UPDATE employees SET status = 'active', termination_date = NULL, " +
            "termination_reason = NULL, updated_at = :updatedAt, " +
            "last_modified = :lastModified, version = version + 1 WHERE id = :id"
    )
    suspend fun reactivate(id: Long, updatedAt: Long, lastModified: Long): Int

    /**
     * Dart `financialHistoryCount` (employees_repository.dart l.429-489) —
     * count the employee's financial history across the five linked tables
     * before a delete: employee_uuid (dash-insensitive) first, then the
     * numeric id fallback, exactly like the Flutter contract.
     */
    @Query(
        """
        SELECT
        (SELECT COUNT(*) FROM salary_withdrawals w WHERE
           (w.employee_uuid IS NOT NULL AND LOWER(REPLACE(w.employee_uuid, '-', '')) = LOWER(:dashlessUuid))
         OR (w.employee_uuid IS NULL AND w.employee_id = :id)) AS withdrawals,
        (SELECT COUNT(*) FROM salary_cycles c WHERE
           (c.employee_uuid IS NOT NULL AND LOWER(REPLACE(c.employee_uuid, '-', '')) = LOWER(:dashlessUuid))
         OR (c.employee_uuid IS NULL AND c.employee_id = :id)) AS cycles,
        (SELECT COUNT(*) FROM salary_payments p WHERE
           p.employee_uuid IS NOT NULL
           AND LOWER(REPLACE(p.employee_uuid, '-', '')) = LOWER(:dashlessUuid)) AS payments,
        (SELECT COUNT(*) FROM salary_carry_over_logs k WHERE
           (k.employee_uuid IS NOT NULL AND LOWER(REPLACE(k.employee_uuid, '-', '')) = LOWER(:dashlessUuid))
         OR (k.employee_uuid IS NULL AND k.employee_id = :id)) AS carryOvers,
        (SELECT COUNT(*) FROM expenses x WHERE
           (x.employee_uuid IS NOT NULL AND LOWER(REPLACE(x.employee_uuid, '-', '')) = LOWER(:dashlessUuid))
         OR (x.employee_uuid IS NULL AND x.related_id = :id
             AND TRIM(x.expense_type) IN ('سحب راتب','رواتب','سحب من الراتب','سلفة','خصم من الراتب','خصم راتب','خصم','غياب','employee'))) AS expenses
        FROM employees WHERE id = :id
        """
    )
    suspend fun financialHistoryCounts(id: Long, dashlessUuid: String): EmployeeFinancialHistoryCounts?

    /** البحث الشامل — كل الصفوف بما فيها المحذوفة ناعمياً (تدقيق المدير). */
    @Query("SELECT * FROM employees")
    suspend fun listAllIncludingDeleted(): List<EmployeeEntity>

    /** Candidate lookup for legacy server_id references. Callers must reject ambiguity. */
    @Query("SELECT * FROM employees WHERE server_id = :serverId ORDER BY id ASC")
    suspend fun getByServerIdCandidates(serverId: Long): List<EmployeeEntity>

    @Query(
        """
        SELECT * FROM employees WHERE server_id = :serverId
        ORDER BY deleted_at ASC, id ASC LIMIT 1
        """
    )
    suspend fun getByServerIdIncludingDeleted(serverId: Long): EmployeeEntity?

    /** روابط موظفين أحياء لتقرير المصروفات (حلّ UUID/id دون تحميل الجدول كاملاً). */
    @Query(
        "SELECT id AS id, local_uuid AS localUuid, name AS name " +
            "FROM employees WHERE deleted_at IS NULL"
    )
    suspend fun listEmployeeLinks(): List<EmployeeLinkRow>

    /** أسماء كل الموظفين بما فيهم المحذوفون لمطابقة سحبيات البحث الشامل. */
    @Query("SELECT id AS id, local_uuid AS localUuid, name AS name FROM employees")
    suspend fun listEmployeeLinksIncludingDeleted(): List<EmployeeLinkRow>

    /** صفحة بحث شامل مقيدة بالحياة + LIMIT (بند 16). */
    @Query(
        """
        SELECT * FROM employees
        WHERE (:includeDeleted = 1 OR deleted_at IS NULL)
        ORDER BY name ASC, id ASC
        LIMIT :limit OFFSET :offset
        """
    )
    suspend fun searchPage(includeDeleted: Boolean, limit: Int, offset: Int): List<EmployeeEntity>
}
