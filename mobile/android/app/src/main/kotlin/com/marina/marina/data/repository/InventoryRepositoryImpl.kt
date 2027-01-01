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
import kotlinx.coroutines.CancellationException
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
            val entity = prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now)
            val id = inventoryDao.insertItem(entity)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject("inventory_items", "insert", entity.localUuid, entity.copy(id = id))
            return@databaseTransaction id

        }
    }

    override suspend fun updateItem(item: InventoryItem) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val existing = inventoryDao.getItemById(item.id)
            val prepared = item.copy(updatedAt = now)
            val saved = prepared.toEntity().copy(
                localUuid = prepared.localUuid.ifBlank { existing?.localUuid.orEmpty() }
                    .ifBlank { java.util.UUID.randomUUID().toString() },
                createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                lastModified = now,
                lastModifiedEpoch = now,
                version = (existing?.version ?: prepared.version) + 1,
                syncOrigin = existing?.syncOrigin
            )
            inventoryDao.updateItem(saved)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject("inventory_items", "update", saved.localUuid, saved, baseObject = existing)

        }
    }

    override suspend fun softDeleteItem(id: Long) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val entity = inventoryDao.getItemById(id) ?: return@databaseTransaction
            val uuid = entity.localUuid.ifBlank {
                java.util.UUID.randomUUID().toString()
            }
            inventoryDao.softDeleteItem(id, deletedAt = now, updatedAt = now, lastModified = now)
            if (uuid != entity.localUuid) {
                inventoryDao.updateItem(
                    entity.copy(
                        localUuid = uuid, deletedAt = now,
                        updatedAt = now, lastModified = now
                    )
                )
            }
            // الكيان كما حُفظ بالضبط (getItemById يستبعد المحذوف فلا إعادة قراءة).
            val saved = entity.copy(
                localUuid = uuid, deletedAt = now,
                updatedAt = now, lastModified = now
            )
            outboxRepository.enqueueObject("inventory_items", "delete", saved.localUuid, saved)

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
                    val savedTx = inventoryDao.getTransactionByLocalUuid(txUuid) ?: tx
                    outboxRepository.enqueueObject("inventory_transactions", "insert", txUuid, savedTx)

                    val updatedItem = inventoryDao.getItemById(itemId)
                        ?: error("تعذر تحديث الصنف")
                    // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
                    // baseObject = الصنف قبل الحركة: الدمج الثلاثي يحتاج
                    // صورة ما قبل تعديل الرصيد، لا الحمولة وحدها.
                    outboxRepository.enqueueObject(
                        "inventory_items", "update", updatedItem.localUuid, updatedItem,
                        baseObject = item
                    )
                    Result.success(updatedItem.toDomain())
        }
        } catch (e: CancellationException) {
            throw e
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
