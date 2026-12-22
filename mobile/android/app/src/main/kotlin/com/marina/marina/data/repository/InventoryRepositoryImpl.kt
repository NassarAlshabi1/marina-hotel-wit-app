package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.InventoryDao
import com.marina.marina.data.local.entity.InventoryTransactionEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.InventoryItem
import com.marina.marina.domain.model.InventoryTransaction
import com.marina.marina.domain.repository.InventoryRepository
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class InventoryRepositoryImpl @Inject constructor(
    private val inventoryDao: InventoryDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase? = null
) : InventoryRepository {

    override fun getAllItems(): Flow<List<InventoryItem>> =
        inventoryDao.getAllItems().map { entities -> entities.map { it.toDomain() } }

    override fun getTransactionsForItem(itemId: Long): Flow<List<InventoryTransaction>> =
        inventoryDao.getTransactionsForItem(itemId).map { entities -> entities.map { it.toDomain() } }

    override suspend fun addItem(item: InventoryItem): Long {
        return databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val prepared = item.copy(
                localUuid = item.localUuid.ifBlank { UUID.randomUUID().toString() },
                createdAt = if (item.createdAt == 0L) now else item.createdAt,
                updatedAt = now
            )
            val id = inventoryDao.insertItem(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("inventory_items", "insert", prepared.localUuid, prepared)
            return@databaseTransaction id

        }
    }

    override suspend fun updateItem(item: InventoryItem) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val existing = inventoryDao.getItemById(item.id)
            val prepared = item.copy(updatedAt = now)
            val updatedEntity = prepared.toEntity().copy(
                localUuid = prepared.localUuid.ifBlank { existing?.localUuid.orEmpty() },
                createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                lastModified = now,
                lastModifiedEpoch = now,
                version = (existing?.version ?: prepared.version) + 1
            )
            inventoryDao.updateItem(updatedEntity)
            outboxRepository.enqueueObject("inventory_items", "update", updatedEntity.localUuid, updatedEntity, baseObject = existing)

        }
    }

    override suspend fun softDeleteItem(id: Long) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val entity = inventoryDao.getItemById(id) ?: return@databaseTransaction
            inventoryDao.softDeleteItem(id, deletedAt = now, updatedAt = now, lastModified = now)
            val deleted = entity.toDomain().copy(deletedAt = now, updatedAt = now)
            outboxRepository.enqueueObject("inventory_items", "delete", deleted.localUuid, deleted)

        }
    }

    override suspend fun recordMovement(itemId: Long, type: String, quantity: Double, note: String?): Result<InventoryItem> {
        return try {
        databaseTransaction {
                    val item = inventoryDao.getItemById(itemId)
                        ?: return@databaseTransaction Result.failure(IllegalArgumentException("العنصر غير موجود"))

                    val newQuantity = when (type) {
                        "in" -> item.currentQuantity + quantity
                        "out" -> {
                            val updated = item.currentQuantity - quantity
                            if (updated < 0) {
                                return@databaseTransaction Result.failure(IllegalArgumentException("الكمية المصروفة أكبر من الرصيد المتوفر"))
                            }
                            updated
                        }
                        "adjustment" -> quantity
                        else -> return@databaseTransaction Result.failure(IllegalArgumentException("نوع حركة غير معروف"))
                    }

                    val nowMillis = System.currentTimeMillis()
                    val now = SyncEpochs.nowSeconds()
                    val txUuid = UUID.randomUUID().toString()
                    val tx = InventoryTransactionEntity(
                        itemId = itemId,
                        itemLocalUuid = item.localUuid.trim().takeIf { it.isNotEmpty() },
                        transactionType = type,
                        quantity = if (type == "adjustment") newQuantity else quantity,
                        balanceAfter = newQuantity,
                        note = note,
                        transactionTime = nowMillis,
                        localUuid = txUuid,
                        createdAt = now,
                        updatedAt = now,
                        lastModified = now,
                        lastModifiedEpoch = now
                    )
                    inventoryDao.insertTransactionAndUpdateBalance(tx, newQuantity)
                    outboxRepository.enqueueObject("inventory_transactions", "insert", txUuid, tx)

                    val updatedItem = inventoryDao.getItemById(itemId)
                        ?: throw IllegalStateException("تعذر تحديث الصنف")
                    outboxRepository.enqueueObject("inventory_items", "update", updatedItem.localUuid, updatedItem, baseObject = item)
                    Result.success(updatedItem.toDomain())
        }
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    override suspend fun getMovementCount(itemId: Long): Int = inventoryDao.getMovementCount(itemId)

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

}
