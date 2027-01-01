package com.marina.marina.data.repository

import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.local.dao.SyncConflictsDao
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.sync.ConflictReport
import javax.inject.Inject
import javax.inject.Singleton

/**
 * معالجة يدوية لتعارض محفوظ في `sync_conflicts` من شاشة معالجة
 * التعارضات — عبر آليات المزامنة القائمة حصراً وبهوية UUID:
 *  • اعتماد المحلي: إعادة إدراج اللقطة المحلية في outbox كتحديث
 *    بطوابع طازجة (نفس مسار تسوية LOCAL_ADOPT) فترفع في الدورة
 *    القادمة وتحسم LWW على الخادم.
 *  • اعتماد الخادم: استيعاب اللقطة الخادمية قسرياً عبر ingestor
 *    (نفس مسار اعتماد الفائز)؛ إن لم تكن الحمولة الخادمية JSON
 *    (نص خطأ) تُجلب النسخة الحالية من الخادم بالـUUID.
 *  • التجاهل: حذف سجل التعارض فقط دون مساس بالبيانات.
 * يُحذف سجل التعارض فقط بعد نجاح الإجراء فعلياً.
 */
@Singleton
class ConflictResolutionRepository @Inject constructor(
    private val syncConflictsDao: SyncConflictsDao,
    private val outboxRepository: OutboxRepository,
    private val syncIngestorRegistry: SyncIngestorRegistry,
    private val cloudflare: CloudflareSyncService
) {
    private val gson = Gson()

    suspend fun adoptLocal(entry: SyncConflictEntity): Result<Unit> = runCatching {
        val payload = decodeMap(entry.localPayload)
            ?: error("الحمولة المحلية ليست JSON قابلاً للإعادة")
        val nowSec = System.currentTimeMillis() / 1000
        val stamped = payload.toMutableMap()
        stamped.remove("id")
        stamped.remove("server_id")
        stamped["local_uuid"] = entry.uuid
        stamped["last_modified"] = nowSec
        stamped["updated_at"] = nowSec
        val version = (stamped["version"] as? Number)?.toLong() ?: 0L
        stamped["version"] = version + 1
        // قيمة enqueue جزء من العقد: -1 رفض بوابة/هوية فارغة،
        // وحذف التعارض بعده نجاح كاذب يضيّع اللقطة المحلية.
        val queuedId = outboxRepository.enqueue(
            entity = entry.targetTable,
            op = "update",
            localUuid = entry.uuid,
            payload = stamped
        )
        check(queuedId > 0L) {
            "رفضت بوابة الرفع اعتماد النسخة المحلية — بقي التعارض للمراجعة"
        }
        syncConflictsDao.delete(entry.id)
    }

    suspend fun adoptServer(entry: SyncConflictEntity): Result<Unit> = runCatching {
        val embedded = decodeMap(entry.remotePayload)
        val serverRow = embedded ?: cloudflare.fetchServerRecord(entry.targetTable, entry.uuid)
            .getOrThrow()
            ?: error("لا نسخة خادمية لهذا الصف — ربما حُذف على الخادم")
        val serverUuid = serverRow["local_uuid"] as? String
        require(serverUuid.isNullOrBlank() || serverUuid == entry.uuid) {
            "هوية النسخة الخادمية مختلفة عن التعارض — رُفض الاعتماد"
        }
        val tagged = if (serverRow["_entity"] is String) serverRow
            else serverRow + ("_entity" to entry.targetTable)
        val report = syncIngestorRegistry.ingestServerWinner(tagged)
        check(report.applied == 1 && !report.hasFailures && !report.hasDeferred) {
            "تعذر تطبيق النسخة الخادمية محلياً"
        }
        syncConflictsDao.delete(entry.id)
    }

    suspend fun dismiss(entry: SyncConflictEntity) {
        syncConflictsDao.delete(entry.id)
    }

    private fun decodeMap(json: String): Map<String, Any>? {
        if (ConflictReport.parsePayload(json) == null) return null
        val type = object : TypeToken<Map<String, Any>>() {}.type
        @Suppress("UNCHECKED_CAST")
        return runCatching { gson.fromJson<Map<String, Any>>(json, type) }.getOrNull()
            ?.mapValues { (_, value) -> value }
    }
}
