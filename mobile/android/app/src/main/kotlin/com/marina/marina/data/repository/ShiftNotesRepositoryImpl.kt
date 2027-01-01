package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.ShiftNotesDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.ShiftNote
import com.marina.marina.domain.repository.ShiftNotesRepository
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class ShiftNotesRepositoryImpl @Inject constructor(
    private val shiftNotesDao: ShiftNotesDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase? = null
) : ShiftNotesRepository {

    override fun getAll(): Flow<List<ShiftNote>> =
        shiftNotesDao.getAll().map { entities -> entities.map { it.toDomain() } }

    override fun getUnread(): Flow<List<ShiftNote>> =
        shiftNotesDao.getUnread().map { entities -> entities.map { it.toDomain() } }

    override suspend fun insert(note: ShiftNote): Long {
        return databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val prepared = note.copy(
                localUuid = note.localUuid.ifBlank { UUID.randomUUID().toString() },
                createdAt = if (note.createdAt == 0L) now else note.createdAt
            )
            val id = shiftNotesDao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("shift_notes", "insert", prepared.localUuid, prepared)
            return@databaseTransaction id

        }
    }

    override suspend fun update(note: ShiftNote) {
        databaseTransaction {
            // عقد Dart `updateById`: updatedAt/lastModified = now(ثوانٍ) وversion+1
            // (كان `last_modified` يُكتب صفراً ⇒ صف خادمي أقدم يطمس تعديلنا).
            val now = SyncEpochs.nowSeconds()
            val existing = shiftNotesDao.getById(note.id)
            // ✅ (مراجعة 2026-12-30) الهوية تُحل على النموذج المُعد مرة
            // واحدة: صف إرثي بلا UUID (أو استدعاء بلا UUID) يرث هوية
            // الصف القائم، وإن لم توجد تُمنح جديدة — فيصل الكيان المحلي
            // والحمولة المرفوعة بهوية واحدة. كان الصف يُكتب بالهوية
            // المحلولة بينما تُرفع الحمولة بـ"" فتُرفض خادمياً.
            val prepared = note.copy(
                updatedAt = now,
                localUuid = note.localUuid.ifBlank { existing?.localUuid.orEmpty() }
                    .ifBlank { UUID.randomUUID().toString() }
            )
            shiftNotesDao.update(
                prepared.toEntity().copy(
                    createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = (existing?.version ?: prepared.version) + 1
                )
            )
            outboxRepository.enqueueObject("shift_notes", "update", prepared.localUuid, prepared, baseObject = existing)

        }
    }

    /**
     * Dart markAsRead (shift_notes_dao l.172-217): flips the flag, bumps the
     * OCC version, and enqueues an outbox update so read-state syncs across
     * devices.
     */
    override suspend fun markRead(id: Long) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val entity = shiftNotesDao.getById(id) ?: return@databaseTransaction
            val uuid = entity.localUuid.ifBlank {
                java.util.UUID.randomUUID().toString()
            }
            shiftNotesDao.markRead(id, updatedAt = now, lastModified = now)
            if (uuid != entity.localUuid) {
                shiftNotesDao.update(
                    entity.copy(
                        localUuid = uuid, isRead = 1,
                        version = entity.version + 1,
                        updatedAt = now, lastModified = now
                    )
                )
            }
            val read = entity.toDomain().copy(
                localUuid = uuid, isRead = true,
                version = entity.version + 1, updatedAt = now
            )
            outboxRepository.enqueueObject("shift_notes", "update", read.localUuid, read, baseObject = entity)

        }
    }

    /**
     * Dart delete (l.252-313): a confirmed SOFT delete that propagates to the
     * cloud — never a local-only hard DELETE.
     */
    override suspend fun delete(id: Long) {
        databaseTransaction {
            val now = SyncEpochs.nowSeconds()
            val entity = shiftNotesDao.getById(id) ?: return@databaseTransaction
            val uuid = entity.localUuid.ifBlank {
                java.util.UUID.randomUUID().toString()
            }
            shiftNotesDao.softDelete(id, deletedAt = now, updatedAt = now, lastModified = now)
            if (uuid != entity.localUuid) {
                shiftNotesDao.update(
                    entity.copy(
                        localUuid = uuid, deletedAt = now,
                        updatedAt = now, lastModified = now
                    )
                )
            }
            val deleted = entity.toDomain().copy(
                localUuid = uuid, deletedAt = now, updatedAt = now
            )
            outboxRepository.enqueueObject("shift_notes", "delete", deleted.localUuid, deleted)

        }
    }

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

}
