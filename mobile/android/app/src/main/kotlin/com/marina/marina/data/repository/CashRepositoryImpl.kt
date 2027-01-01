package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.CashTransactionsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.CashTransaction
import com.marina.marina.domain.repository.CashRepository
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class CashRepositoryImpl @Inject constructor(
    private val dao: CashTransactionsDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase? = null
) : CashRepository {

    override fun getAll(): Flow<List<CashTransaction>> =
        dao.getAll().map { list -> list.map { it.toDomain() } }

    override fun getByType(type: String): Flow<List<CashTransaction>> =
        dao.getByType(type).map { list -> list.map { it.toDomain() } }

    override suspend fun sumByType(type: String): Double = dao.sumByType(type)

    override suspend fun insert(transaction: CashTransaction): Long {
        return databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val prepared = transaction.copy(
                localUuid = transaction.localUuid.ifBlank { UUID.randomUUID().toString() },
                createdAt = if (transaction.createdAt == 0L) now else transaction.createdAt,
                updatedAt = now
            )
            val id = dao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("cash_transactions", "insert", prepared.localUuid, prepared)
            return@databaseTransaction id

        }
    }

    override suspend fun softDelete(id: Long) {
        databaseTransaction {
            val current = dao.getById(id) ?: return@databaseTransaction
            val now = SyncEpochs.nowSeconds()
            val deleted = current.copy(
                localUuid = current.localUuid.ifBlank { UUID.randomUUID().toString() },
                deletedAt = now,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = current.version + 1
            )
            dao.update(deleted)
            outboxRepository.enqueueObject("cash_transactions", "delete", deleted.localUuid, deleted)

        }
    }

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

}
