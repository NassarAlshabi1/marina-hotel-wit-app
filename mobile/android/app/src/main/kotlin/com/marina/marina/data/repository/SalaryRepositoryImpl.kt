package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.EmployeesDao
import com.marina.marina.data.local.dao.SalaryCarryOverLogsDao
import com.marina.marina.data.local.dao.SalaryCyclesDao
import com.marina.marina.data.local.dao.SalaryPaymentsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.SalaryCarryOverLog
import com.marina.marina.domain.model.SalaryCycle
import com.marina.marina.domain.model.SalaryPayment
import com.marina.marina.domain.repository.SalaryRepository
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class SalaryRepositoryImpl @Inject constructor(
    private val employeesDao: EmployeesDao,
    private val cyclesDao: SalaryCyclesDao,
    private val paymentsDao: SalaryPaymentsDao,
    private val carryOverDao: SalaryCarryOverLogsDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase? = null
) : SalaryRepository {

    override fun getCycles(employeeId: Long): Flow<List<SalaryCycle>> =
        cyclesDao.getAll().map { list -> list.filter { it.employeeId == employeeId }.map { it.toDomain() } }

    override suspend fun getCycleByKey(cycleKey: String): SalaryCycle? =
        cyclesDao.getByKey(cycleKey)?.toDomain()

    override suspend fun insertCycle(cycle: SalaryCycle): Long {
        return databaseTransaction {
            val employee = employeesDao.getByIdIncludingDeleted(cycle.employeeId)
                ?: throw IllegalArgumentException("لا يمكن إنشاء دورة راتب لموظف غير موجود")
            val employeeUuid = employee.localUuid.trim()
            require(employeeUuid.isNotEmpty()) { "لا يمكن مزامنة دورة راتب بلا employee_uuid" }
            val now = SyncEpochs.nowSeconds()
            val prepared = cycle.copy(
                employeeUuid = employeeUuid,
                localUuid = cycle.localUuid.ifBlank { UUID.randomUUID().toString() },
                createdAt = if (cycle.createdAt == 0L) now else cycle.createdAt,
                updatedAt = now,
                remainingAmount = cycle.expectedAmount - cycle.actualPaid
            )
            val id = cyclesDao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("salary_cycles", "insert", prepared.localUuid, prepared)
            return@databaseTransaction id

        }
    }

    override suspend fun updateCycle(cycle: SalaryCycle) {
        databaseTransaction {
            val employee = employeesDao.getByIdIncludingDeleted(cycle.employeeId)
                ?: throw IllegalArgumentException("لا يمكن تحديث دورة راتب لموظف غير موجود")
            val employeeUuid = employee.localUuid.trim()
            require(employeeUuid.isNotEmpty()) { "لا يمكن مزامنة دورة راتب بلا employee_uuid" }
            val now = SyncEpochs.nowSeconds()
            val existing = cyclesDao.getById(cycle.id)
            // ✅ (مراجعة 2026-12-30) الهوية تُحل على النموذج المُعد مرة
            // واحدة: صف إرثي بلا UUID (أو استدعاء بلا UUID) يرث هوية
            // الصف القائم، وإن لم توجد تُمنح جديدة — فيصل الكيان المحلي
            // والحمولة المرفوعة بهوية واحدة. كان الصف يُكتب بالهوية
            // المحلولة بينما تُرفع الحمولة بـ"" فتُرفض خادمياً.
            val prepared = cycle.copy(
                employeeUuid = employeeUuid,
                updatedAt = now,
                remainingAmount = cycle.expectedAmount - cycle.actualPaid,
                localUuid = cycle.localUuid.ifBlank { existing?.localUuid.orEmpty() }
                    .ifBlank { UUID.randomUUID().toString() }
            )
            cyclesDao.update(
                prepared.toEntity().copy(
                    createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = (existing?.version ?: 1) + 1
                )
            )
            outboxRepository.enqueueObject("salary_cycles", "update", prepared.localUuid, prepared, baseObject = existing)

        }
    }

    override suspend fun getPayments(cycleId: Long): List<SalaryPayment> =
        paymentsDao.getByCycle(cycleId).map { it.toDomain() }

    override suspend fun insertPayment(payment: SalaryPayment): Long {
        return databaseTransaction {
            val cycle = cyclesDao.getById(payment.cycleId)
                ?: throw IllegalArgumentException("لا يمكن تسجيل دفعة لدورة راتب غير موجودة")
            val cycleUuid = cycle.localUuid.trim()
            require(cycleUuid.isNotEmpty()) { "لا يمكن مزامنة دفعة بلا cycle_uuid" }
            val employeeUuid = cycle.employeeUuid?.trim()?.takeIf { it.isNotEmpty() }
                ?: employeesDao.getByIdIncludingDeleted(cycle.employeeId)?.localUuid?.trim()?.takeIf { it.isNotEmpty() }
                ?: throw IllegalArgumentException("لا يمكن مزامنة دفعة لدورة بلا employee_uuid")
            val now = SyncEpochs.nowSeconds()
            val prepared = payment.copy(
                cycleUuid = cycleUuid,
                employeeUuid = employeeUuid,
                localUuid = payment.localUuid.ifBlank { UUID.randomUUID().toString() },
                createdAt = if (payment.createdAt == 0L) now else payment.createdAt
            )
            val id = paymentsDao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("salary_payments", "insert", prepared.localUuid, prepared)
            return@databaseTransaction id

        }
    }

    override suspend fun carryOver(
        employeeId: Long,
        amount: Double,
        fromCycle: String,
        toCycle: String,
        reason: String,
        performedBy: String?
    ): Long {
        return databaseTransaction {
            val employee = employeesDao.getByIdIncludingDeleted(employeeId)
                ?: throw IllegalArgumentException("لا يمكن ترحيل رصيد لموظف غير موجود")
            val employeeUuid = employee.localUuid.trim()
            require(employeeUuid.isNotEmpty()) { "لا يمكن مزامنة ترحيل رصيد بلا employee_uuid" }
            val now = SyncEpochs.nowSeconds()
            val log = SalaryCarryOverLog(
                employeeId = employeeId,
                employeeUuid = employeeUuid,
                amount = amount,
                previousCycleStart = fromCycle,
                previousCycleEnd = fromCycle,
                newCycleStart = toCycle,
                newCycleEnd = toCycle,
                reason = reason,
                carriedAt = now,
                localUuid = UUID.randomUUID().toString()
            )
            val id = carryOverDao.insert(log.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("salary_carry_over_logs", "insert", log.localUuid, log)
            return@databaseTransaction id

        }
    }

    override suspend fun getCarryOverLogs(employeeId: Long): List<SalaryCarryOverLog> =
        carryOverDao.getAllOnce().filter { it.employeeId == employeeId }.map { it.toDomain() }

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

}
