package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.OutboxEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface OutboxDao {
    @Query("SELECT * FROM outbox WHERE processing_status = 'pending' AND delivered_to_primary = 0 ORDER BY client_ts ASC, id ASC")
    fun getPendingPrimary(): Flow<List<OutboxEntity>>

    @Query("SELECT * FROM outbox WHERE processing_status = 'pending' AND delivered_to_secondary = 0 ORDER BY client_ts ASC, id ASC")
    fun getPendingSecondary(): Flow<List<OutboxEntity>>

    @Query("SELECT * FROM outbox WHERE id = :id")
    suspend fun getById(id: Long): OutboxEntity?

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun insert(outbox: OutboxEntity): Long

    @Update
    suspend fun update(outbox: OutboxEntity)

    /**
     * ✅ تدقيق المزامنة (2026-12-13): كانت `attempts = attempts + 1` هنا تُحسب
     * على كل استدعاء — ودورة دفع واحدة لصف واحد تستدعي markProcessing مرتين
     * (حجز processing ثم إنهاء completed/pending)، فتُستهلك محاولتان من سقف
     * [OutboxRepository.MAX_ATTEMPTS_BEFORE_BACKOFF] (=5) في دورة واحدة فقط.
     * ثلاث دورات انقطاع شبكة متفرقة كانت تكفي لدفن الدفعة في الدورة الرابعة
     * (٦ محاولات محسوبة لـ٣ محاولات إرسال فعلية فقط). الآن لا تزيد استعلامات
     * تغيير الحالة العدّاد؛ مسار الإرسال يسجل الزيادة عبر [recordPushAttempt]
     * عند حد طلب HTTP، ولا يستهلكها فشل تسجيل الدخول أو فحوص ما قبل الإرسال.
     */
    @Query("UPDATE outbox SET processing_status = :status, processing_started_at = :startedAt, processing_worker = :worker WHERE id = :id")
    suspend fun markProcessing(id: Long, status: String, startedAt: Long, worker: String): Int

    /**
     * يحجز الصف لمحاولة إرسال فعلية واحدة: يحوّله إلى processing ويزيد
     * attempts بمقدار واحد بالضبط. استدعِها مرة واحدة فقط لكل محاولة دفع
     * حقيقية — الإنهاء (نجاح/فشل/إرجاع pending) يمر عبر [markProcessing] أعلاه
     * الذي لا يزيد العدّاد.
     */
    @Query("UPDATE outbox SET processing_status = 'processing', processing_started_at = :startedAt, processing_worker = :worker, attempts = attempts + 1 WHERE id = :id")
    suspend fun reserveForProcessing(id: Long, startedAt: Long, worker: String): Int

    /** Count only when CloudflareSyncService is about to issue an HTTP push request. */
    @Query("UPDATE outbox SET attempts = attempts + 1 WHERE id = :id")
    suspend fun recordPushAttempt(id: Long): Int

    @Query("UPDATE outbox SET delivered_to_primary = 1, primary_processing_status = 'completed' WHERE id = :id")
    suspend fun markDeliveredPrimary(id: Long): Int

    @Query("UPDATE outbox SET delivered_to_secondary = 1, secondary_processing_status = 'completed' WHERE id = :id")
    suspend fun markDeliveredSecondary(id: Long): Int

    @Query("UPDATE outbox SET primary_processing_status = 'failed', primary_attempts = primary_attempts + 1, primary_last_error = :error WHERE id = :id")
    suspend fun markFailedPrimary(id: Long, error: String): Int

    /**
     * ✅ تدقيق المزامنة (2026-12-13): الدفن (استنفاد المحاولات أو رفض دائم)
     * كان يمر عبر [markFailedPrimary] فقط، الذي لا يضبط delivered_to_primary
     * أبداً — فيبقى الصف خارج [getDeadLetterPrimary] (يشترط delivered_to_primary
     * = 1) رغم أنه دُفن فعلاً. الصف يظل ظاهراً محلياً وكأنه لا يزال قيد
     * المحاولة، ولا يظهر في شاشة التشخيص، ولا يمكن استرجاعه. هذا الاستعلام
     * هو الدفن الوحيد الصحيح: يضبط delivered_to_primary=1 صراحة (فلا يُعاد
     * دفعه أبداً عبر getPendingPrimary) مع primary_processing_status='failed'
     * حتى يظهر في getDeadLetterPrimary للمراجعة/إعادة المحاولة اليدوية.
     * لا تستخدمها للفشل المؤقت (شبكة/خطأ داخلي) — فقط للدفن النهائي.
     */
    @Query(
        "UPDATE outbox SET primary_processing_status = 'failed', primary_attempts = primary_attempts + 1, " +
            "primary_last_error = :error, delivered_to_primary = 1 WHERE id = :id"
    )
    suspend fun markDeadLetterPrimary(id: Long, error: String): Int

    @Query("DELETE FROM outbox WHERE delivered_to_primary = 1 AND delivered_to_secondary = 1")
    suspend fun cleanupDelivered(): Int

    @Query("SELECT COUNT(*) FROM outbox WHERE processing_status = 'pending' AND delivered_to_primary = 0")
    fun pendingCount(): Flow<Int>

    /** Include pending, processing and failed rows until primary acknowledgement. */
    @Query("SELECT COUNT(*) FROM outbox WHERE source = 'local' AND delivered_to_primary = 0")
    fun undeliveredCount(): Flow<Int>

    /** Protect pending, processing, and dead-letter local mutations from any pull overwrite. */
    @Query("SELECT COUNT(*) FROM outbox WHERE source = 'local' AND (delivered_to_primary = 0 OR primary_processing_status = 'failed')")
    fun pullProtectionCount(): Flow<Int>

    /**
     * ✅ (2026-09-25) استرداد الانهيار — عقد P0-H في Flutter: صفوف حُجزت
     * processing قبل الدفع وانهار التطبيق قبل إتمامه تبقى معلقة للأبد لأن
     * getPendingPrimary لا يعيد إلا pending. تُستدعى عند إقلاع التطبيق
     * (AutoSyncEngine) لتُعاد كل المحجوزات إلى pending.
     */
    @Query("UPDATE outbox SET processing_status = 'pending' WHERE processing_status = 'processing'")
    suspend fun recoverStaleProcessing(): Int

    /**
     * Dead-letter rows: locally-originated rows that exhausted retries or got
     * permanent rejections (validation_error/conflict). Marked as
     * delivered_to_primary=1 (so they don't block the queue) but kept with
     * primary_processing_status='failed' and primary_last_error set.
     * Used for manual review/retry from the sync diagnostics screen.
     */
    @Query("SELECT * FROM outbox WHERE delivered_to_primary = 1 AND primary_processing_status = 'failed' AND source = 'local' ORDER BY client_ts DESC")
    fun getDeadLetterPrimary(): Flow<List<OutboxEntity>>

    /**
     * Retry a dead-letter row by resetting its primary status to pending.
     * The row will be re-pushed on the next sync cycle.
     *
     * ✅ تدقيق المزامنة (2026-12-13): كانت تضبط primary_processing_status
     * فقط، فيبقى العمود العام `processing_status` على 'completed' (القيمة
     * التي يضبطها الدفن) — و[getPendingPrimary] يشترط `processing_status =
     * 'pending'`، فالصف لا يعود أبداً إلى طابور الدفع مهما أُعيدت محاولته،
     * ويختفي صامتاً من كل مكان (لا pending ولا dead-letter بعد أول clear).
     * كما كانت تُبقي `attempts` (العدّاد المحسوب في [OutboxRepository.
     * retryLimitReached]) على قيمته القديمة المتجاوزة للسقف، فحتى لو عاد
     * الصف إلى pending لحظياً فإنه يُدفن فوراً في أول دورة قادمة بلا أي
     * محاولة إرسال فعلية. يضبط الآن كل الأعمدة الثلاثة معاً.
     */
    @Query(
        "UPDATE outbox SET processing_status = 'pending', processing_started_at = NULL, processing_worker = NULL, delivered_to_primary = 0, " +
            "primary_processing_status = 'pending', primary_attempts = 0, attempts = 0, " +
            "primary_last_error = NULL WHERE id = :id AND primary_processing_status = 'failed'"
    )
    suspend fun retryDeadLetter(id: Long): Int

    /**
     * ✅ تدقيق المزامنة (2026-12-13): يستخدمها مسار السحب (pull LWW) ليعرف
     * — قبل أن يكتب فوق صف محلي بنسخة خادمية "أحدث" — هل كان لهذا الصف
     * تعديل محلي لم يُرفع بعد. صفوف outbox تُحذف فقط عند تسليم كامل
     * (delivered_to_primary=1)، فوجود صف غير مُسلَّم لنفس (entity, local_uuid)
     * يعني أن الكتابة القادمة ستُفقد قيمها المحلية صامتاً بلا هذا الفحص.
     */
    @Query("SELECT EXISTS(SELECT 1 FROM outbox WHERE entity = :entity AND local_uuid = :localUuid AND delivered_to_primary = 0)")
    suspend fun hasPendingLocalEdit(entity: String, localUuid: String): Boolean
}
