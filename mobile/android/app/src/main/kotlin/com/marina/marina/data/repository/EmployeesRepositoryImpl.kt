package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.EmployeesDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.repository.EmployeeFinancialHistory
import com.marina.marina.domain.repository.EmployeesRepository
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class EmployeesRepositoryImpl @Inject constructor(
    private val employeesDao: EmployeesDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase? = null
) : EmployeesRepository {

    override fun getAll(): Flow<List<Employee>> =
        employeesDao.getAll().map { entities -> entities.map { it.toDomain() } }

    override suspend fun insert(employee: Employee): Long {
        return databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val prepared = employee.copy(
                localUuid = employee.localUuid.ifBlank { UUID.randomUUID().toString() },
                createdAt = if (employee.createdAt == 0L) now else employee.createdAt,
                updatedAt = now
            )
            // ✅ (مراجعة 2026-12-30) إعادة المحاولة بهوية ثابتة تعيد الصف القائم.
            employeesDao.getByLocalUuid(prepared.localUuid)?.let { existing ->
                check(existing.deletedAt == null) { "الموظف محذوف سابقاً بهذه الهوية؛ لا يمكن إعادة إنشائه" }
                return@databaseTransaction existing.id
            }
            val id = employeesDao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("employees", "insert", prepared.localUuid, prepared)
            return@databaseTransaction id

        }
    }

    override suspend fun update(employee: Employee) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val existing = employeesDao.getById(employee.id)
            // ✅ (مراجعة 2026-12-30) الهوية تُحل على النموذج المُعد مرة
            // واحدة: صف إرثي بلا UUID (أو استدعاء بلا UUID) يرث هوية
            // الصف القائم، وإن لم توجد تُمنح جديدة — فيصل الكيان المحلي
            // والحمولة المرفوعة بهوية واحدة. كان الصف يُكتب بالهوية
            // المحلولة بينما تُرفع الحمولة بـ"" فتُرفض خادمياً.
            val prepared = employee.copy(
                updatedAt = now,
                localUuid = employee.localUuid.ifBlank { existing?.localUuid.orEmpty() }
                    .ifBlank { UUID.randomUUID().toString() }
            )
            employeesDao.update(
                prepared.toEntity().copy(
                    createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = (existing?.version ?: prepared.version) + 1
                )
            )
            outboxRepository.enqueueObject("employees", "update", prepared.localUuid, prepared, baseObject = existing)

        }
    }

    /**
     * Dart terminate (employees_repository.dart l.314-350): the termination
     * TYPE is canonicalized INTO the status field (terminated / resigned /
     * laid_off), the date is a yyyy-MM-dd hotel-day date, and the change is
     * written through the outbox so it syncs to the cloud.
     */
    override suspend fun terminate(id: Long, terminationType: String, terminationDate: String, reason: String?) {
        databaseTransaction {
            val canonical = StatusUtils.canonicalEmployeeStatus(terminationType)
            val now = SyncEpochs.nowSeconds()
            employeesDao.terminate(
                id,
                status = canonical,
                terminationDate = terminationDate,
                terminationReason = reason,
                updatedAt = now,
                lastModified = now
            )
            val entity = employeesDao.getById(id) ?: return@databaseTransaction
            val uuid = entity.localUuid.ifBlank { UUID.randomUUID().toString() }
            if (uuid != entity.localUuid) {
                employeesDao.update(entity.copy(localUuid = uuid))
            }
            val terminated = entity.toDomain().copy(
                localUuid = uuid,
                status = canonical,
                terminationDate = terminationDate,
                terminationReason = reason,
                updatedAt = now
            )
            outboxRepository.enqueueObject("employees", "update", terminated.localUuid, terminated, baseObject = entity)

        }
    }

    /** Dart reactivate (employees_repository.dart l.353-383) — status `active` + clear termination fields + outbox. */
    override suspend fun reactivate(id: Long) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            employeesDao.reactivate(id, updatedAt = now, lastModified = now)
            val entity = employeesDao.getById(id) ?: return@databaseTransaction
            val uuid = entity.localUuid.ifBlank { UUID.randomUUID().toString() }
            if (uuid != entity.localUuid) {
                employeesDao.update(entity.copy(localUuid = uuid))
            }
            val reactivated = entity.toDomain().copy(
                localUuid = uuid,
                status = "active",
                terminationDate = null,
                terminationReason = null,
                updatedAt = now
            )
            outboxRepository.enqueueObject("employees", "update", reactivated.localUuid, reactivated, baseObject = entity)

        }
    }

    /** Dart delete flow (employees_list.dart l.567-650) — soft delete + outbox. */
    override suspend fun softDelete(id: Long) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val entity = employeesDao.getById(id) ?: return@databaseTransaction
            val uuid = entity.localUuid.ifBlank { UUID.randomUUID().toString() }
            employeesDao.softDelete(id, deletedAt = now, updatedAt = now, lastModified = now)
            if (uuid != entity.localUuid) {
                employeesDao.update(
                    entity.copy(
                        localUuid = uuid, deletedAt = now,
                        updatedAt = now, lastModified = now
                    )
                )
            }
            val deleted = entity.toDomain().copy(
                localUuid = uuid, deletedAt = now, updatedAt = now
            )
            outboxRepository.enqueueObject("employees", "delete", deleted.localUuid, deleted)

        }
    }

    /**
     * Dart financialHistoryCount (employees_repository.dart l.429-489) — the
     * row is missing locally => `EmployeeFinancialHistory.unknown()` parity
     * (isKnown = false, which also blocks deletion).
     */
    override suspend fun financialHistoryCount(id: Long, localUuid: String): EmployeeFinancialHistory {
        val dashless = localUuid.replace("-", "")
        val counts = employeesDao.financialHistoryCounts(id, dashless)
            ?: return EmployeeFinancialHistory(isKnown = false)
        return EmployeeFinancialHistory(
            withdrawals = counts.withdrawals,
            cycles = counts.cycles,
            payments = counts.payments,
            carryOvers = counts.carryOvers,
            expenses = counts.expenses,
            isKnown = true
        )
    }

    /** Raw lookup — includes soft-deleted rows (Dart archived-employee protection). */
    override suspend fun getByIdIncludingDeleted(id: Long): Employee? =
        employeesDao.getByIdIncludingDeleted(id)?.toDomain()

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

}
