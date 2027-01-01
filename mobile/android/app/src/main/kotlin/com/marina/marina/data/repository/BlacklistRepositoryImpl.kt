package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.google.gson.Gson
import com.google.gson.JsonParser
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.AuditLogsDao
import com.marina.marina.data.local.dao.BlacklistEntriesDao
import com.marina.marina.data.local.entity.AuditLogEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.BlacklistAcknowledgement
import com.marina.marina.domain.model.BlacklistEntry
import com.marina.marina.domain.repository.BlacklistRepository
import com.marina.marina.domain.util.ArabicQuery
import com.marina.marina.domain.util.BlacklistContactNormalizer
import com.marina.marina.domain.util.BlacklistNameMatcher
import com.marina.marina.domain.util.HotelTimeEngine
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
    private val db: AppDatabase? = null,
    private val auditLogsDao: AuditLogsDao? = null
) : BlacklistRepository {

    override fun getActive(): Flow<List<BlacklistEntry>> =
        dao.getActive().map { list -> list.map { it.toDomain() } }

    override fun searchActive(query: String): Flow<List<BlacklistEntry>> =
        dao.searchActive("%${ArabicQuery.escapeLike(query)}%").map { list -> list.map { it.toDomain() } }

    override suspend fun getById(id: Long): BlacklistEntry? = dao.getById(id)?.toDomain()

    /**
     * فهرس معكوس بالأجزاء القانونية + الهوية/الهاتف المطبّعين
     * (فحص #9): يُبنى مرة ويُعاد بناؤه عند تغيّر بصمة السجلات
     * (عدد + مجموع updatedAt + تجزئة UUIDs)، فلا تطبيع من الصفر
     * ولا مسافة تحرير إلا على مرشحين يشاركون جزءًا/بادئة/هوية/هاتف.
     * حدّ موثّق: تقريب لقب/ثالث وحده بلا أي جزء تام ولا هوية/هاتف
     * ولا بادئة مشتركة (3 أحرف) لا يُرشَّح — وهو مؤشر ضعيف أصلًا
     * لا يصنع تنبيهًا وحده.
     */
    private class BlacklistIndex(
        val signature: Long,
        val entries: List<BlacklistEntry>,
        val byToken: Map<String, List<Int>>,
        val byPrefix: Map<String, List<Int>>,
        val byNationalId: Map<String, List<Int>>,
        val byPhone: Map<String, List<Int>>
    )

    @Volatile
    private var cachedIndex: BlacklistIndex? = null

    private fun indexFor(entries: List<BlacklistEntry>): BlacklistIndex {
        var signature = entries.size.toLong()
        for (entry in entries) {
            signature = signature * 31 + entry.updatedAt
            signature = signature * 31 + entry.localUuid.hashCode()
            signature = signature * 31 + entry.name.hashCode()
            signature = signature * 31 + (entry.nationalId?.hashCode() ?: 0)
            signature = signature * 31 + (entry.phone?.hashCode() ?: 0)
        }
        cachedIndex?.let { if (it.signature == signature) return it }
        val byToken = mutableMapOf<String, MutableList<Int>>()
        val byPrefix = mutableMapOf<String, MutableList<Int>>()
        val byNationalId = mutableMapOf<String, MutableList<Int>>()
        val byPhone = mutableMapOf<String, MutableList<Int>>()
        entries.forEachIndexed { index, entry ->
            for (part in BlacklistNameMatcher.nameParts(entry.name)) {
                byToken.getOrPut(part.canonical) { mutableListOf() } += index
                // صورة بلا «ال» أيضًا كي يُرشَّح اللقب من الطرفين.
                val loose = BlacklistNameMatcher.canonicalLoose(part.raw)
                if (loose != part.canonical) {
                    byToken.getOrPut(loose) { mutableListOf() } += index
                }
                if (part.role == BlacklistNameMatcher.Part.THIRD ||
                    part.role == BlacklistNameMatcher.Part.SURNAME
                ) {
                    if (part.canonical.length >= 3) {
                        byPrefix.getOrPut(part.canonical.take(3)) { mutableListOf() } += index
                    }
                }
            }
            BlacklistContactNormalizer.normalizeNationalId(entry.nationalId)
                .takeIf { it.length >= 4 }
                ?.let { byNationalId.getOrPut(it) { mutableListOf() } += index }
            BlacklistContactNormalizer.normalizePhone(entry.phone)
                .takeIf { it.length >= 9 }
                ?.let { byPhone.getOrPut(it) { mutableListOf() } += index }
        }
        val built = BlacklistIndex(
            signature, entries, byToken, byPrefix, byNationalId, byPhone
        )
        cachedIndex = built
        return built
    }

    /**
     * محرك الأجزاء بمواصفة المالك: هوية مطابقة = مرتفع جدًا وحدها،
     * هاتف مطابق = مرتفع على الأقل وحده (فحص #3)، ولا يُفلتر
     * تطابق الهوية/الهاتف بشرط جزء اسم. التشابه ليس إثبات هوية
     * ولا يمنع الحجز.
     */
    override suspend fun findBlacklistMatches(
        name: String,
        nationalId: String?,
        phone: String?
    ): List<Pair<BlacklistEntry, BlacklistNameMatcher.Result>> {
        val hasName = name.isNotBlank()
        val normalizedId = BlacklistContactNormalizer.normalizeNationalId(nationalId)
        val normalizedPhone = BlacklistContactNormalizer.normalizePhone(phone)
        if (!hasName && normalizedId.length < 4 && normalizedPhone.length < 9) {
            return emptyList()
        }
        val entries = (dao.getActive().firstOrNull() ?: emptyList())
            .map { it.toDomain() }
            .filter { it.active }
        if (entries.isEmpty()) return emptyList()
        val index = indexFor(entries)
        val candidateIndices = mutableSetOf<Int>()
        if (hasName) {
            for (part in BlacklistNameMatcher.nameParts(name)) {
                index.byToken[part.canonical]?.let { candidateIndices += it }
                val loose = BlacklistNameMatcher.canonicalLoose(part.raw)
                index.byToken[loose]?.let { candidateIndices += it }
                if ((part.role == BlacklistNameMatcher.Part.THIRD ||
                        part.role == BlacklistNameMatcher.Part.SURNAME) &&
                    part.canonical.length >= 3
                ) {
                    index.byPrefix[part.canonical.take(3)]
                        ?.let { candidateIndices += it }
                }
            }
        }
        if (normalizedId.length >= 4) {
            index.byNationalId[normalizedId]?.let { candidateIndices += it }
        }
        if (normalizedPhone.length >= 9) {
            index.byPhone[normalizedPhone]?.let { candidateIndices += it }
        }
        return candidateIndices
            .map { entries[it] }
            .map { entry ->
                entry to BlacklistNameMatcher.match(
                    blacklistName = entry.name,
                    bookingName = name,
                    identityMatch = BlacklistContactNormalizer.nationalIdsMatch(
                        entry.nationalId, nationalId
                    ),
                    phoneMatch = BlacklistContactNormalizer.phonesMatch(
                        entry.phone, phone
                    )
                )
            }
            .filter {
                it.second.matchedCount > 0 ||
                    it.second.identityMatch || it.second.phoneMatch
            }
            .sortedWith(
                compareByDescending<Pair<BlacklistEntry, BlacklistNameMatcher.Result>> {
                    it.second.level.ordinal
                }.thenByDescending { it.second.score }
                    .thenByDescending { it.second.matchedCount }
            )
    }

    override suspend fun findBlacklistMatch(name: String): BlacklistEntry? =
        findBlacklistMatches(name).firstOrNull { it.second.shouldAlert }?.first

    // ─── إقرارات المراجعة وإغلاق التنبيهات في audit_logs (فحصا #1 و#11) ───
    // مخزن قائم مزامَن، بلا جدول جديد ولا ترحيل: operation_type يميّز،
    // entity_uuid = bookingUuid، وnew_state JSON يحمل blacklistUuid
    // والمستوى والملخص واسم النزيل المطبّع وأعلام الهوية/الهاتف.
    // لا هوية/هاتف/سبب خام في الإقرار.

    override suspend fun findAcknowledgements(
        bookingUuid: String
    ): List<BlacklistAcknowledgement> {
        val dao = auditLogsDao ?: return emptyList()
        if (bookingUuid.isBlank()) return emptyList()
        return dao.getByOperationAndEntityUuid(ACK_OPERATION, bookingUuid)
            .mapNotNull { parseAcknowledgement(it) }
    }

    override suspend fun recordAcknowledgement(ack: BlacklistAcknowledgement) {
        require(ack.bookingUuid.isNotBlank() && ack.blacklistUuid.isNotBlank()) {
            "إقرار Blacklist يتطلب bookingUuid وblacklistUuid"
        }
        val payload = mapOf(
            "blacklist_uuid" to ack.blacklistUuid,
            "level" to ack.level.name,
            "summary" to ack.summary,
            "guest_name_normalized" to ack.guestNameNormalized,
            "identity_match" to ack.identityMatch,
            "phone_match" to ack.phoneMatch
        )
        writeAudit(
            operationType = ACK_OPERATION,
            bookingUuid = ack.bookingUuid,
            newState = Gson().toJson(payload),
            performedBy = ack.performedBy,
            timestampMillis = ack.timestampMillis
        )
    }

    override suspend fun recordAlertDismissal(
        bookingUuid: String,
        blacklistUuid: String,
        performedBy: String
    ) {
        if (bookingUuid.isBlank() || blacklistUuid.isBlank()) return
        val payload = mapOf("blacklist_uuid" to blacklistUuid)
        writeAudit(
            operationType = DISMISS_OPERATION,
            bookingUuid = bookingUuid,
            newState = Gson().toJson(payload),
            performedBy = performedBy,
            timestampMillis = System.currentTimeMillis()
        )
    }

    private suspend fun writeAudit(
        operationType: String,
        bookingUuid: String,
        newState: String,
        performedBy: String,
        timestampMillis: Long
    ) {
        val dao = auditLogsDao ?: return
        val nowMillis = if (timestampMillis > 0) timestampMillis
            else System.currentTimeMillis()
        val nowSeconds = nowMillis / 1_000L
        val uuid = UUID.randomUUID().toString()
        val entity = AuditLogEntity(
            operationType = operationType,
            action = operationType,
            entityType = "bookings",
            entityUuid = bookingUuid,
            entityId = null,
            newState = newState,
            performedBy = performedBy.ifBlank { "unknown" },
            hotelDayKey = HotelTimeEngine.hotelDayKey(nowMillis),
            timestamp = nowSeconds,
            timestampIso = HotelTimeEngine.formatIso(nowMillis),
            localUuid = uuid,
            createdAt = nowSeconds,
            updatedAt = nowSeconds,
            lastModified = nowSeconds,
            lastModifiedEpoch = nowSeconds
        )
        databaseTransaction {
            dao.insert(entity)
            outboxRepository.enqueueObject("audit_logs", "insert", uuid, entity)
        }
    }

    private fun parseAcknowledgement(
        entity: AuditLogEntity
    ): BlacklistAcknowledgement? {
        return try {
            val json = JsonParser.parseString(entity.newState ?: return null)
                .asJsonObject
            val blacklistUuid = json.get("blacklist_uuid")?.asString
                ?.takeIf { it.isNotBlank() } ?: return null
            val level = try {
                BlacklistNameMatcher.Level.valueOf(
                    json.get("level")?.asString ?: return null
                )
            } catch (_: IllegalArgumentException) {
                return null
            }
            BlacklistAcknowledgement(
                bookingUuid = entity.entityUuid,
                blacklistUuid = blacklistUuid,
                level = level,
                summary = json.get("summary")?.asString ?: "",
                guestNameNormalized =
                    json.get("guest_name_normalized")?.asString ?: "",
                identityMatch = json.get("identity_match")?.asBoolean ?: false,
                phoneMatch = json.get("phone_match")?.asBoolean ?: false,
                performedBy = entity.performedBy,
                timestampMillis = entity.timestamp * 1_000L
            )
        } catch (_: Exception) {
            null
        }
    }

    private companion object {
        const val ACK_OPERATION = "blacklist_ack"
        const val DISMISS_OPERATION = "blacklist_alert_dismissed"
    }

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
            // ✅ (مراجعة 2026-12-30) الهوية تُحل على النموذج المُعد مرة
            // واحدة: صف إرثي بلا UUID (أو استدعاء بلا UUID) يرث هوية
            // الصف القائم، وإن لم توجد تُمنح جديدة — فيصل الكيان المحلي
            // والحمولة المرفوعة بهوية واحدة. كان الصف يُكتب بالهوية
            // المحلولة بينما تُرفع الحمولة بـ"" فتُرفض خادمياً.
            val prepared = entry.copy(
                updatedAt = now,
                localUuid = entry.localUuid.ifBlank { existing?.localUuid.orEmpty() }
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
            outboxRepository.enqueueObject("blacklist", "update", prepared.localUuid, prepared, baseObject = existing)

        }
    }

    override suspend fun setActive(id: Long, active: Boolean) {
        databaseTransaction {
            val current = dao.getById(id) ?: return@databaseTransaction
            val now = SyncEpochs.nowSeconds()
            val updated = current.copy(
                localUuid = current.localUuid.ifBlank {
                    java.util.UUID.randomUUID().toString()
                },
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
            outboxRepository.enqueueObject("blacklist", "delete", deleted.localUuid, deleted)

        }
    }

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

}
