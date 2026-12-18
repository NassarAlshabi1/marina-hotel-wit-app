package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BlacklistEntriesDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.BlacklistEntry
import com.marina.marina.domain.repository.BlacklistRepository
import com.marina.marina.domain.util.BlacklistNameMatcher
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.map

@Singleton
class BlacklistRepositoryImpl @Inject constructor(
    private val dao: BlacklistEntriesDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase? = null
) : BlacklistRepository {

    override fun getActive(): Flow<List<BlacklistEntry>> =
        dao.getActive().map { list -> list.map { it.toDomain() } }

    override fun searchActive(query: String): Flow<List<BlacklistEntry>> =
        dao.searchActive("%$query%").map { list -> list.map { it.toDomain() } }

    override suspend fun getById(id: Long): BlacklistEntry? = dao.getById(id)?.toDomain()

    /**
     * محرك الأجزاء الأربعة: جزآن فأكثر تنبيه، وجزء واحد مؤشر ضعيف
     * لا يُنبَّه تلقائيًا إلا بمعلومة إضافية مطابقة (هوية أو هاتف).
     * التشابه ليس إثبات هوية ولا يمنع الحجز.
     */
    override suspend fun findBlacklistMatches(
        name: String,
        nationalId: String?,
        phone: String?
    ): List<Pair<BlacklistEntry, BlacklistNameMatcher.Result>> {
        if (name.isBlank()) return emptyList()
        val entries = dao.getActive().firstOrNull() ?: emptyList()
        return entries.map { it.toDomain() }
            .filter { it.active }
            .map { entry ->
                val extra = (!nationalId.isNullOrBlank() && entry.nationalId == nationalId) ||
                    (!phone.isNullOrBlank() && entry.phone == phone)
                entry to BlacklistNameMatcher.match(entry.name, name, extra)
            }
            .filter { it.second.matchedCount > 0 }
            .sortedByDescending { it.second.matchedCount }
    }

    override suspend fun findBlacklistMatch(name: String): BlacklistEntry? =
        findBlacklistMatches(name).firstOrNull { it.second.shouldAlert }?.first

    override suspend fun insert(entry: BlacklistEntry): Long {
        return databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val prepared = entry.copy(
                localUuid = entry.localUuid.ifBlank { UUID.randomUUID().toString() },
                createdAt = if (entry.createdAt == 0L) now else entry.createdAt,
                updatedAt = now
            )
            val id = dao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("blacklist", "insert", prepared.localUuid, prepared)
            return@databaseTransaction id

        }
    }

    override suspend fun update(entry: BlacklistEntry) {
        databaseTransaction {
            // عقد Dart `updateById`: updatedAt/lastModified = now(ثوانٍ) وversion+1.
            // كان `last_modified` يُكتب صفراً (نموذج المجال لا يحمله) ⇒ أي صف خادمي
            // يفوز على تعديلنا في «آخر كتابة تفوز» فيُطمَس صامتاً.
            val now = SyncEpochs.nowSeconds()
            val existing = dao.getById(entry.id)
            val prepared = entry.copy(updatedAt = now)
            dao.update(
                prepared.toEntity().copy(
                    localUuid = prepared.localUuid.ifBlank { existing?.localUuid.orEmpty() },
                    createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = (existing?.version ?: 1) + 1
                )
            )
            outboxRepository.enqueueObject("blacklist", "update", prepared.localUuid, prepared, baseObject = existing)

        }
    }

    override suspend fun setActive(id: Long, active: Boolean) {
        databaseTransaction {
            val current = dao.getById(id) ?: return@databaseTransaction
            val now = SyncEpochs.nowSeconds()
            val updated = current.copy(
                active = active,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = current.version + 1
            )
            dao.update(updated)
            outboxRepository.enqueueObject("blacklist", "update", updated.localUuid, updated.toDomain(), baseObject = current)

        }
    }

    override suspend fun softDelete(id: Long) {
        databaseTransaction {
            val current = dao.getById(id) ?: return@databaseTransaction
            val now = SyncEpochs.nowSeconds()
            val deleted = current.copy(
                deletedAt = now,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = current.version + 1
            )
            dao.update(deleted)
            outboxRepository.enqueueObject("blacklist", "delete", deleted.localUuid, deleted)

        }
    }

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

}
