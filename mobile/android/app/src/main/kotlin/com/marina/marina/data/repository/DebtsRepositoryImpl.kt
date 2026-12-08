package com.marina.marina.data.repository

import com.marina.marina.data.local.dao.DebtsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class DebtsRepositoryImpl @Inject constructor(
    private val debtsDao: DebtsDao,
    private val outboxRepository: OutboxRepository
) : DebtsRepository {

    override fun getUnsettled(): Flow<List<Debt>> =
        debtsDao.getUnsettled().map { entities -> entities.map { it.toDomain() } }

    override fun getAll(): Flow<List<Debt>> =
        debtsDao.getAll().map { entities -> entities.map { it.toDomain() } }

    override fun getByBooking(bookingId: Long): Flow<List<Debt>> =
        debtsDao.getByBooking(bookingId).map { rows -> rows.map { it.toDomain() } }

    override suspend fun getById(id: Long): Debt? =
        debtsDao.getById(id)?.toDomain()

    override suspend fun insert(debt: Debt): Long {
        val now = SyncEpochs.nowSeconds()
        val prepared = debt.copy(
            localUuid = debt.localUuid.ifBlank { UUID.randomUUID().toString() },
            createdAt = if (debt.createdAt == 0L) now else debt.createdAt,
            updatedAt = now
        )
        val id = debtsDao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
        outboxRepository.enqueueObject("debts", "insert", prepared.localUuid, prepared)
        return id
    }

    override suspend fun update(debt: Debt) {
        val now = SyncEpochs.nowSeconds()
        val existing = debtsDao.getById(debt.id)
        // Remaining is always derived: total - paid (Flutter parity)
        val remaining = (debt.totalAmount - debt.paidAmount).coerceAtLeast(0.0)
        val isSettled = remaining <= 0.0
        val prepared = debt.copy(
            updatedAt = now,
            remainingAmount = remaining,
            isSettled = isSettled,
            paymentDate = if (isSettled && debt.paymentDate.isNullOrBlank()) HotelTimeEngine.currentHotelDayKey() else debt.paymentDate
        )
        debtsDao.update(
            prepared.toEntity().copy(
                localUuid = prepared.localUuid.ifBlank { existing?.localUuid.orEmpty() },
                createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                lastModified = now,
                lastModifiedEpoch = now,
                version = (existing?.version ?: prepared.version) + 1
            )
        )
        outboxRepository.enqueueObject("debts", "update", prepared.localUuid, prepared)
    }

    /**
     * Adds a partial payment to the debt and recalculates remaining.
     * Mirrors Flutter's incremental paid amount with auto remaining.
     */
    override suspend fun addPayment(id: Long, paymentAmount: Double, paymentDate: String? = null, linkedPaymentUuid: String? = null): Long {
        val now = SyncEpochs.nowSeconds()
        val entity = debtsDao.getById(id) ?: throw IllegalArgumentException("Debt $id not found")
        val domain = entity.toDomain()
        val newPaid = domain.paidAmount + paymentAmount
        val remaining = (domain.totalAmount - newPaid).coerceAtLeast(0.0)
        val isSettled = remaining <= 0.0
        val today = HotelTimeEngine.currentHotelDayKey()
        
        val updated = domain.copy(
            paidAmount = newPaid,
            remainingAmount = remaining,
            isSettled = isSettled,
            paymentDate = paymentDate ?: (if (isSettled) today else domain.paymentDate),
            updatedAt = now
        )
        
        debtsDao.updateSettlement(
            id,
            paidAmount = newPaid,
            remainingAmount = remaining,
            isSettled = if (isSettled) 1 else 0,
            paymentDate = paymentDate ?: (if (isSettled) today else domain.paymentDate),
            updatedAt = now,
            lastModified = now
        )
        
        val updatedEntity = updated.toEntity().copy(
            localUuid = domain.localUuid,
            lastModified = now,
            lastModifiedEpoch = now,
            version = domain.version + 1
        )
        debtsDao.update(updatedEntity)
        
        outboxRepository.enqueueObject("debts", "update", updated.localUuid, updated)
        
        // Return the debt ID for linking with the payment
        return id
    }

    /**
     * Dart settle flow (debts_list l.797-846): isSettled=1, paid=total,
     * remaining=0, paymentDate=today — AND the change syncs to the cloud
     * (repo update + outbox).
     */
    override suspend fun markSettled(id: Long, paidAmount: Double) {
        val entity = debtsDao.getById(id) ?: return
        val today = HotelTimeEngine.currentHotelDayKey()
        val now = SyncEpochs.nowSeconds()
        debtsDao.updateSettlement(
            id, paidAmount = paidAmount, remainingAmount = 0.0, isSettled = 1,
            paymentDate = today, updatedAt = now, lastModified = now
        )
        val settled = entity.toDomain().copy(
            paidAmount = paidAmount,
            remainingAmount = 0.0,
            isSettled = true,
            paymentDate = today,
            updatedAt = now
        )
        outboxRepository.enqueueObject("debts", "update", settled.localUuid, settled)
    }

    override suspend fun softDelete(id: Long) {
        // Dart debts_dao l.169-180 — delete is soft AND syncs to the cloud.
        val now = SyncEpochs.nowSeconds()
        val entity = debtsDao.getById(id) ?: return
        debtsDao.softDelete(id, deletedAt = now, updatedAt = now, lastModified = now)
        val deleted = entity.toDomain().copy(deletedAt = now, updatedAt = now)
        outboxRepository.enqueueObject("debts", "delete", deleted.localUuid, deleted)
    }
}
