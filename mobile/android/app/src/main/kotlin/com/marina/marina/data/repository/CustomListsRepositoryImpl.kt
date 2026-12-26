package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.CustomListsDao
import com.marina.marina.data.local.entity.CustomListItemEntity
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.repository.CustomListsRepository
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map
import javax.inject.Inject
import javax.inject.Singleton
import java.util.UUID

/**
 * القوائم الديناميكية (أنواع المصروفات، الهويات، طرق الدفع…) — فجوة #6:
 * كانت مصممة للمزامنة (حقول BaseSync كاملة) وغير موصّلة، فتتباعد الأجهزة
 * بصمت. الآن كل إدراج/تعديل/حذف يُختم بهوية `local_uuid` (حصراً — الـ`id`
 * الرقمي محلي داخلي) ويُدرج في الـoutbox ذرّياً مع الكتابة، واسم السلك `custom_list_items`.
 * فرع الاستيعاب وقائمة SYNC_ENTITIES وجدول D1 بنفس الاسم لدى عمال آخرين.
 *
 * الحذف ناعم (قبر `deleted_at`) كسائر الجداول المتزامنة، والقراءات هنا
 * تُرشّح القبور لأن استعلامات الـDAO لا تفعل — حتى لا يظهر المحذوف في
 * شاشة الإعدادات أو في أسماء القوائم النشطة.
 */
@Singleton
class CustomListsRepositoryImpl @Inject constructor(
    private val dao: CustomListsDao,
    private val db: AppDatabase,
    private val outboxRepository: OutboxRepository
) : CustomListsRepository {

    override fun getActiveNames(listKey: String): Flow<List<String>> =
        dao.getActiveByListKey(listKey).map { entities ->
            entities.filter { it.deletedAt == null }.map { it.name }
        }

    override suspend fun getActiveNamesOnce(listKey: String): List<String> =
        dao.getActiveByListKeyOnce(listKey)
            .filter { it.deletedAt == null }
            .map { it.name }

    override suspend fun getAllByListKey(listKey: String): List<CustomListItemEntity> =
        dao.getAllByListKey(listKey).filter { it.deletedAt == null }

    override suspend fun insert(item: CustomListItemEntity): Long = db.withTransaction {
        val now = SyncEpochs.nowSeconds()
        // الفهرس الفريد (list_key, name): إدراج اسم موجود (حياً أو قبراً)
        // بـREPLACE كان يمحو الصف القديم بهويته فيبقى على الخادم يتيماً.
        // الحي يُحدَّث بهويته؛ أما إحياء القبر فبهوية UUID **جديدة**
        // وop=insert: عقد الخادم delete-wins ومسح deleted_at ممنوع
        // (#10) فإحياء بنفس الـUUID كان سيُرفض status=deleted ويُقبر
        // محلياً من جديد، وفهرس D1 الجزئي مصمم صراحة لإعادة إنشاء
        // العنصر المحذوف تحت local_uuid جديد. بقية الأجهزة تدمج
        // بالمفتاح الطبيعي (list_key, name) فلا صف ثانٍ.
        val existing = dao.getByName(item.listKey, item.name)
            ?.takeIf { item.id == 0L || item.id == it.id }
        if (existing != null) {
            val revived = existing.deletedAt != null
            val updated = existing.copy(
                sortOrder = item.sortOrder,
                isActive = item.isActive,
                isSystem = item.isSystem,
                localUuid = if (revived) UUID.randomUUID().toString()
                    else existing.localUuid.uuidOrBackfill(),
                serverId = if (revived) null else existing.serverId,
                createdAt = if (revived) now else existing.createdAt,
                updatedAt = now,
                deletedAt = null,
                lastModified = now,
                lastModifiedEpoch = now,
                version = if (revived) 1 else existing.version + 1
            )
            dao.update(updated)
            outboxRepository.enqueueObject(
                "custom_list_items",
                if (revived) "insert" else "update",
                updated.localUuid, updated, baseObject = existing
            )
            return@withTransaction updated.id
        }
        val prepared = item.copy(
            localUuid = item.localUuid.uuidOrBackfill(),
            createdAt = if (item.createdAt == 0L) now else item.createdAt,
            updatedAt = now,
            lastModified = now,
            lastModifiedEpoch = now
        )
        val id = dao.insert(prepared)
        outboxRepository.enqueueObject("custom_list_items", "insert", prepared.localUuid, prepared)
        id
    }

    override suspend fun insertAll(items: List<CustomListItemEntity>): List<Long> =
        db.withTransaction {
            // كل عنصر بمسار insert نفسه (هوية + enqueue) داخل معاملة واحدة —
            // بذور/استيراد جماعي لا يترك صفوفاً محلية بلا رفع.
            items.map { insert(it) }
        }

    override suspend fun update(item: CustomListItemEntity): Int = db.withTransaction {
        val now = SyncEpochs.nowSeconds()
        val existing = item.localUuid.takeIf { it.isNotBlank() }
            ?.let { dao.getByLocalUuid(it) }
            ?: dao.getByName(item.listKey, item.name)
        // تحديث حي فوق قبر = إحياء: هوية جديدة + insert (انظر insert).
        val revived = existing?.deletedAt != null && item.deletedAt == null
        val prepared = item.copy(
            id = existing?.id ?: item.id,
            localUuid = if (revived) UUID.randomUUID().toString()
                else item.localUuid.ifBlank { existing?.localUuid.uuidOrBackfill() },
            serverId = if (revived) null else existing?.serverId ?: item.serverId,
            createdAt = if (revived) now
                else if (item.createdAt == 0L) (existing?.createdAt ?: now) else item.createdAt,
            updatedAt = now,
            lastModified = now,
            lastModifiedEpoch = now,
            version = if (revived) 1 else (existing?.version ?: item.version) + 1,
            syncOrigin = if (revived) null else existing?.syncOrigin ?: item.syncOrigin
        )
        val rows = dao.update(prepared)
        if (rows == 0) {
            // صف غير موجود محلياً (حُذف/لم يصل بعد): يُدرج بهويته بدل
            // إرسال update لصف لا وجود له.
            dao.insert(prepared)
            outboxRepository.enqueueObject("custom_list_items", "insert", prepared.localUuid, prepared)
            return@withTransaction 1
        }
        outboxRepository.enqueueObject(
            "custom_list_items",
            if (revived) "insert" else "update",
            prepared.localUuid, prepared, baseObject = existing
        )
        rows
    }

    override suspend fun deleteById(id: Long): Int = db.withTransaction {
        // الـDAO بلا getById: يُقرأ الصف باستعلام خام داخل المعاملة نفسها
        // لبناء القبر بهويته الـUUID (لا حذف صلب يترك الصف حياً خادمياً).
        val current = readById(id) ?: return@withTransaction 0
        val now = SyncEpochs.nowSeconds()
        val deleted = current.copy(
            localUuid = current.localUuid.uuidOrBackfill(),
            isActive = false,
            deletedAt = now,
            updatedAt = now,
            lastModified = now,
            lastModifiedEpoch = now,
            version = current.version + 1
        )
        val rows = dao.update(deleted)
        if (rows > 0) {
            outboxRepository.enqueueObject("custom_list_items", "delete", deleted.localUuid, deleted)
        }
        rows
    }

    override suspend fun getByLocalUuid(localUuid: String): CustomListItemEntity? =
        dao.getByLocalUuid(localUuid)

    override suspend fun getByName(listKey: String, name: String): CustomListItemEntity? =
        dao.getByName(listKey, name)?.takeIf { it.deletedAt == null }

    private fun String?.uuidOrBackfill(): String =
        this?.takeIf { it.isNotBlank() } ?: UUID.randomUUID().toString()

    /** قراءة صف واحد بالمعرّف المحلي — تحميل داخلي فقط، الهوية UUID. */
    private fun readById(id: Long): CustomListItemEntity? =
        db.openHelper.writableDatabase
            .query("SELECT * FROM custom_list_items WHERE id = ?", arrayOf(id))
            .use { cursor ->
                if (!cursor.moveToFirst()) return null
                fun long(name: String): Long =
                    cursor.getColumnIndex(name).takeIf { it >= 0 && !cursor.isNull(it) }
                        ?.let { cursor.getLong(it) } ?: 0L
                fun longOrNull(name: String): Long? =
                    cursor.getColumnIndex(name).takeIf { it >= 0 && !cursor.isNull(it) }
                        ?.let { cursor.getLong(it) }
                fun int(name: String): Int = long(name).toInt()
                fun bool(name: String): Boolean = long(name) != 0L
                fun text(name: String): String? =
                    cursor.getColumnIndex(name).takeIf { it >= 0 && !cursor.isNull(it) }
                        ?.let { cursor.getString(it) }
                CustomListItemEntity(
                    id = long("id"),
                    listKey = text("list_key").orEmpty(),
                    name = text("name").orEmpty(),
                    sortOrder = int("sort_order"),
                    isActive = bool("is_active"),
                    isSystem = bool("is_system"),
                    localUuid = text("local_uuid").orEmpty(),
                    serverId = longOrNull("server_id")?.toInt(),
                    createdAt = long("created_at"),
                    updatedAt = long("updated_at"),
                    deletedAt = longOrNull("deleted_at"),
                    lastModified = long("last_modified"),
                    createdAtIso = text("created_at_iso"),
                    updatedAtIso = text("updated_at_iso"),
                    deletedAtIso = text("deleted_at_iso"),
                    createdAtEpoch = long("created_at_epoch"),
                    lastModifiedEpoch = long("last_modified_epoch"),
                    version = int("version").takeIf { it > 0 } ?: 1,
                    origin = text("origin") ?: "local",
                    vectorClock = text("vector_clock") ?: "{}",
                    deviceId = text("device_id").orEmpty(),
                    syncTimestamp = long("sync_timestamp"),
                    syncOrigin = text("sync_origin"),
                    idempotencyKey = text("idempotency_key")
                )
            }
}
