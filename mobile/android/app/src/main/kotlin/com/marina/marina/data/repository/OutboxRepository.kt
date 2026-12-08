package com.marina.marina.data.repository

import android.util.Log
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.local.dao.OutboxDao
import com.marina.marina.data.local.dao.SyncConflictsDao
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.PushWireContract
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.remote.WorkerPushResult
import com.marina.marina.data.sync.VectorClock
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first

/**
 * Sync-outbox queue. This is internal plumbing (not a business entity exposed
 * to the UI), so unlike the other repositories it has no domain-layer
 * interface/model — it works directly with [OutboxEntity].
 *
 * ✅ (2026-09-24) أُعيدت كتابة الدفع على عقد الـ worker الحقيقي:
 *  • دفعة واحدة POST /api/sync/push {operations:[…]} بحد 100 عملية.
 *  • بناء العملية عبر [PushWireContract] (تكافؤ buildPushOperation في
 *    Flutter sync/payload_normalizer.dart — snake_case + bool→int +
 *    حقن local_uuid + vectorClock من الحمولة + insert→create).
 *  • تصنيف الرفض (fix M4): validation_error/conflict = فشل دائم →
 *    dead-letter (markFailedPrimary) بلا إعادة دفع أبدية؛ فشل الشبكة
 *    (P0-G) يعيد الصف pending للمحاولة القادمة.
 */
@Singleton
class OutboxRepository @Inject constructor(
    private val outboxDao: OutboxDao,
    private val syncService: CloudflareSyncService,
    private val preferences: SyncPreferences,
    private val syncIngestorRegistry: SyncIngestorRegistry,
    private val syncConflictsDao: SyncConflictsDao
) {
    companion object {
        private const val WORKER_NAME = "outbox-processor"
        private const val MAX_ATTEMPTS_BEFORE_BACKOFF = 5

        // A missing parent can arrive days later. Never turn an unacknowledged
        // salary withdrawal into a dead letter merely because time/retries elapsed.
        // Explicit validation_error/conflict responses still require manual review.
        internal fun retryLimitReached(entity: String, attempts: Int): Boolean =
            entity != "salary_withdrawals" && attempts >= MAX_ATTEMPTS_BEFORE_BACKOFF
    }

    private val gson = Gson()

    fun getPending(): Flow<List<OutboxEntity>> = outboxDao.getPendingPrimary()

    fun pendingCount(): Flow<Int> = outboxDao.pendingCount()
    fun undeliveredCount(): Flow<Int> = outboxDao.undeliveredCount()

    suspend fun enqueue(entity: String, op: String, localUuid: String, payload: Map<String, Any>): Long {
        // ✅ (2026-10-06) أسماء السلك: بعض الأعمدة الخادمية تختلف تسميتها عن
        // المحلية (مثال: `inventory_items.quantity` ↔ `current_quantity`)،
        // والخادم يفلتر الأعمدة غير المعروفة — فكان الرفع يفقد قيمة الكمية
        // ونوع حركة المخزون صامتاً. النقطة هنا واحدة لكل المستودعات.
        val wirePayload = com.marina.marina.data.sync.SyncWireFields.toWire(entity, payload)
        val outbox = OutboxEntity(
            entity = entity,
            op = op,
            localUuid = localUuid,
            payload = gson.toJson(wirePayload),
            clientTs = System.currentTimeMillis(),
            // Each mutation has its own key; retries reuse this persisted row/key.
            idempotencyKey = "${entity}_${op}_${localUuid}_${UUID.randomUUID()}"
        )
        return outboxDao.insert(outbox)
    }

    /**
     * Generic helper: serializes any entity/model into an outbox payload.
     *
     * ✅ (2026-10-07) التسلسل عبر [com.marina.marina.data.sync.SyncEntityGson]
     * الواعي بظلّ الحقول: `Gson()` العادي يرمي
     * `declares multiple JSON fields named 'id'` على أي كيان يرث
     * `BaseSyncEntity` (كل كيانات Room) — فكان تسلسل الكيان الخام يفشل بصمت
     * عند المستدعي. النماذج (domain) كانت تعمل، فبقي العطل مخفياً حتى مرّرنا
     * كيان حركة المخزون.
     */
    suspend fun enqueueObject(entity: String, op: String, localUuid: String, payloadObject: Any): Long {
        val payload = com.marina.marina.data.sync.SyncEntityGson.toMap(payloadObject)
        return enqueue(entity, op, localUuid, payload)
    }

    /**
     * Drains the pending-primary queue in worker-native batches: pushes up
     * to [CloudflareConfig.PUSH_BATCH_SIZE] operations per request and
     * reconciles every per-operation result. Network failures requeue the
     * rows as pending; permanent rejections (validation_error / conflict)
     * are dead-lettered so they never retry forever.
     *
     * @return the number of rows successfully delivered in this pass.
     */
    suspend fun processPending(): Int {
        val allPending = outboxDao.getPendingPrimary().first()

        // ✅ (2026-09-25) fix BUG-B: الصفوف المتجاوزة لسقف المحاولات كانت تُفلتر
        // بصمت هنا — لا تُعاد للمحاولة ولا تُدفن، فتبقى pending للأبد (لأن
        // getPendingPrimary يعيدها) وتضخم عدّاد المعلّقات وتجمّد الدفع. الآن
        // تُدفن dead-letter (failed + completed) مثل الرفض الدائم تماماً.
        for (row in allPending) {
            if (!retryLimitReached(row.entity, row.attempts)) continue
            // ✅ P0-15: استنفاد المحاولات = تباعد صامت أيضاً؛ يُسجَّل تعارضاً
            // قابلاً للمراجعة قبل الدفن في dead-letter.
            recordConflict(row, "max_attempts", "max retry attempts reached (${row.attempts})")
            outboxDao.markFailedPrimary(row.id, "max retry attempts reached (${row.attempts})")
            outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
        }

        val pending = allPending.filter { !retryLimitReached(it.entity, it.attempts) }
        if (pending.isEmpty()) return 0

        // الدخول الكسول: أول دفعة تضمن توكن JWT خادمياً (admin/admin
        // افتراضياً من CloudflareConfig) — تكافؤ lazy init في Flutter.
        if (!syncService.ensureLoggedIn()) {
            // لا شبكة الآن — كل الصفوف تبقى pending للدورة القادمة.
            pending.forEach { row ->
                outboxDao.markProcessing(row.id, "pending", System.currentTimeMillis(), WORKER_NAME)
            }
            return 0
        }

        val deviceId = preferences.getDeviceId().orEmpty().ifEmpty { "unknown-origin" }
        var delivered = 0

        pending.chunked(CloudflareConfig.PUSH_BATCH_SIZE).forEach { batch ->
            // 1) حجز الصفوف (processing) قبل الإرسال — استرداد الانهيار
            //    يعيدها pending عند الإقلاع القادم (عقد P0-H في Flutter).
            batch.forEach { row ->
                outboxDao.markProcessing(row.id, "processing", System.currentTimeMillis(), WORKER_NAME)
            }

            val operations = batch.map { row -> PushWireContract.buildOperation(row, deviceId) }
            val response = syncService.push(operations)

            response.fold(
                onSuccess = { body ->
                    val byKey = body.results.orEmpty().associateBy { it.idempotencyKey.orEmpty() }
                    batch.forEachIndexed { index, row ->
                        val opResult = byKey[operations[index].idempotencyKey]
                            ?: body.results.orEmpty().getOrNull(index)
                        when {
                            opResult == null -> {
                                // الخادم لم يُرجع نتيجة للعملية — عوّدها pending.
                                outboxDao.markProcessing(row.id, "pending", System.currentTimeMillis(), WORKER_NAME)
                            }
                            opResult.success == true -> {
                                if (opResult.status == "deleted") {
                                    // Server delete-wins is final: stop showing
                                    // the losing local edit immediately, even
                                    // when the user chose push-only.
                                    try {
                                        syncIngestorRegistry.tombstoneLocalRecord(
                                            row.entity,
                                            row.localUuid
                                        )
                                    } catch (error: Exception) {
                                        // The authoritative tombstone will be
                                        // retried through the regular pull.
                                        Log.w(
                                            "OutboxRepository",
                                            "Could not mirror server tombstone locally",
                                            error
                                        )
                                    }
                                }
                                outboxDao.markDeliveredPrimary(row.id)
                                outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
                                delivered++
                            }
                            isPermanentRejection(opResult) -> {
                                // ✅ P0-15: Reconciliation عند الرفض الدائم.
                                // بدلاً من دفن الصف صامتاً، نجلب نسخة الخادم ونقرر:
                                // - LOCAL_ADOPT: المحلي أحدث → تحديث VC وإعادة الإرسال
                                // - SERVER_ADOPT: الخادم أحدث → اعتماد نسخة الخادم محلياً
                                // - MANUAL: تعارض متزامن → تسجيل في sync_conflicts للمراجعة
                                val action = reconcileOnRejection(row, opResult)
                                applyReconciliation(row, opResult, action)
                            }
                            else -> {
                                // خطأ مؤقت (internal_error) — عوّدها pending.
                                outboxDao.markFailedPrimary(
                                    row.id,
                                    opResult.error ?: "temporary failure"
                                )
                                outboxDao.markProcessing(row.id, "pending", System.currentTimeMillis(), WORKER_NAME)
                            }
                        }
                    }
                },
                onFailure = { error ->
                    // ✅ P0-G: خطأ شبكة (DNS/timeout/socket) — ليس رفضاً.
                    // نُعيد الصفوف لحالة pending لإعادة المحاولة لاحقاً.
                    batch.forEach { row ->
                        outboxDao.markFailedPrimary(row.id, error.message ?: "network error")
                        outboxDao.markProcessing(row.id, "pending", System.currentTimeMillis(), WORKER_NAME)
                    }
                }
            )
        }

        // Fully delivered rows can finally leave the queue.
        outboxDao.cleanupDelivered()
        return delivered
    }

    /**
     * Same drain loop for the secondary delivery target. The scaffold marks
     * rows `delivered_to_secondary = 1` by default, so this is a no-op unless
     * a second backend is configured — kept for parity with the Flutter app's
     * dual-engine outbox.
     */
    suspend fun syncOutbox(): Int {
        val pending = outboxDao.getPendingSecondary().first()
        // No secondary backend is wired yet: acknowledge everything pending so
        // rows become cleanup-eligible instead of blocking forever.
        for (row in pending) {
            outboxDao.markDeliveredSecondary(row.id)
        }
        outboxDao.cleanupDelivered()
        return 0
    }

    /**
     * ✅ (2026-09-25) استرداد الانهيار (عقد P0-H): إعادة صفوف processing
     * المعلقة إلى pending — يستدعيه [AutoSyncEngine] عند إقلاع التطبيق.
     * بدونه أي انهيار أثناء الدفع يترك الصفوف محجوزة للأبد (getPendingPrimary
     * لا يعيد إلا pending) فتضيع كتابات المستخدم من المزامنة نهائياً.
     */
    suspend fun recoverStaleProcessing(): Int = outboxDao.recoverStaleProcessing()

    /**
     * Dead-letter rows for manual review/retry.
     * These are local-origin rows that exhausted retries or got permanent rejections.
     */
    fun getDeadLetter(): Flow<List<OutboxEntity>> = outboxDao.getDeadLetterPrimary()

    /** Retry a dead-letter row by resetting it to pending for re-push. */
    suspend fun retryDeadLetter(id: Long): Int = outboxDao.retryDeadLetter(id)

    /** الرفض الدائم (dead-letter) — fix M4: يُعاد للمحاولة بلا فائدة. */
    private fun isPermanentRejection(result: WorkerPushResult): Boolean {
        return result.success != true &&
            (result.status == "validation_error" || result.status == "conflict")
    }

    /**
     * ✅ P0-15: Reconciliation عند رفض الخادم (validation_error/conflict).
     *
     * يجلب صف الخادم الحالي، يقارنه مع الحمولة المحلية، ويقرر:
     * - LOCAL_ADOPT: المحلي أحدث → يُحدث vector_clock ويُعاد إرساله
     * - SERVER_ADOPT: الخادم أحدث → يُحدث الصف المحلي ليوافق الخادم
     * - MANUAL: تعارض متزامن حقيقي → يبقى في sync_conflicts للمراجعة اليدوية
     */
    private suspend fun reconcileOnRejection(
        row: OutboxEntity,
        opResult: WorkerPushResult
    ): ReconciliationAction {
        // 1) جلب صف الخادم الحالي
        val serverResult = syncService.fetchServerRecord(row.entity, row.localUuid)
        if (serverResult.isFailure) {
            Log.w("OutboxRepository", "Reconciliation: failed to fetch server record for ${row.entity}/${row.localUuid}", serverResult.exceptionOrNull())
            return ReconciliationAction.MANUAL
        }
        val serverRecord = serverResult.getOrNull() ?: return ReconciliationAction.MANUAL // محذوف على الخادم

        // 2) تحليل الساعات المتجهة
        val localPayload = PushWireContract.decodePayload(row.payload)
        val localVc = (localPayload["vector_clock"] as? String) ?: VectorClock.EMPTY
        val serverVc = (serverRecord["vector_clock"] as? String) ?: VectorClock.EMPTY

        // 3) قرار التسوية
        if (VectorClock.dominates(localVc, serverVc)) {
            // المحلي يهيمن → تحديث vector_clock وإعادة الدفع
            return ReconciliationAction.LOCAL_ADOPT
        } else if (VectorClock.dominates(serverVc, localVc)) {
            // الخادم يهيمن → اعتماد نسخة الخادم محلياً
            return ReconciliationAction.SERVER_ADOPT
        } else if (VectorClock.isConcurrent(localVc, serverVc)) {
            // تعارض متزامن حقيقي → مراجعة يدوية
            return ReconciliationAction.MANUAL
        } else {
            // ساعات متساوية أو غير قابلة للمقارنة → خيار آمن: يدوي
            return ReconciliationAction.MANUAL
        }
    }

    /**
     * يطبق قرار التسوية.
     */
    private suspend fun applyReconciliation(
        row: OutboxEntity,
        opResult: WorkerPushResult,
        action: ReconciliationAction
    ) {
        when (action) {
            ReconciliationAction.LOCAL_ADOPT -> {
                // تحديث vector_clock في صف outbox وإعادته pending
                val updatedPayload = PushWireContract.decodePayload(row.payload).toMutableMap()
                val deviceId = preferences.getDeviceId().orEmpty().ifEmpty { "unknown-origin" }
                val newVc = VectorClock.bump(updatedPayload["vector_clock"] as? String, deviceId)
                updatedPayload["vector_clock"] = newVc
                val newRow = row.copy(
                    payload = Gson().toJson(updatedPayload),
                    primaryAttempts = 0, // إعادة تعيين المحاولات
                    primaryLastError = null
                )
                outboxDao.update(newRow)
                outboxDao.markProcessing(row.id, "pending", System.currentTimeMillis(), WORKER_NAME)
                Log.i("OutboxRepository", "Reconciliation: LOCAL_ADOPT for ${row.entity}/${row.localUuid}, bumped VC, re-queued")
            }
            ReconciliationAction.SERVER_ADOPT -> {
                // تطبيق نسخة الخادم على الصف المحلي (عبر المستوعب المناسب)
                // ثم تمييز outbox كـ delivered (لأن الخادم يملك الحقيقة)
                val serverResult = syncService.fetchServerRecord(row.entity, row.localUuid)
                if (serverResult.isSuccess) {
                    val serverRecord = serverResult.getOrNull()
                    if (serverRecord != null) {
                        // إضافة _entity للمستوعب
                        val ingestRecord = serverRecord.toMutableMap()
                        ingestRecord["_entity"] = row.entity
                        try {
                            syncIngestorRegistry.ingestPage(listOf(ingestRecord))
                            outboxDao.markDeliveredPrimary(row.id)
                            outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
                            Log.i("OutboxRepository", "Reconciliation: SERVER_ADOPT for ${row.entity}/${row.localUuid}, local updated from server")
                        } catch (e: Exception) {
                            Log.w("OutboxRepository", "Reconciliation: failed to ingest server record", e)
                            // فشل التطبيق → يدوي
                            recordConflict(row, opResult.status ?: "conflict", "SERVER_ADOPT ingest failed: ${e.message}")
                            outboxDao.markFailedPrimary(row.id, "SERVER_ADOPT ingest failed: ${e.message}")
                            outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
                        }
                    }
                }
            }
            ReconciliationAction.MANUAL -> {
                // تسجيل في sync_conflicts للمراجعة اليدوية (السلوك الحالي المحسّن)
                val errorText = "${opResult.status}: ${opResult.error ?: "rejected"}"
                recordConflict(row, opResult.status ?: "rejected", errorText)
                outboxDao.markFailedPrimary(row.id, errorText)
                outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
                Log.i("OutboxRepository", "Reconciliation: MANUAL for ${row.entity}/${row.localUuid}, logged to sync_conflicts")
            }
        }
    }

    /** إجراءات التسوية الممكنة. */
    private enum class ReconciliationAction {
        LOCAL_ADOPT,   // المحلي أحدث → إعادة إرسال
        SERVER_ADOPT,  // الخادم أحدث → تحديث المحلي
        MANUAL         // تعارض حقيقي → مراجعة يدوية
    }

    /**
     * ✅ P0-15: يسجّل رفضاً خادمياً دائماً كتعارض قابل للمراجعة.
     *
     * قبل الإصلاح كان الرفض يذهب إلى dead-letter فقط: يبقى الصف المحلي
     * بقيمه القديمة، ولا يعرف المستخدم أن السحابة رفضت التعديل، ويستمر
     * التطبيق في عرض بيانات لا وجود لها على D1 (تباعد صامت). الآن يُكتب
     * صف في `sync_conflicts` (حمولة محلية + خطأ الخادم) فيظهر في شاشة
     * تعارضات/تشخيص المزامنة.
     */
    private suspend fun recordConflict(row: OutboxEntity, status: String, errorText: String) {
        runCatching {
            syncConflictsDao.insert(
                SyncConflictEntity(
                    logId = row.id,
                    targetTable = row.entity,
                    uuid = row.localUuid,
                    resolution = "dead_letter:$status",
                    localPayload = row.payload,
                    remotePayload = errorText.take(2_000),
                    createdAt = com.marina.marina.domain.util.HotelTimeEngine
                        .formatIso(System.currentTimeMillis())
                )
            )
        }.onFailure {
            Log.w("OutboxRepository", "Could not record sync conflict", it)
        }
    }
}
