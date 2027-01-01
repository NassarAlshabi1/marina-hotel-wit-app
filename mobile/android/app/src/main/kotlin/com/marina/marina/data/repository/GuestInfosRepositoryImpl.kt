package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.GuestInfosDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.GuestInfo
import com.marina.marina.domain.repository.GuestInfosRepository
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.util.ArabicQuery
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class GuestInfosRepositoryImpl @Inject constructor(
    private val dao: GuestInfosDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase? = null
) : GuestInfosRepository {

    override fun getAll(): Flow<List<GuestInfo>> =
        dao.getAll().map { list -> list.map { it.toDomain() } }

    override fun search(query: String): Flow<List<GuestInfo>> =
        dao.search("%${ArabicQuery.escapeLike(query)}%").map { list -> list.map { it.toDomain() } }

    override suspend fun getByRoom(roomNumber: String): List<GuestInfo> =
        dao.getByRoom(roomNumber).map { it.toDomain() }

    override suspend fun getById(id: Long): GuestInfo? = dao.getById(id)?.toDomain()

    override suspend fun insert(guest: GuestInfo): Long {
        return databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val prepared = guest.copy(
                localUuid = guest.localUuid.ifBlank { UUID.randomUUID().toString() },
                createdAt = if (guest.createdAt == 0L) now else guest.createdAt,
                updatedAt = now
            )
            val id = dao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("guest_infos", "insert", prepared.localUuid, prepared)
            return@databaseTransaction id

        }
    }

    override suspend fun update(guest: GuestInfo) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val existing = dao.getById(guest.id)
            // ✅ (مراجعة 2026-12-30) الهوية تُحل على النموذج المُعد مرة
            // واحدة: صف إرثي بلا UUID (أو استدعاء بلا UUID) يرث هوية
            // الصف القائم، وإن لم توجد تُمنح جديدة — فيصل الكيان المحلي
            // والحمولة المرفوعة بهوية واحدة. كان الصف يُكتب بالهوية
            // المحلولة بينما تُرفع الحمولة بـ"" فتُرفض خادمياً.
            val prepared = guest.copy(
                updatedAt = now,
                localUuid = guest.localUuid.ifBlank { existing?.localUuid.orEmpty() }
                    .ifBlank { UUID.randomUUID().toString() }
            )
            dao.update(
                prepared.toEntity().copy(
                    createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = (existing?.version ?: 1) + 1
                )
            )
            outboxRepository.enqueueObject("guest_infos", "update", prepared.localUuid, prepared, baseObject = existing)

        }
    }

    override suspend fun softDelete(id: Long) {
        databaseTransaction {
            val current = dao.getById(id) ?: return@databaseTransaction
            val now = SyncEpochs.nowSeconds()
            val deleted = current.copy(
                localUuid = current.localUuid.ifBlank {
                    java.util.UUID.randomUUID().toString()
                },
                deletedAt = now,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = current.version + 1
            )
            dao.update(deleted)
            outboxRepository.enqueueObject("guest_infos", "delete", deleted.localUuid, deleted)

        }
    }

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

}
