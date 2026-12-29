package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Transaction
import androidx.room.Update
import com.marina.marina.data.local.entity.OutboxEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface OutboxDao {
    // source='local' حصراً كالعدّادات: صف إرثي بمصدر آخر لا يُرفع
    // ولا يُعدّ — تطابق ما يراه الزر مع ما يُدفع فعلاً (#8).
    @Query("SELECT * FROM outbox WHERE processing_status = 'pending' AND delivered_to_primary = 0 AND source = 'local' ORDER BY client_ts ASC, id ASC")
    fun getPendingPrimary(): Flow<List<OutboxEntity>>

    @Query("SELECT * FROM outbox WHERE processing_status = 'pending' AND delivered_to_secondary = 0 ORDER BY client_ts ASC, id ASC")
    fun getPendingSecondary(): Flow<List<OutboxEntity>>

    @Query("SELECT * FROM outbox WHERE id = :id")
    suspend fun getById(id: Long): OutboxEntity?

    // إدراج صارم (ABORT) لا REPLACE: تعارض الهوية/القيد الفريد يرمي صراحة بدل حذف صف آخر صامتاً أو تغيير id المحلي وتيتيم أبنائه.
    @Insert(onConflict = OnConflictStrategy.ABORT)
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
     * تغيير الحالة العدّاد؛ مسار الإرسال يسجل الزيادة عبر [recordHttpAttempt]
     * عند حد طلب HTTP، ولا يستهلكها فشل تسجيل الدخول أو فحوص ما قبل الإرسال.
     */
    @Query("UPDATE outbox SET processing_status = :status, processing_started_at = :startedAt, processing_worker = :worker WHERE id = :id")
    suspend fun markProcessing(id: Long, status: String, startedAt: Long, worker: String): Int

    /**
     * يحجز الصف لمحاولة إرسال فعلية واحدة: يحوّله إلى processing ويزيد
     * `primary_attempts` (عدّاد الإرسال/الانطلاق) بمقدار واحد بالضبط.
     *
     * ✅ فصل العدّادين (مراجعة 2026-12-18 بند 3): `primary_attempts`
     * يعني «أُطلق طلب HTTP بهذا المفتاح» — يحرس التجميع وحده (حمولة
     * أُطلقت لا تُدمج تحت مفتاحها ولو لم يصل رد، فقد يكون وصل
     * الخادم وضاع الرد). `attempts` يعني «وصل رد HTTP فعلي غير
     * عابر» — وحده يستهلك سقف الدفن، ففشل الشبكة لا يدفن أبداً.
     */
    @Query("UPDATE outbox SET processing_status = 'processing', processing_started_at = :startedAt, processing_worker = :worker, primary_attempts = primary_attempts + 1 WHERE id = :id")
    suspend fun reserveForProcessing(id: Long, startedAt: Long, worker: String): Int

    /** عدّاد انطلاق فقط: طلب HTTP على وشك الإصدار بهذا المفتاح. */
    @Query("UPDATE outbox SET primary_attempts = primary_attempts + 1 WHERE id = :id")
    suspend fun recordPushDispatch(id: Long): Int

    /**
     * عدّاد سقف الدفن: يُستدعى فقط عند وصول رد HTTP فعلي غير عابر
     * (انظر PushFailureException.isCountableHttpStatus) — لا عند
     * الإطلاق، فالشبكة المحجوبة لا تستهلك محاولات.
     */
    @Query("UPDATE outbox SET attempts = attempts + 1 WHERE id = :id")
    suspend fun recordHttpAttempt(id: Long): Int

    /**
     * إلغاء حساب محاولة HTTP لخطأ عقد قابل للإصلاح (base:null):
     * الرد وصل لكن العيب في عقد الإرسال لا في الصف، فحرق
     * المحاولات عليه دفن دفعة حقيقية بمحاولات 134-168.
     */
    @Query("UPDATE outbox SET attempts = MAX(attempts - 1, 0) WHERE id = :id")
    suspend fun unrecordHttpAttempt(id: Long): Int

    /**
     * مدفون بخطأ عقد base وحده — يُستعاد تلقائياً بترتيب الإنشاء
     * (إدراج الدفعة قبل تحديث إلغائها وقبل payment_voids) وبنفس
     * مفتاح idempotency فلا ازدواج خادمياً.
     */
    @Query(
        "SELECT * FROM outbox WHERE delivered_to_primary = 1 " +
            "AND primary_processing_status = 'failed' AND source = 'local' " +
            "AND primary_last_error LIKE '%base must be an object%' " +
            // صف استنفد سقف رفضات العقد (OutboxRepository.MAX_CONTRACT_ERROR_RETRIES)
            // لا يُستعاد تلقائياً: إعادة المحاولة اليدوية وحدها تفتح له دورة جديدة.
            "AND primary_last_error NOT LIKE 'contract_error_limit%' " +
            "ORDER BY client_ts ASC, id ASC"
    )
    suspend fun getDeadLetterContractErrors(): List<OutboxEntity>

    @Query("UPDATE outbox SET delivered_to_primary = 1, primary_processing_status = 'completed' WHERE id = :id")
    suspend fun markDeliveredPrimary(id: Long): Int

    @Query("UPDATE outbox SET delivered_to_secondary = 1, secondary_processing_status = 'completed' WHERE id = :id")
    suspend fun markDeliveredSecondary(id: Long): Int

    /**
     * ✅ تدقيق المزامنة (2026-12-13): الدفن (استنفاد المحاولات أو رفض دائم)
     * كان يمر عبر وسم فشل لا يضبط delivered_to_primary
     * أبداً — فيبقى الصف خارج [getDeadLetterPrimary] (يشترط delivered_to_primary
     * = 1) رغم أنه دُفن فعلاً. الصف يظل ظاهراً محلياً وكأنه لا يزال قيد
     * المحاولة، ولا يظهر في شاشة التشخيص، ولا يمكن استرجاعه. هذا الاستعلام
     * هو الدفن الوحيد الصحيح: يضبط delivered_to_primary=1 صراحة (فلا يُعاد
     * دفعه أبداً عبر getPendingPrimary) مع primary_processing_status='failed'
     * حتى يظهر في getDeadLetterPrimary للمراجعة/إعادة المحاولة اليدوية.
     * لا تستخدمها للفشل المؤقت (شبكة/خطأ داخلي) — فقط للدفن النهائي.
     */
    // primary_attempts لا يُزاد هنا: عدّاد انطلاق سُجّل عند الإرسال
    // فعلاً، والدفن ليس إطلاقاً جديداً (بند 3).
    @Query(
        "UPDATE outbox SET primary_processing_status = 'failed', " +
            "primary_last_error = :error, delivered_to_primary = 1 WHERE id = :id"
    )
    suspend fun markDeadLetterPrimary(id: Long, error: String): Int

    /**
     * ⚠️ استثناء `failed` إلزامي: المدفون dead-letter يحمل
     * delivered_to_primary=1 (ليخرج من الطابور ويظهر للمراجعة) و
     * delivered_to_secondary افتراضياً 1 — بلا الاستثناء كان التنظيف
     * يحذفه في نهاية دورة الدفع نفسها فيعود الدفن غير مرئي.
     */
    @Query(
        "DELETE FROM outbox WHERE delivered_to_primary = 1 AND delivered_to_secondary = 1 " +
            "AND primary_processing_status != 'failed'"
    )
    suspend fun cleanupDelivered(): Int

    /**
     * خطأ محاولة مؤقت (شبكة/نتيجة مفقودة): يُسجَّل الخطأ فقط — لا
     * attempts (حُسبت عند حد طلب HTTP عبر [recordHttpAttempt]) ولا
     * primary_processing_status='failed' (ذلك وسم الدفن فقط، وإلا ظهر
     * الصف المعلّق «فاشلاً» وهو ما زال يُعاد تلقائياً).
     */
    @Query("UPDATE outbox SET primary_last_error = :error, last_error = :error WHERE id = :id")
    suspend fun markAttemptError(id: Long, error: String): Int

    @Query("SELECT COUNT(*) FROM outbox WHERE processing_status = 'pending' AND delivered_to_primary = 0 AND source = 'local'")
    fun pendingCount(): Flow<Int>

    /** Include pending, processing and failed rows until primary acknowledgement. */
    @Query(
        "SELECT COUNT(*) FROM outbox WHERE source = 'local' AND delivered_to_primary = 0 " +
            "AND processing_status != 'hidden'"
    )
    fun undeliveredCount(): Flow<Int>

    /**
     * بوابة السحب: غير المسلَّم فقط (pending/processing) يحجب السحب.
     * صفوف dead-letter مسلَّمة (delivered_to_primary=1) وحمولتها محفوظة
     * للمراجعة في التشخيص — حجبها كان يوقف كل سحب للأبد (زر Dashboard
     * يرجع بلا سحب) حتى تجاهلها يدوياً. حماية صفها بعينه من الطمس
     * الصامت في [hasPendingLocalEdit] (تسجيل تعارض مرئي عند الاستبدال).
     */
    @Query(
        "SELECT COUNT(*) FROM outbox WHERE source = 'local' AND delivered_to_primary = 0 " +
            "AND processing_status != 'hidden'"
    )
    fun pullProtectionCount(): Flow<Int>

    /**
     * إخفاء إرثي قبل الدفع (لا حذف — قرار المالك «لا حذف اخفاء
     * فقط»): صفوف `devices` لا تُرفع أبداً (تسجيل REST وحده، وقد
     * تحمل fcm_token)، وليالي حجز عادية بلا علامة تعديل سعر/
     * تفاوض لا تُرفع (مشتقة محلياً على كل جهاز). المعلّمة وحدها
     * تبقى. المخفي يخرج من الطابور والعدّادات وبوابة السحب
     * ويبقى محفوظاً للمراجعة.
     */
    @Query(
        "UPDATE outbox SET processing_status = 'hidden', processing_started_at = NULL, " +
            "processing_worker = NULL WHERE source = 'local' " +
            "AND processing_status = 'pending' AND delivered_to_primary = 0 AND (" +
            "entity = 'devices' OR (entity = 'booking_nights' AND " +
            "payload NOT LIKE '%\"__upload_booking_totals\":1%' AND " +
            "payload NOT LIKE '%\"__upload_booking_totals\": 1%' AND " +
            "payload NOT LIKE '%\"__upload_booking_totals\":true%' AND " +
            "payload NOT LIKE '%\"__upload_booking_totals\": true%'))"
    )
    suspend fun hideLegacyDevicesAndNights(): Int

    /** إخفاء صف بعينه (إعادة محاولة يدوية لمدفون إرثي محظور). */
    @Query(
        "UPDATE outbox SET processing_status = 'hidden', processing_started_at = NULL, " +
            "processing_worker = NULL WHERE id = :id"
    )
    suspend fun hideById(id: Long): Int

    /**
     * ✅ (2026-09-25) استرداد الانهيار — عقد P0-H في Flutter: صفوف حُجزت
     * processing قبل الدفع وانهار التطبيق قبل إتمامه تبقى معلقة للأبد لأن
     * getPendingPrimary لا يعيد إلا pending. تُستدعى عند إقلاع التطبيق
     * (AutoSyncEngine) لتُعاد كل المحجوزات إلى pending.
     */
    @Query(
        "UPDATE outbox SET processing_status = 'pending', processing_started_at = NULL, " +
            "processing_worker = NULL WHERE processing_status = 'processing'"
    )
    suspend fun recoverStaleProcessing(): Int

    /**
     * ✅ (فجوة #27) استرداد بمهلة داخل العملية الحية: صف حُجز
     * `processing` ثم انهارت دورة الدفع قبل إعادته (استثناء/إلغاء) كان
     * يبقى محجوزاً حتى إعادة تشغيل التطبيق. يُسترد ما تجاوز حجزه
     * [cutoffMillis] (الطابع قد يكون ثوانٍ في صفوف إرثية فيُطبَّع
     * ×1000) أو بلا طابع حجز أصلاً (الحجز الشرعي يضبط الطابع ذرّياً
     * مع الحالة فلا نافذة سباق). يُستدعى في بداية كل دورة دفع وقبل
     * فحص بوابة السحب.
     */
    @Query(
        "UPDATE outbox SET processing_status = 'pending', processing_started_at = NULL, " +
            "processing_worker = NULL WHERE processing_status = 'processing' AND (" +
            "processing_started_at IS NULL OR processing_started_at = 0 OR " +
            "(CASE WHEN processing_started_at < 100000000000 " +
            "THEN processing_started_at * 1000 ELSE processing_started_at END) < :cutoffMillis" +
            ")"
    )
    suspend fun recoverStaleProcessingBefore(cutoffMillis: Long): Int

    /**
     * Dead-letter rows: locally-originated rows that exhausted retries or got
     * permanent rejections (validation_error/conflict). Marked as
     * delivered_to_primary=1 (so they don't block the queue) but kept with
     * primary_processing_status='failed' and primary_last_error set.
     * Used for manual review/retry from the sync diagnostics screen.
     */
    @Query("SELECT * FROM outbox WHERE delivered_to_primary = 1 AND primary_processing_status = 'failed' AND source = 'local' ORDER BY client_ts DESC")
    fun getDeadLetterPrimary(): Flow<List<OutboxEntity>>

    @Query("SELECT COUNT(*) FROM outbox WHERE delivered_to_primary = 1 AND primary_processing_status = 'failed' AND source = 'local'")
    fun deadLetterCount(): Flow<Int>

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
    // attempts يُصفَّر (سقف دفن جديد بقرار المستخدم) لكن
    // primary_attempts يبقى: المفتاح أُطلق خادمياً من قبل فلا يجوز
    // تجميع حمولة جديدة تحته بعد الإعادة (بند 3).
    @Query(
        "UPDATE outbox SET processing_status = 'pending', processing_started_at = NULL, processing_worker = NULL, delivered_to_primary = 0, " +
            "primary_processing_status = 'pending', attempts = 0, " +
            "primary_last_error = NULL WHERE id = :id AND primary_processing_status = 'failed'"
    )
    suspend fun retryDeadLetter(id: Long): Int

    /**
     * تحديث حمولة صف مدفون وحده قبل إعادة محاولته اليدوية — لتجديد
     * actor المحفوظ بجلسة من يعيد المحاولة بعد إعادة منح الصلاحية/
     * الدخول (النسخة القديمة تُرفض permission_revoked مجدداً).
     * محروس بحالة الدفن فلا يمس صفاً معلّقاً/قيد دفع.
     */
    @Query(
        "UPDATE outbox SET payload = :payload WHERE id = :id " +
            "AND primary_processing_status = 'failed'"
    )
    suspend fun updateDeadLetterPayload(id: Long, payload: String): Int

    /**
     * تجاهل صف dead-letter نهائياً بقرار مستخدم صريح — محروس بحالة
     * الدفن نفسها فلا يحذف صفاً معلّقاً/قيد دفع تغيّرت حالته بعد العرض.
     */
    @Query("DELETE FROM outbox WHERE id = :id AND primary_processing_status = 'failed'")
    suspend fun discardDeadLetter(id: Long): Int

    /**
     * ✅ تدقيق المزامنة (2026-12-13): يستخدمها مسار السحب (pull LWW) ليعرف
     * — قبل أن يكتب فوق صف محلي بنسخة خادمية "أحدث" — هل كان لهذا الصف
     * تعديل محلي لم يُرفع بعد. صفوف outbox تُحذف فقط عند تسليم كامل
     * (delivered_to_primary=1)، فوجود صف غير مُسلَّم لنفس (entity, local_uuid)
     * يعني أن الكتابة القادمة ستُفقد قيمها المحلية صامتاً بلا هذا الفحص.
     */
    @Query(
        "SELECT EXISTS(SELECT 1 FROM outbox WHERE entity = :entity AND local_uuid = :localUuid " +
            "AND processing_status != 'hidden' " +
            "AND (delivered_to_primary = 0 OR primary_processing_status = 'failed'))"
    )
    suspend fun hasPendingLocalEdit(entity: String, localUuid: String): Boolean

    /**
     * تعديل محلي آخر غير مسلّم لنفس الصف عدا صف outbox الحالي —
     * حارس اعتماد نسخة الخادم الفائزة (بند 2): اعتمادها فوق تعديل
     * أحدث لم يُرفع بعد يخفيه من الواجهة حتى يُرفع ويُحسم بدوره،
     * فيُؤجَّل الاعتماد لحسم ذلك التعديل نفسه.
     */
    @Query(
        "SELECT EXISTS(SELECT 1 FROM outbox WHERE entity = :entity AND local_uuid = :localUuid " +
            "AND id != :excludeId AND delivered_to_primary = 0 " +
            "AND processing_status != 'hidden')"
    )
    suspend fun hasOtherPendingLocalEdit(entity: String, localUuid: String, excludeId: Long): Boolean

    /**
     * ✅ (فجوة #17) مطالبة ذرّية بالصف قبل الإرسال: لا تنجح إلا إن كان
     * ما يزال pending غير مسلّم — مع إعادة قراءة الصف بعد المطالبة في
     * المستودع يغلق سباق التجميع: الحمولة المرسلة هي الأحدث حتماً،
     * وأي enqueue لاحق لا يجد صفاً قابلاً للتجميع فيولّد صفاً جديداً.
     */
    @Query(
        "UPDATE outbox SET processing_status = 'processing', processing_started_at = :startedAt, " +
            "processing_worker = :worker WHERE id = :id AND processing_status = 'pending' " +
            "AND delivered_to_primary = 0"
    )
    suspend fun claimProcessing(id: Long, startedAt: Long, worker: String): Int

    /**
     * ✅ (فجوة #17) تجميع ذرّي: أحدث صف معلّق لم يُطلق قط
     * (attempts=0 وprimary_attempts=0 — الثاني عدّاد الانطلاق، فصف
     * أُطلق وضاع رده لا يُجمَّع تحت مفتاحه، بند 3) لنفس
     * (entity, local_uuid) يستوعب الحمولة الأحدث بدل توليد صف جديد،
     * وتُحذف الصفوف المعلّقة الأقدم لنفس الكيان في المعاملة نفسها.
     * مفتاح idempotency يبقى كما هو لأنه لم يُستعمل خادمياً بعد.
     * دلالة العملية بلا تغيير معنى: إنشاء لم يُرسل ثم تحديث يبقى
     * إنشاءً بالحمولة الأحدث؛ تحديث ثم «إنشاء» لاحق يبقى تحديثاً
     * (تحويله create يصطدم بالصف القائم خادمياً)؛ حذف لم يُرسل ثم
     * تحديث/إنشاء يبقى تحديثاً (الخادم لم يرَ الحذف فلا إحياء ولا
     * اصطدام)؛ والحذف الأحدث يغلب. client_ts الأصلي يبقى كما هو:
     * تحديثه كان يعيد ترتيب الأب خلف أبناء أُدرجوا بين التعديلين
     * فيصل الابن قبل أبيه. الشرط pending ذرّي ضد مطالبة الدفع.
     *
     * @return id الصف المجمَّع فيه، أو null إن لا صف قابلاً للتجميع.
     */
    @Transaction
    suspend fun coalescePending(
        entity: String,
        localUuid: String,
        op: String,
        payload: String,
        clientTs: Long
    ): Long? {
        val updated = coalescePendingRow(entity, localUuid, op, payload, clientTs)
        if (updated != 1) return null
        deleteCoalescedOlder(entity, localUuid)
        return newestPendingId(entity, localUuid)
    }

    /**
     * تجميع/إدراج ذرّي (تدقيق 2026-12-20 بند 9): قراءة أحدث صف
     * قابل للتجميع ودمج الحمولة معه والكتابة — أو إدراج صف جديد
     * عند غيابه — كلها داخل معاملة واحدة. القراءة والدمج خارج
     * المعاملة كانا سباقاً: enqueueان متزامنان يقرآن الحمولة
     * القائمة نفسها ويدمج كلٌّ حقله، فيطمس الثاني حقل الأول
     * صامتاً؛ وenqueueان بلا صف قائم يدرجان صفين بدل واحد.
     * مطالبة الدفع (claimProcessing) لا تتداخل أيضاً: إما تسبق
     * المعاملة فلا صف قابلاً للتجميع فيُولَّد خليفة، أو تلحقها
     * فترى الحمولة المدمجة كاملة.
     *
     * الدمج: الأحدث يغلب وnull الصريح قصد مسح، وأساس الدمج
     * الثلاثي ([basePayloadKey]) من أول تعديل معلّق يغلب دائماً،
     * وactor المنشئ الأصلي ([actorPayloadKey]) يغلب كذلك فلا تُغسل
     * نسبته بتعديل لاحق من مستخدم آخر؛ غيابه (admin مدمج) يتبنى
     * actor المعدِّل البشري اللاحق إن حضر.
     * حمولة قائمة تالفة لا تُدمج ولا تُطمس: يُدرج الجديد صفاً
     * مستقلاً والتالف يُدفن موثّقاً عند التصريف كالمعتاد.
     *
     * إنشاء لم يُطلق قط ثم حذف يبقى صف `delete` واحداً (العقد الموثّق
     * أعلاه، ويؤكده OutboxCoalesceAndMigrationGuardTest): قد يبدو حذفاً
     * لصف لم يره الخادم، لكن Worker يعامل حذف local_uuid مجهول كنجاح
     * idempotent (`status: deleted`)، وإسقاط العملية كان سيُخفي حذفاً
     * محلياً لو تبيّن لاحقاً أن الإنشاء وصل (إطلاق ضاع رده قبل تسجيل
     * الانطلاق). أما الصف الذي سُجّل انطلاقه فلا يُجمَّع أصلاً (شرط
     * primary_attempts = 0) فيصير الحذف صفّاً مستقلاً بعده.
     *
     * @return id الصف المجمَّع فيه أو المُدرج حديثاً.
     */
    @Transaction
    suspend fun coalesceOrInsert(
        entity: String,
        localUuid: String,
        op: String,
        clientTs: Long,
        newRow: OutboxEntity,
        basePayloadKey: String,
        uploadTotalsKey: String = "",
        actorPayloadKey: String = ""
    ): Long {
        val existing = newestPending(entity, localUuid)
        if (existing != null) {
            val mergedPayload = mergePayloads(
                existing.payload, newRow.payload, basePayloadKey, uploadTotalsKey,
                actorPayloadKey
            )
            if (mergedPayload != null) {
                val updated = coalescePendingRow(entity, localUuid, op, mergedPayload, clientTs)
                if (updated == 1) {
                    deleteCoalescedOlder(entity, localUuid, uploadTotalsKey)
                    newestPendingId(entity, localUuid)?.let { return it }
                }
            }
        }
        return insert(newRow)
    }

    /** دمج حمولتين بلا فقد null/دقة أرقام؛ null إن القائمة تالفة. */
    private fun mergePayloads(
        existingPayload: String,
        newPayload: String,
        basePayloadKey: String,
        uploadTotalsKey: String = "",
        actorPayloadKey: String = ""
    ): String? {
        val existing = runCatching {
            com.marina.marina.data.sync.SyncJsonValues.parseObjectStrict(existingPayload)
        }.getOrNull() ?: return null
        val incoming = runCatching {
            com.marina.marina.data.sync.SyncJsonValues.parseObjectStrict(newPayload)
        }.getOrNull() ?: return null
        // عملية إجماليات تعديل سعر معلّقة لا تُدمج مع تحديث لاحق بلا
        // علامتها: حمولته تحمل محسوبة مصفّرة/مشطوبة فتطمس الإجماليات
        // أو ترفعها قديمة. يُدرج اللاحق صفاً مستقلاً بعدها بالترتيب.
        if (uploadTotalsKey.isNotEmpty()) {
            fun marked(payload: Map<String, Any>): Boolean =
                when (val v = payload[uploadTotalsKey]) {
                    is Boolean -> v
                    is Number -> v.toLong() != 0L
                    is String -> v.trim() in setOf("1", "true")
                    else -> false
                }
            if (marked(existing) && !marked(incoming)) return null
        }
        val merged = existing.toMutableMap()
        val earliestBase = merged[basePayloadKey]
        val originalActor = if (actorPayloadKey.isNotEmpty()) merged[actorPayloadKey] else null
        merged.putAll(incoming)
        if (earliestBase != null) merged[basePayloadKey] = earliestBase
        // actor الأصلي يغلب أي actor لاحق/غيابه؛ بلا أصلي يبقى
        // الوارد كما هو (تبنّي معدِّل بشري بعد إنشاء admin).
        if (originalActor != null) merged[actorPayloadKey] = originalActor
        return com.google.gson.GsonBuilder().serializeNulls().create().toJson(merged)
    }

    // client_ts لا يتقدم أبداً عند التجميع: الترتيب الأصلي محفوظ (انظر أعلاه).
    @Query(
        "UPDATE outbox SET op = CASE " +
            "WHEN op IN ('insert', 'create', 'upsert') AND :op IN ('update', 'edit') THEN op " +
            "WHEN op IN ('update', 'edit') AND :op IN ('insert', 'create', 'upsert') THEN op " +
            "WHEN op IN ('delete', 'soft_delete', 'softdelete') " +
            "AND :op IN ('insert', 'create', 'upsert', 'update', 'edit') THEN 'update' " +
            "ELSE :op END, payload = :payload, client_ts = MIN(client_ts, :clientTs) " +
            "WHERE id = (SELECT MAX(id) FROM outbox WHERE entity = :entity " +
            "AND local_uuid = :localUuid AND processing_status = 'pending' " +
            "AND delivered_to_primary = 0 AND attempts = 0 AND primary_attempts = 0)"
    )
    suspend fun coalescePendingRow(
        entity: String,
        localUuid: String,
        op: String,
        payload: String,
        clientTs: Long
    ): Int

    /**
     * حذف صفوف معلّقة أقدم لنفس الكيان بعد تجميعها في الأحدث (#17).
     * الاستثناءان: صف الإنشاء الأقدم لا يُحذف أبداً (الخادم لم يرَ
     * الكيان بعد، وحذفه يحوّل الرفع إلى تحديث لصف غير موجود)،
     * وعملية إجماليات تعديل سعر معلّمة لا تُحذف (حمولتها وحدها
     * تحمل المحسوبة المسموح سفرها). عملية الإجماليات كسرت ثبات
     * «صف معلّق واحد» عمداً، فالحذف الشامل كان يمحو الإنشاء
     * والإجماليات معاً عند أول تجميع لاحق.
     */
    @Query(
        "DELETE FROM outbox WHERE entity = :entity AND local_uuid = :localUuid " +
            "AND processing_status = 'pending' AND delivered_to_primary = 0 AND attempts = 0 AND primary_attempts = 0 " +
            "AND op NOT IN ('insert', 'create', 'upsert') " +
            "AND (:uploadTotalsKey = '' OR payload NOT LIKE '%\"' || :uploadTotalsKey || '\"%') " +
            "AND id != (SELECT MAX(id) FROM outbox WHERE entity = :entity " +
            "AND local_uuid = :localUuid AND processing_status = 'pending' " +
            "AND delivered_to_primary = 0 AND attempts = 0 AND primary_attempts = 0)"
    )
    suspend fun deleteCoalescedOlder(
        entity: String,
        localUuid: String,
        uploadTotalsKey: String = ""
    ): Int

    @Query(
        "SELECT MAX(id) FROM outbox WHERE entity = :entity AND local_uuid = :localUuid " +
            "AND processing_status = 'pending' AND delivered_to_primary = 0 AND attempts = 0 AND primary_attempts = 0"
    )
    suspend fun newestPendingId(entity: String, localUuid: String): Long?

    /** أحدث صف قابل للتجميع — لدمج الحمولات الجزئية قبل الاستبدال (#17). */
    @Query(
        "SELECT * FROM outbox WHERE entity = :entity AND local_uuid = :localUuid " +
            "AND processing_status = 'pending' AND delivered_to_primary = 0 AND attempts = 0 AND primary_attempts = 0 " +
            "ORDER BY id DESC LIMIT 1"
    )
    suspend fun newestPending(entity: String, localUuid: String): OutboxEntity?


}
