package com.marina.marina.data.repository

import android.util.Log
import com.google.gson.GsonBuilder
import com.google.gson.JsonNull
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.local.dao.OutboxDao
import com.marina.marina.data.local.dao.SyncConflictsDao
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.PushFailureException
import com.marina.marina.data.remote.PushWireContract
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.remote.WorkerPushActor
import com.marina.marina.data.remote.WorkerPushResult
import com.marina.marina.data.sync.ReconciliationAction
import com.marina.marina.data.sync.SyncConflictGate
import com.marina.marina.data.sync.SyncReconciliation
import com.marina.marina.data.sync.runCatchingCancellable
import com.marina.marina.domain.session.UserSessionManager
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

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
 *  • تصنيف الرفض: validation_error/conflict = فشل دائم → dead-letter
 *    بلا إعادة دفع أبدية؛ duplicate = تكرار حميد (نفس الهوية الطبيعية
 *    خادمياً) يُسلَّم ويُسجَّل تعارضاً مرئياً لا يُعاد (فجوة #9)؛ فشل
 *    الشبكة (P0-G) يعيد الصف pending للمحاولة القادمة.
 *  • actor: كل عملية تحمل منشئها من جلسة app_users وقت الإدراج
 *    (مفتاح محجوز في الحمولة — بلا تغيير مخطط) فيرفضها الخادم
 *    permission_revoked بعد سحب الصلاحية/التعطيل؛ ذلك رفض دائم
 *    مرئي (dead-letter + تعارض) بلا حرق محاولات، قابل لإعادة
 *    محاولة يدوية بعد إعادة المنح/الدخول. admin المدمج بلا
 *    cloudUserId بلا actor (توافق)، وغياب جلسة بشرية (WorkManager
 *    بعد قطع الجلسة) لا يخترع هوية: يُرسل المنشئ المحفوظ كما هو،
 *    والصف الإرثي بلا منشئ يُرسل بلا actor.
 */
@Singleton
class OutboxRepository @Inject constructor(
    private val outboxDao: OutboxDao,
    private val syncService: CloudflareSyncService,
    private val preferences: SyncPreferences,
    private val syncIngestorRegistry: SyncIngestorRegistry,
    private val syncConflictsDao: SyncConflictsDao,
    // جلسة app_users الحالية لنسبة العملية لمنشئها وقت الإدراج.
    // الافتراضي جلسة فارغة: البناء اليدوي في الاختبارات بلا جلسة
    // (لا actor مخترعاً)، وHilt يحقن المفردة الحية في التطبيق.
    private val sessionManager: UserSessionManager = UserSessionManager()
) {
    companion object {
        private const val WORKER_NAME = "outbox-processor"
        // لا سقف محاولات يدفن: العابر يبقى pending (بند 8)، والدائم وحده يُدفن صريحاً.

        /**
         * سقف مرات إعادة الإرسال بعد تسوية LOCAL_ADOPT لصف واحد — بعده يصبح
         * القرار MANUAL نهائياً (حارس حلقة الرفض/التسوية، P0.5).
         */
        internal const val MAX_RECONCILIATION_BUMPS = 3

        /**
         * مهلة استرداد صف `processing` داخل العملية الحية (فجوة #27) —
         * أطول بكثير من مهلات HTTP فلا يُسترد صف ما زال إرساله جارياً،
         * ومطابقة لعتبة «عالق» في شاشة صحة المزامنة (5 دقائق).
         */
        internal const val PROCESSING_TIMEOUT_MS = 5 * 60_000L

        /**
         * ✅ (فجوة #10) حقول الكائن/النموذج ذات القيمة null صراحةً —
         * Gson بلا serializeNulls يحذفها من الحمولة فلا يعرف الخادم أن
         * الحقل مُسح. تُعاد مفاتيح حاضرة بقيمة [JsonNull] فيُخزَّن
         * المسح في حمولة outbox ويُرسل null صريحاً عند التحديث فقط
         * (قرار القابلية للمسح في PushWireContract — الإدراج لا يتأثر).
         * التسمية كما يسمّيها Gson (@SerializedName وإلا اسم الحقل)،
         * وحقل الصنف الفرعي يظلّل حقل الأساس بالاسم نفسه.
         */
        internal fun explicitNullFields(
            payloadObject: Any,
            existingKeys: Set<String>
        ): Map<String, Any> {
            val out = LinkedHashMap<String, Any>()
            val seenFieldNames = HashSet<String>()
            var clazz: Class<*>? = payloadObject.javaClass
            while (clazz != null && clazz != Any::class.java) {
                for (field in clazz.declaredFields) {
                    if (java.lang.reflect.Modifier.isStatic(field.modifiers) ||
                        java.lang.reflect.Modifier.isTransient(field.modifiers) ||
                        field.isSynthetic || '$' in field.name
                    ) continue
                    if (!seenFieldNames.add(field.name)) continue
                    val wireName = field.getAnnotation(
                        com.google.gson.annotations.SerializedName::class.java
                    )?.value ?: field.name
                    if (wireName in existingKeys || wireName in out) continue
                    // فشل القراءة الانعكاسية ليس قيمة null: معالجته كـnull
                    // كانت ترسل مسحاً صريحاً (JsonNull) للحقل فيُفرَّغ عمود
                    // D1 صامتاً. الحقل الذي تعذّرت قراءته يُترك لقيمته
                    // المتسلسلة أصلاً (غائب = لا تغيير) ويُسجَّل تحذير.
                    val value = try {
                        field.isAccessible = true
                        field.get(payloadObject)
                    } catch (error: ReflectiveOperationException) {
                        Log.w(
                            "OutboxRepository",
                            "تعذّرت قراءة حقل ${payloadObject.javaClass.name}.${field.name} للمسح الصريح — تُرك كما هو",
                            error
                        )
                        continue
                    } catch (error: SecurityException) {
                        Log.w(
                            "OutboxRepository",
                            "تعذّرت قراءة حقل ${payloadObject.javaClass.name}.${field.name} للمسح الصريح — تُرك كما هو",
                            error
                        )
                        continue
                    }
                    if (value == null) out[wireName] = JsonNull.INSTANCE
                }
                clazz = clazz.superclass
            }
            return out
        }

        /**
         * سقف رفضات «base must be an object» المتتالية لصف واحد قبل أن
         * يصبح مرئياً للمراجعة بدل إعادة إرسال أبدية (كل دورة دفع)
         * بلا أثر. العدّ يُحمل في نص الخطأ المحفوظ للصف (بلا عمود جديد)
         * ويبدأ من جديد عند إعادة المحاولة اليدوية التي تصفّر الخطأ.
         */
        internal const val MAX_CONTRACT_ERROR_RETRIES = 5
        internal const val CONTRACT_ERROR_PREFIX = "contract_error"
        internal const val CONTRACT_ERROR_LIMIT_PREFIX = "contract_error_limit"

        /** نص العدّ المحفوظ: `contract_error (n/MAX): …`. */
        internal fun contractErrorText(count: Int, error: String?): String =
            "$CONTRACT_ERROR_PREFIX ($count/$MAX_CONTRACT_ERROR_RETRIES): ${error ?: "rejected"}"

        /** عدد رفضات العقد السابقة المستخرج من نص الخطأ المحفوظ (0 إن لم تكن). */
        internal fun priorContractErrorCount(lastError: String?): Int {
            val text = lastError?.trim()?.removePrefix(CONTRACT_ERROR_PREFIX) ?: return 0
            val match = Regex("""\s*\((\d+)/\d+\)""").find(text) ?: return 0
            return match.groupValues[1].toIntOrNull() ?: 0
        }

        /**
         * رفض دائم (dead-letter): conflict/validation_error (#9)
         * وpermission_revoked — سحب الصلاحية لا يزول بإعادة الإرسال
         * التلقائي، فلا إعادة أبدية ولا حرق محاولات؛ الصف يبقى
         * مرئياً قابلاً لإعادة محاولة يدوية بعد إعادة المنح/الدخول.
         */
        internal fun isPermanentStatus(status: String?): Boolean =
            status == "validation_error" || status == "conflict" ||
                status == PERMISSION_REVOKED_STATUS

        internal const val PERMISSION_REVOKED_STATUS = "permission_revoked"

        /** رفض إدراج بلا هوية مزامنة: الصف المحلي بلا local_uuid. */
        internal const val BLANK_LOCAL_UUID_MESSAGE =
            "blank_local_uuid: الصف المحلي بلا هوية مزامنة (local_uuid) — " +
                "أعد حفظه من الشاشة ليُمنح معرّفاً، ولا يمكن رفع تعديله بدونه"

        /** رسالة عربية صريحة للمستخدم/السجل عند سحب الصلاحية. */
        internal const val PERMISSION_REVOKED_MESSAGE =
            "سُحبت صلاحية منفّذ هذه العملية أو عُطّل حسابه — لم تُرفع إلى الخادم، " +
                "وبقيت محفوظة للمراجعة وإعادة المحاولة يدوياً بعد إعادة المنح أو تسجيل الدخول"

        internal fun isPermissionRevokedStatus(status: String?): Boolean =
            status == PERMISSION_REVOKED_STATUS

        /** نص خطأ الصف/التعارض: الحالة أولاً للتشخيص ثم الرسالة العربية. */
        internal fun permissionRevokedErrorText(result: WorkerPushResult): String =
            "$PERMISSION_REVOKED_STATUS: $PERMISSION_REVOKED_MESSAGE" +
                (result.error?.takeIf { it.isNotBlank() }?.let { " ($it)" } ?: "")

        /**
         * خطأ عقد قابل للإصلاح بنشر/تحديث لا ببيانات الصف: base:null
         * من serializeNulls رفضه Worker قديم فدُفنت دفعة حقيقية
         * (2026-12-19). لا يُدفن فوراً — يبقى pending خاضعاً لسقف
         * محاولات HTTP وحده، فيُرفع تلقائياً بعد إصلاح أي طرف.
         */
        internal fun isRecoverableContractError(result: WorkerPushResult): Boolean =
            result.status == "validation_error" &&
                result.error?.contains("base must be an object") == true

        /** تكرار حميد: نفس الهوية الطبيعية موجودة خادمياً (#9). */
        internal fun isDuplicateStatus(status: String?): Boolean = status == "duplicate"

        /**
         * نتيجة نجاح شكلي لم تُطبَّق فيها العملية كما هي فوجب اعتماد
         * نسخة الخادم محلياً (بند 2): دمج ثلاثي (حالة merged أو
         * حقول مصدومة)، خسارة سباق، تكرار مُتخطّى، حسم LWW
         * (superseded)، أو صف فائز مضمّن في النتيجة أصلاً. نجاح
         * نظيف بلا أي منها لا يحتاج جلباً ولا اعتماداً.
         */
        internal fun needsServerWinnerAdoption(result: WorkerPushResult): Boolean =
            result.status in setOf("merged", "lost_race", "duplicate", "superseded") ||
                result.isSuperseded() ||
                !result.mergeConflicts.isNullOrEmpty() ||
                // حقول أسقطها الخادم (بند 13): القيم المحلية المعروضة
                // لا وجود لها في D1 — اعتماد record الراجع عند وجوده
                // (أو جلبه) يمسحها بدل بقائها معروضة كأنها محفوظة.
                // مفاتيح التحكم الداخلية وحدها لا تستدعي اعتماداً:
                // ليست قيماً معروضة أصلاً.
                PushWireContract.visibleDroppedFields(result.droppedFields).isNotEmpty() ||
                result.serverWinnerRecord() != null

        /**
         * فشل عملية عابر خادمياً (بند 8): internal_error أو حالة
         * غير معروفة/غائبة — عطل خادم/عقد قد يزول بنشر أو زمن، فلا
         * يستهلك سقف الدفن ولا يُدفن مهما تكرر. الرفض الدائم وحده
         * validation_error/conflict/permission_revoked (وduplicate
         * يُسلَّم) — انظر [isPermanentStatus]. المجهول يُعامل عابراً
         * حمايةً للبيانات: تصعيد backoff وسقف WorkManager يمنعان
         * الحلقة الساخنة.
         */
        internal fun isTransientOpStatus(status: String?): Boolean =
            !isPermanentStatus(status) && !isDuplicateStatus(status)

        /**
         * نجاح شكلي لم تُطبَّق فيه العملية كما هي (مراجعة زر الرفع
         * #2): نسخة الخادم بقيت أو تخطّى الخادم الحمولة أو أسقط
         * حقولاً/صدم حقول دمج. يُحسب «متجاوزاً» لا «مرفوعاً».
         * دمج نظيف بلا حقول مصدومة تطبيق فعلي.
         */
        internal fun isSupersededOutcome(result: WorkerPushResult): Boolean =
            result.status in setOf("lost_race", "duplicate", "superseded", "deleted") ||
                result.isSuperseded() ||
                !result.mergeConflicts.isNullOrEmpty() ||
                PushWireContract.visibleDroppedFields(result.droppedFields).isNotEmpty()
    }

    /** حصيلة تصريف واحدة: مطبَّق فعلاً مقابل متجاوز/مكرر وفشل عابر. */
    data class DrainOutcome(
        val appliedCount: Int = 0,
        val supersededCount: Int = 0,
        val transientFailure: Boolean = false,
        /** سبب الاتصال الدقيق عند فشل عابر (DNS/مهلة/TLS/HTTP). */
        val failureReason: String? = null,
        /**
         * عمليات رُفضت permission_revoked في هذه الدورة — إشارة
         * SyncManager لطلب سحب دلتا فوراً حتى يصل app_users
         * المحدّث فيعمل حارس الجلسة دون انتظار بث/دورة قادمة.
         */
        val permissionRevokedCount: Int = 0
    ) {
        val deliveredCount: Int get() = appliedCount + supersededCount
    }

    // ✅ فجوة #10: serializeNulls حتى يبقى قصد المسح الصريح
    // (JsonNull) عند تخزين الحمولة ودمج التجميع #17 — Gson
    // الافتراضي يحذف null حتى بصيغة JsonNull فيضيع المسح.
    private val gson = GsonBuilder().serializeNulls().create()

    /**
     * قفل التصريف داخل المستودع نفسه: دورة دفع حية واحدة تملك حجوزات
     * `processing`، والاسترداد الشامل/بمهلة لا يفرضه مستدعٍ خارجي
     * (SyncOperationRunner) بل تتحقق منه الدالة نفسها — استرداد إقلاع
     * AutoSyncEngine قد يسبق/يزاحم تصريف WorkManager في العملية نفسها
     * فكان يعيد صفوفاً محجوزة لدورة حية إلى pending فيُرسل مكرراً.
     */
    private val drainMutex = Mutex()

    /**
     * إشارة فشل عابر صريحة لآخر دورة دفع (بند 3): شبكة/408/429/5xx
     * أو فشل دخول كسول. يقرؤها AutoSyncEngine ليصعّد backoff بدل
     * إعادة 30 ثانية ثابتة — عدد المسلَّمة وحده (0) لا يميّز فشل
     * الشبكة من طابور فارغ. تُصفَّر في بداية كل [processPending].
     */
    @Volatile
    var lastDrainHadTransientFailure: Boolean = false
        private set

    /**
     * حجوزات تأثرت اشتقاقياً باعتماد صفوف فائزة في آخر دورة (بند 2)
     * — يستهلكها SyncManager لإعادة حساب المتأثرين بلا رفع، كما
     * بعد السحب. الاعتماد نفسه لا يرفع شيئاً.
     */
    private val adoptedAffectedBookingUuids = mutableSetOf<String>()

    @Synchronized
    fun consumeAdoptedAffectedBookingUuids(): Set<String> {
        val out = adoptedAffectedBookingUuids.toSet()
        adoptedAffectedBookingUuids.clear()
        return out
    }

    @Synchronized
    private fun noteAdoptedAffected(uuids: Set<String>) {
        adoptedAffectedBookingUuids += uuids
    }

    /**
     * actor الجلسة البشرية الحالية: حساب app_users وحده
     * (cloudUserId + credentialsVersion)؛ admin المدمج بلا
     * cloudUserId وغياب الجلسة (WorkManager بعد القطع/قبل
     * الاستعادة) = null بلا أي هوية مخترعة.
     */
    private fun currentSessionActor(): WorkerPushActor? =
        sessionManager.currentUser.value?.let { user ->
            PushWireContract.actorOf(user.cloudUserId, user.credentialsVersion)
        }

    fun getPending(): Flow<List<OutboxEntity>> = outboxDao.getPendingPrimary()

    fun pendingCount(): Flow<Int> = outboxDao.pendingCount()
    fun undeliveredCount(): Flow<Int> = outboxDao.undeliveredCount()
    fun deadLetterCount(): Flow<Int> = outboxDao.deadLetterCount()
    fun pullProtectionCount(): Flow<Int> = outboxDao.pullProtectionCount()

    /**
     * حمولة قبر: `deleted_at` مضبوط بقيمة موجبة (ثوانٍ/ميلي) أو
     * `deleted_at_iso` غير فارغ، بأي من صيغتي الاسم. null الصريح
     * (إحياء) وصفر/فراغ ليست قبراً فلا تنال سماح القبور.
     */
    private fun isTombstonePayload(payload: Map<String, Any>): Boolean {
        fun positive(value: Any?): Boolean = when (value) {
            is Number -> value.toLong() > 0L
            is String -> value.trim().toLongOrNull()?.let { it > 0L } == true
            else -> false
        }
        fun nonBlank(value: Any?): Boolean =
            (value as? String)?.isNotBlank() == true
        return positive(payload["deleted_at"]) ||
            positive(payload["deletedAt"]) ||
            nonBlank(payload["deleted_at_iso"]) ||
            nonBlank(payload["deletedAtIso"])
    }

    suspend fun enqueue(
        entity: String,
        op: String,
        localUuid: String,
        payload: Map<String, Any>,
        base: Map<String, Any?>? = null,
        allowBookingNights: Boolean = false
    ): Long {
        // تطبيع blacklist باتجاهين: اسم السلك القانوني في صف outbox نفسه
        // كي تطابق بوابات/تعارضات hasPendingLocalEdit الاسم المستوعب.
        val canonicalEntity = com.marina.marina.data.sync.SyncWireFields.canonicalEntity(entity)
        // سماح صريح لقبور booking_nights وحدها: ليلة حية مشتقة
        // محلياً على كل جهاز فلا تُرفع إلا بسماح تعديل سعر/تفاوض،
        // أما قبرها (deleted_at مضبوط في الحمولة) فقرار حذف لا
        // يستطيع جهاز آخر اشتقاقه — تقصير حجز نشط بليلة متزامنة
        // كان يدفنها محلياً ويُرفض قبرها هنا فتبقى حية ومفوترة
        // على بقية الأجهزة للأبد. القبر يسافر دائماً بهذا السماح
        // الصريح، والحية تبقى محجوبة بلا allowBookingNights.
        val isBookingNightTombstone = canonicalEntity == "booking_nights" &&
            isTombstonePayload(payload)
        // بوابة الإدراج (تكافؤ Dart): devices لا تُرفع أبداً (تسجيل
        // REST وحده وقد تحمل fcm_token)، وليالي الحجز العادية مشتقة
        // محلياً على كل جهاز فلا تُرفع إلا بسماح صريح من مسار تعديل
        // سعر/تفاوض/حذف حجز أو قبر صريح أعلاه. الرفض قبل أي أثر
        // جانبي (actor/ساعة).
        if (canonicalEntity == "devices" ||
            (canonicalEntity == "booking_nights" && !allowBookingNights &&
                !isBookingNightTombstone)
        ) {
            Log.d(
                "OutboxRepository",
                "بوابة outbox: رُفض إدراج $canonicalEntity/$localUuid (لا رفع)"
            )
            return -1L
        }
        // ✅ (مراجعة 2026-12-30) localUuid فارغ لا يدخل الطابور: هوية
        // المزامنة UUID حصراً، والصف الفارغ كان يُدرج pending بلا ساعة
        // ولا تجميع ثم يُرفع بـ`local_uuid: ""` ليُرفض خادمياً. يُسجَّل
        // تعارضاً مرئياً (الصف المحلي إرثي بلا هوية — إعادة حفظه من
        // المستودع تمنحه UUID) وتُرفض الإضافة قبل أي أثر جانبي.
        if (localUuid.isBlank()) {
            val errorText = BLANK_LOCAL_UUID_MESSAGE
            Log.w("OutboxRepository", "$errorText ($canonicalEntity/$op)")
            runCatchingCancellable {
                val refused = OutboxEntity(
                    entity = canonicalEntity,
                    op = op,
                    localUuid = localUuid,
                    payload = payload.toString(),
                    clientTs = System.currentTimeMillis(),
                    idempotencyKey = null
                )
                if (!syncConflictsDao.hasConflict(
                        refused.entity, refused.localUuid, "blank_local_uuid",
                        refused.payload, errorText
                    )
                ) {
                    syncConflictsDao.insert(
                        SyncConflictEntity(
                            logId = 0L,
                            targetTable = refused.entity,
                            uuid = refused.localUuid,
                            resolution = "blank_local_uuid",
                            localPayload = refused.payload,
                            remotePayload = errorText,
                            createdAt = com.marina.marina.domain.util.HotelTimeEngine
                                .formatIso(System.currentTimeMillis())
                        )
                    )
                }
            }.onFailure { Log.w("OutboxRepository", "تعذر تسجيل رفض localUuid الفارغ", it) }
            // فشل مرئي لا قيمة يتجاهلها المستدعي فيعلن نجاحاً كاذباً:
            // الصف الإرثي يجب أن يُحفظ أولاً بـUUID عشوائي في مستودعه.
            throw IllegalStateException(errorText)
        }
        // ✅ (2026-10-06) أسماء السلك: بعض الأعمدة الخادمية تختلف تسميتها عن
        // المحلية (مثال: `inventory_items.quantity` ↔ `current_quantity`)،
        // والخادم يفلتر الأعمدة غير المعروفة — فكان الرفع يفقد قيمة الكمية
        // ونوع حركة المخزون صامتاً. النقطة هنا واحدة لكل المستودعات.
        val wirePayload = com.marina.marina.data.sync.SyncWireFields.toWire(canonicalEntity, payload)
            .toMutableMap()
        // هوية المزامنة UUID حصراً: id الرقمي وserver_id لا يسافران.
        wirePayload.remove("id")
        wirePayload.remove("server_id")
        wirePayload.remove("serverId")
        // نسبة العملية لمنشئها وقت الإدراج: actor جلسة app_users
        // الحالية يُحفظ بمفتاح محجوز ويستخرجه PushWireContract عند
        // الإرسال. admin المدمج/غياب جلسة بشرية = بلا actor (لا
        // اختراع هوية)، وأي actor وارد في الحمولة يُستبدل/يُحذف فلا
        // يبقى منشئ سابق عالقاً بعد تجميع تعديل مستخدم آخر (#17).
        // عند التجميع يغلب actor الأصلي المحفوظ (كأساس الدمج الثلاثي)
        // فلا تُغسل نسبة عملية منشئ سُحبت صلاحيته بتعديل لاحق من غيره،
        // وغياب الأصلي (admin) يتبنى actor المعدِّل البشري اللاحق.
        wirePayload.remove(PushWireContract.ACTOR_PAYLOAD_KEY)
        currentSessionActor()?.let { actor ->
            wirePayload[PushWireContract.ACTOR_PAYLOAD_KEY] =
                PushWireContract.actorPayloadValue(actor)
        }
        // ✅ الدمج الثلاثي: لقطة ما قبل التعديل تُحفظ داخل الحمولة
        // بمفتاح محجوز ويستخرجها PushWireContract عند الدفع إلى حقل
        // `base` في العملية (للتحديث فقط). بلا لقطة يبقى LWW الحالي.
        wirePayload.remove(PushWireContract.BASE_PAYLOAD_KEY)
        // أساس احتياطي من ancestor آخر نسخة معروفة خادمياً عند غياب
        // لقطة المنتج الصريحة — الصريحة تغلب دائماً.
        val effectiveBase = if (op == "update" && base.isNullOrEmpty()) {
            syncIngestorRegistry.ancestorBase(canonicalEntity, localUuid)
        } else {
            base
        }
        if (op == "update" && !effectiveBase.isNullOrEmpty()) {
            @Suppress("UNCHECKED_CAST")
            val wireBase = com.marina.marina.data.sync.SyncWireFields.toWire(
                canonicalEntity,
                effectiveBase.filterValues { it != null } as Map<String, Any>
            ).toMutableMap()
            wireBase.remove("id")
            wireBase.remove("server_id")
            wireBase.remove("serverId")
            if (wireBase.isNotEmpty()) {
                wirePayload[PushWireContract.BASE_PAYLOAD_KEY] = wireBase
            }
        }
        if (localUuid.isNotBlank()) wirePayload["local_uuid"] = localUuid
        // ليلة مسموحة صراحة (تعديل سعر أو قبر) تحمل علامة السماح
        // في حمولتها نفسها فلا يخفيها مسح الإرثي قبل الدفع
        // (hideLegacyDevicesAndNights) ولا تُدمج بلا علامة ولا
        // تُحجب إعادة محاولتها اليدوية كمدفون إرثي.
        if (canonicalEntity == "booking_nights" &&
            (allowBookingNights || isBookingNightTombstone)
        ) {
            wirePayload[PushWireContract.UPLOAD_BOOKING_TOTALS_KEY] = 1
        }
        // ✅ (فجوة #14) رفقاء UUID للروابط الرقمية تُملأ في الحمولة هنا —
        // نقطة واحدة لكل المستودعات — من الصف المحلي المرتبط (تحميل
        // داخلي بالرقم المحلي؛ الرابط العابر للأجهزة هو الرفيق وحده).
        enrichUuidCompanions(canonicalEntity, localUuid, wirePayload)
        // ✅ (فجوة #19) bump الـvectorClock عند الإدراج وحفظه في الكيان
        // المحلي فوراً — كان يُبنى عند الدفع فقط ولا يُحفظ، فتعديلات
        // محلية متتالية قبل الدفع تحمل القاعدة نفسها +1 فيضعف كشف
        // التزامن وحسم تعادل last_modified. فشل الحفظ لا يمنع الإدراج:
        // الحمولة تحمل الساعة المرفوعة على أي حال.
        // قاعدة الـbump: merge(ساعة الحمولة، ساعة الصف المخزنة) ثم
        // +1 — الحمولة وحدها قد تكون أقدم من الصف (نموذج مجال بلا
        // ساعة) فترجع الساعة للوراء وتُصفّر تاريخاً محفوظاً.
        val deviceId = preferences.getDeviceId().orEmpty()
        var bumpedClock: String? = null
        if (deviceId.isNotBlank() && localUuid.isNotBlank()) {
            val rawClock = (wirePayload["vector_clock"] as? String)
                ?: (wirePayload["vectorClock"] as? String)
            val storedClock = runCatchingCancellable {
                syncIngestorRegistry.storedVectorClock(canonicalEntity, localUuid)
            }.onFailure {
                Log.w("OutboxRepository", "تعذر قراءة vectorClock المخزنة لـ$canonicalEntity/$localUuid", it)
            }.getOrNull()
            bumpedClock = com.marina.marina.data.sync.VectorClock.bump(
                com.marina.marina.data.sync.VectorClock.merge(rawClock, storedClock),
                deviceId
            )
            wirePayload["vector_clock"] = bumpedClock
            wirePayload.remove("vectorClock")
        }
        val outbox = OutboxEntity(
            entity = canonicalEntity,
            op = op,
            localUuid = localUuid,
            payload = gson.toJson(wirePayload),
            clientTs = System.currentTimeMillis(),
            // Each mutation has its own key; retries reuse this persisted row/key.
            idempotencyKey = "${canonicalEntity}_${op}_${localUuid}_${UUID.randomUUID()}"
        )
        // ✅ (فجوة #17 + تدقيق 2026-12-20 بند 9) تجميع ذرّي: تعديلات
        // متتالية على الكيان نفسه قبل أي إرسال (attempts=0) تندمج في
        // أحدث صف معلّق بدل تضخيم الطابور — الحمولات تُدمج (الأحدث
        // يغلب، وnull الصريح قصد مسح) كي لا تمحو حمولة جزئية لقطة
        // إنشاء كاملة. القراءة والدمج والكتابة/الإدراج داخل معاملة
        // DAO واحدة (coalesceOrInsert): خارجها كان enqueueان
        // متزامنان يدمجان فوق اللقطة نفسها فيضيع حقل أحدهما.
        val queuedId = outboxDao.coalesceOrInsert(
            canonicalEntity, localUuid, op, outbox.clientTs, outbox,
            PushWireContract.BASE_PAYLOAD_KEY,
            PushWireContract.UPLOAD_BOOKING_TOTALS_KEY,
            PushWireContract.ACTOR_PAYLOAD_KEY
        )
        // مرآة الساعة على الصف المحلي تُحفظ بعد إدراج الصف لا قبله: كان
        // الحفظ السابق يبقى بعد فشل الإدراج فيحمل الصف درجةً لم تُوضع
        // في الطابور.
        bumpedClock?.let { bumped ->
            runCatchingCancellable { syncIngestorRegistry.persistVectorClock(canonicalEntity, localUuid, bumped) }
                .onFailure { Log.w("OutboxRepository", "تعذر حفظ vectorClock محلياً لـ$canonicalEntity/$localUuid", it) }
        }
        return queuedId
    }

    /**
     * ✅ (فجوة #14) ملء رفقاء UUID الغائبة للروابط الرقمية المعروفة من
     * الصف المحلي المرتبط. الرفيق الحاضر لا يُمس؛ والرقم بلا صف محلي
     * (رابط قديم ميت) يبقى بلا رفيق — لا اختراع هوية. register_id لا
     * جدول سجلات متزامناً له فرفيقه register_uuid مسؤولية الكاتب.
     * الرفيق الحاضر/المملوء يُحفظ في عمود الصف المحلي أيضاً (تكامل
     * #14) فلا يبقى NULL على جهاز المنشئ رغم وصوله D1.
     */
    private fun enrichUuidCompanions(
        entity: String,
        localUuid: String,
        payload: MutableMap<String, Any>
    ) {
        fun persist(uuidKey: String, value: String) {
            runCatching {
                syncIngestorRegistry.persistUuidCompanion(entity, localUuid, uuidKey, value)
            }.onFailure {
                Log.w("OutboxRepository", "تعذر حفظ رفيق UUID محلياً لـ$entity/$localUuid/$uuidKey", it)
            }
        }
        fun fill(idKeys: List<String>, uuidKey: String, parentEntity: String?) {
            val present = payload[uuidKey] as? String
            if (!present.isNullOrBlank()) {
                persist(uuidKey, present)
                return
            }
            if (parentEntity == null) return
            val localId = idKeys.firstNotNullOfOrNull { key ->
                when (val value = payload[key]) {
                    is Number -> value.toLong()
                    is String -> value.toLongOrNull()
                    else -> null
                }
            } ?: return
            syncIngestorRegistry.localUuidByLocalId(parentEntity, localId)
                ?.let {
                    payload[uuidKey] = it
                    persist(uuidKey, it)
                }
        }
        when (entity) {
            "expenses" -> fill(
                listOf("cash_transaction_id", "cashTransactionId"),
                "cash_transaction_uuid", "cash_transactions"
            )
            "payments" -> {
                fill(
                    listOf("cash_transaction_local_id", "cashTransactionLocalId"),
                    "cash_transaction_uuid", "cash_transactions"
                )
                fill(
                    listOf("received_by_user_id", "receivedByUserId"),
                    "received_by_user_uuid", "app_users"
                )
            }
            "cash_transactions" -> {
                val referenceEntity = when (
                    (payload["reference_type"] as? String)?.trim()?.lowercase()
                ) {
                    "payment", "payments" -> "payments"
                    "expense", "expenses" -> "expenses"
                    "booking", "bookings" -> "bookings"
                    "debt", "debts" -> "debts"
                    "salary_withdrawal", "salary_withdrawals" -> "salary_withdrawals"
                    "cash_transaction", "cash_transactions" -> "cash_transactions"
                    "room", "rooms" -> "rooms"
                    "employee", "employees" -> "employees"
                    "booking_night", "booking_nights" -> "booking_nights"
                    "inventory_item", "inventory_items" -> "inventory_items"
                    "blacklist", "blacklist_entries" -> "blacklist"
                    else -> null
                }
                fill(listOf("reference_id", "referenceId"), "reference_uuid", referenceEntity)
                fill(listOf("created_by", "createdBy"), "created_by_uuid", "app_users")
                // register_uuid بلا جدول هدف: قيمة الكاتب تُحفظ محلياً كما هي.
                (payload["register_uuid"] as? String)?.takeIf { it.isNotBlank() }
                    ?.let { persist("register_uuid", it) }
            }
            "inventory_transactions" -> fill(
                listOf("user_id", "userId"), "user_uuid", "app_users"
            )
            "salary_withdrawals" -> fill(
                listOf("expense_id", "expenseId"), "expense_uuid", "expenses"
            )
            "payment_voids" -> fill(
                listOf("original_payment_id", "originalPaymentId"),
                "original_payment_uuid", "payments"
            )
            "audit_logs" -> fill(
                listOf("entity_id", "entityId"), "entity_uuid",
                (payload["entity_type"] as? String)?.trim()?.takeIf { it.isNotEmpty() }
            )
        }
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
    suspend fun enqueueObject(
        entity: String,
        op: String,
        localUuid: String,
        payloadObject: Any,
        baseObject: Any? = null,
        allowBookingNights: Boolean = false
    ): Long {
        val payload = com.marina.marina.data.sync.SyncEntityGson.toMap(payloadObject)
        // ✅ (فجوة #10) إعادة حقول null المحذوفة من تسلسل Gson مفاتيحَ
        // حاضرة صريحة — لقطة الكيان الكاملة هي مصدر قصد المسح،
        // وPushWireContract يبقيها عند التحديث فقط فلا ينكسر الإدراج.
        val withExplicitNulls = payload + explicitNullFields(payloadObject, payload.keys)
        // ✅ الدمج الثلاثي: الكيان/النموذج قبل التعديل كما قرأه
        // المستودع قبل كتابته المحلية — مصدر base الوحيد الصادق،
        // فالصف المحلي بعد الكتابة يحمل القيم الجديدة نفسها.
        val base = baseObject?.let { com.marina.marina.data.sync.SyncEntityGson.toMap(it) }
        return enqueue(entity, op, localUuid, withExplicitNulls, base, allowBookingNights)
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
    suspend fun processPending(): Int = processPendingDetailed().deliveredCount

    /** كـ[processPending] لكن بحصيلة صادقة: مطبَّق/متجاوز/فشل عابر. */
    suspend fun processPendingDetailed(): DrainOutcome =
        // تصريفان متزامنان (يدوي/WorkManager/إقلاع) يتسلسلان هنا حتى
        // لو لم يمرّا بقفل SyncOperationRunner: الثاني ينتظر ثم يرى
        // ما بقي معلّقاً، فلا استرداد يفك حجز دورة حية ولا إرسال مكرر.
        drainMutex.withLock { processPendingDetailedLocked() }

    private suspend fun processPendingDetailedLocked(): DrainOutcome {
        lastDrainHadTransientFailure = false
        // استرداد كل processing قبل أي شيء: قفل التصريف بيدنا الآن
        // فلا دورة حية تملك حجزاً، وكل محجوز يتيم من دورة أُلغيت/
        // انهارت. استرداد المهلة وحده كان يترك العالق خمس دقائق
        // يبدو فيها الرفع ناجحاً بصفر.
        runCatchingCancellable { outboxDao.recoverStaleProcessing() }
            .onFailure { Log.w("OutboxRepository", "تعذر استرداد processing العالق", it) }
        // إخفاء إرثي devices/ليالٍ عادية قبل قراءة المعلّق (لا حذف).
        runCatchingCancellable { outboxDao.hideLegacyDevicesAndNights() }
            .onFailure { Log.w("OutboxRepository", "تعذر إخفاء صفوف outbox الإرثية", it) }
        // استعادة مدفون خطأ عقد base تلقائياً بترتيب الإنشاء وبنفس
        // مفاتيح idempotency (لا ازدواج): إدراج الدفعة ثم تحديث
        // إلغائها ثم payment_voids ثم المصروف — كل الكيانات.
        runCatchingCancellable {
            // ضجيج العلامة الداخلية التاريخي يُخفى بلا حذف (الترحيل
            // 83→84 يخفي القائم عند الترقية؛ هذا يغطي قاعدة مستعادة
            // تحمل الصف ظاهراً). الصفوف ذات حقل مجهول تبقى ظاهرة.
            syncConflictsDao.hideInternalDroppedFlagConflicts(
                System.currentTimeMillis()
            )
            syncConflictsDao.deleteDuplicateConflicts()
            outboxDao.getDeadLetterContractErrors().forEach { buried ->
                outboxDao.retryDeadLetter(buried.id)
            }
            // تعارض dead-letter بلا صف معلّق/مدفون مقابله: الصف وصل
            // الخادم ونُظّف من الطابور أو تُجاهل صراحة — سجل تاريخي
            // يُنظَّف تلقائياً بدل بقائه في كل تقرير (2026-12-20).
            // بعد إعادة المدفون للطابور أعلاه فلا يُحذف تعارضه وهو
            // عائد للمحاولة، والتعارضات الحقيقية لا تُمس.
            syncConflictsDao.deleteOrphanedDeadLetterConflicts()
        }.onFailure { Log.w("OutboxRepository", "تعذرت استعادة مدفون خطأ العقد", it) }
        // استعادة مدفون خطأ العقد قد تعيد صفاً إرثياً محظوراً:
        // إخفاء ثانٍ قبل قراءة المعلّق يغلق الباب.
        runCatchingCancellable { outboxDao.hideLegacyDevicesAndNights() }
            .onFailure { Log.w("OutboxRepository", "تعذر إخفاء صفوف outbox الإرثية", it) }
        val pending = outboxDao.getPendingPrimary().first()
        if (pending.isEmpty()) return DrainOutcome()

        // ✅ لا دفن بالمحاولات (بندا 3 و8): كان صف attempts>=5 يُدفن
        // ولو كانت محاولاته كلها فشل شبكة/عطل خادمي عابر. الآن الدفن
        // للرفض الدائم الصريح لكل عملية وحده (validation_error/
        // conflict) أو حمولة تالفة موثّقة — العابر يبقى pending مع
        // backoff متصاعد وسقف WorkManager، فلا فقد صامت أبداً.

        // الدخول الكسول: أول دفعة تضمن توكن JWT خادمياً (admin/admin
        // افتراضياً من CloudflareConfig) — تكافؤ lazy init في Flutter.
        if (!syncService.ensureLoggedIn()) {
            // لا شبكة الآن — الصفوف بقيت pending أصلاً. لا تُسجّل محاولة دفع
            // ولا تغيّر الحالة ما لم يبدأ طلب دفع فعلي.
            lastDrainHadTransientFailure = true
            return DrainOutcome(
                transientFailure = true,
                failureReason = syncService.lastFailureReason
            )
        }

        val deviceId = preferences.getDeviceId().orEmpty().ifEmpty { "unknown-origin" }
        // لا actor احتياطي من جلسة الإرسال: صف إرثي/مستعاد بلا منشئ
        // محفوظ يُرسل بلا actor كما هو، فنسبته لمن يجلس الآن غسلٌ
        // لنسبة عملية قد تكون لمن سُحبت صلاحيته. المنشئ المحفوظ وقت
        // الإدراج وحده يسافر، وإعادة المحاولة اليدوية الصريحة وحدها
        // تجدّده بجلسة المعيد (retryDeadLetter).
        var applied = 0
        var superseded = 0
        var permissionRevoked = 0
        var failureReason: String? = null

        try {
        pending.chunked(CloudflareConfig.PUSH_BATCH_SIZE).forEach { chunk ->
            // 1) مطالبة ذرّية بالصفوف ثم إعادة قراءتها (#17): التجميع قد
            //    يكون حدّث الحمولة بعد قراءة القائمة، والمطالبة تمنع أي
            //    تجميع لاحق — فالحمولة المرسلة هي الأحدث حتماً. صف فشلت
            //    مطالبته (حُجز/سُلّم من دورة أخرى) يُتخطى بلا إرسال مكرر.
            val batch = chunk.mapNotNull { row ->
                if (outboxDao.claimProcessing(
                        row.id, System.currentTimeMillis(), WORKER_NAME
                    ) == 1
                ) {
                    outboxDao.getById(row.id)
                } else {
                    null
                }
            }
            if (batch.isEmpty()) return@forEach

            // حمولة تالفة (بند 14): لا عملية شبه فارغة ولا أصفار —
            // دفن موثّق بتعارض مرئي، وبقية الدفعة تُرفع كالمعتاد.
            val sendable = mutableListOf<OutboxEntity>()
            val operations = mutableListOf<com.marina.marina.data.remote.WorkerPushOperation>()
            for (row in batch) {
                try {
                    operations += PushWireContract.buildOperation(row, deviceId)
                    sendable += row
                } catch (corrupt: com.marina.marina.data.sync.SyncJsonValues.PayloadCorruptException) {
                    val errorText = "payload_corrupt: ${corrupt.message}"
                    recordConflict(row, "payload_corrupt", errorText)
                    outboxDao.markDeadLetterPrimary(row.id, errorText)
                    outboxDao.markProcessing(
                        row.id, "completed", System.currentTimeMillis(), WORKER_NAME
                    )
                }
            }
            if (sendable.isEmpty()) return@forEach
            val batchRows = sendable
            // عدّاد الانطلاق قبل الإصدار: المفتاح قد يصل الخادم ولو
            // ضاع الرد، فلا تجميع لحمولة جديدة تحته بعد الآن (بند 3).
            batchRows.forEach { row -> outboxDao.recordPushDispatch(row.id) }
            // عدّاد سقف الدفن لا يزيد إلا برد HTTP فعلي غير عابر —
            // الخدمة تستدعي هذا مرة واحدة عند وصوله فقط.
            val response = syncService.push(operations) {
                batchRows.forEach { row -> outboxDao.recordHttpAttempt(row.id) }
            }

            response.fold(
                onSuccess = { body ->
                    // مطابقة بالمفتاح حصراً: fallback بالفهرس كان
                    // يسلّم/يدفن صفاً بنتيجة غيره عند خرق العقد
                    // (نتيجة مفقودة/مجهولة المفتاح) فيضيع تعديله
                    // صامتاً. مفتاح مكرر متضارب = لا نتيجة موثوقة.
                    val resultsByKey = body.results.orEmpty()
                        .filter { !it.idempotencyKey.isNullOrBlank() }
                        .groupBy { it.idempotencyKey.orEmpty() }
                    val byKey = resultsByKey
                        .filterValues { it.size == 1 }
                        .mapValues { it.value.single() }
                    batchRows.forEachIndexed { index, row ->
                        val opResult = byKey[operations[index].idempotencyKey]
                        when {
                            opResult == null -> {
                                // الخادم لم يُرجع نتيجة للعملية: عطل
                                // عابر (بند 8) — لا حرق محاولة ولا دفن،
                                // وتصعيد backoff كأي فشل عابر.
                                outboxDao.markAttemptError(row.id, "missing push result")
                                outboxDao.unrecordHttpAttempt(row.id)
                                lastDrainHadTransientFailure = true
                                failureReason = "missing push result"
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
                                    } catch (e: CancellationException) {
                                        throw e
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
                                // ✅ عقد #20/#9: نجاح مع حقول مسقَطة أو
                                // تخطي duplicate لنفس local_uuid ليس
                                // صامتاً — يُسجَّل تعارضاً مرئياً قبل
                                // التسليم. إعادة التشغيل بنفس المفتاح
                                // (skipped) لا تكرر التسجيل.
                                if (opResult.skipped != true) {
                                    // مفاتيح التحكم الداخلية تُصفّى قبل
                                    // التسجيل: إسقاطها وحده ليس تعارضاً،
                                    // وأي حقل مجهول مرافق يبقى مرئياً.
                                    PushWireContract.visibleDroppedFields(opResult.droppedFields)
                                        .takeIf { it.isNotEmpty() }?.let { dropped ->
                                            recordConflict(
                                                row, "dropped_fields",
                                                "dropped_fields: ${dropped.joinToString(", ")}",
                                                resolution = "dropped_fields:${dropped.joinToString(",")}"
                                            )
                                        }
                                    if (opResult.status == "duplicate") {
                                        recordConflict(
                                            row, "duplicate",
                                            "duplicate: local_uuid already exists on server; payload skipped",
                                            resolution = "duplicate:local_uuid"
                                        )
                                    }
                                    // ✅ خسارة سباق متزامن على الخادم:
                                    // الطفرة لم تُطبَّق وقيمة الفائز
                                    // بقيت — تعارض مرئي بقرار
                                    // المستخدم، لا تسليم صامت كأن
                                    // التعديل وصل. إعادة التشغيل
                                    // بالمفتاح نفسه (skipped) لا تكرر
                                    // التسجيل.
                                    if (opResult.status == "lost_race") {
                                        recordConflict(
                                            row, "lost_race",
                                            "lost_race: concurrent server write won; local edit not applied",
                                            resolution = "lost_race:optimistic_guard"
                                        )
                                    }
                                    // ✅ الدمج الثلاثي: حقول صدمت تغييراً
                                    // خادمياً وبقيت قيمتها الخادمية —
                                    // تعارض مرئي بقرار المستخدم لا طمس
                                    // صامت. بقية الحقول دُمجت وسُلّمت.
                                    opResult.mergeConflicts?.takeIf { it.isNotEmpty() }?.let { fields ->
                                        recordConflict(
                                            row, "three_way_merge",
                                            "three_way_merge: server value kept for ${fields.joinToString(", ")}",
                                            resolution = "three_way_merge:${fields.joinToString(",")}"
                                        )
                                    }
                                    // ✅ حسم LWW لصالح الخادم (superseded):
                                    // العملية لم تُطبَّق وبقيت نسخة
                                    // الخادم — تعارض مرئي كخسارة السباق.
                                    if (opResult.isSuperseded() &&
                                        opResult.status != "lost_race"
                                    ) {
                                        recordConflict(
                                            row, "superseded",
                                            "superseded: server version kept; local edit not applied",
                                            resolution = "superseded:lww"
                                        )
                                    }
                                }
                                // ✅ اعتماد نسخة الخادم الفائزة محلياً
                                // (بند 2): merged/lost_race/duplicate/
                                // superseded تعني أن الصف المحلي لم يعد
                                // نسخة الخادم، والسحب التالي لن يصلحه
                                // (استبعاد جهازنا + مؤشر تجاوز طابعه).
                                // يُعتمد الصف المضمّن في النتيجة إن حضر
                                // وإلا يُجلب بفلتر كيان/UUID، بتجاوز LWW
                                // لهذا الصف. إعادة التشغيل skipped
                                // تعيد الاعتماد (idempotent) دون تكرار
                                // تسجيل التعارض أعلاه.
                                var adoptionVerified = !needsServerWinnerAdoption(opResult)
                                if (needsServerWinnerAdoption(opResult)) {
                                    val adopted = adoptServerWinner(row, opResult)
                                    adoptionVerified = adopted
                                    if (!adopted && opResult.skipped != true) {
                                        recordConflict(
                                            row, "adoption_failed",
                                            "server winner adoption failed for status=${opResult.status}; local row may diverge until full pull",
                                            resolution = "adoption_failed:${opResult.status ?: "merged"}"
                                        )
                                    }
                                }
                                // ancestor بعد رفع مطبَّق نظيف: الحمولة
                                // المرسلة هي آخر نسخة معروفة خادمياً.
                                // المتجاوز/المدموج بصراع اعتمد نسخة
                                // الخادم عبر ingestServerWinner فحفظها
                                // مسار السحب؛ والحذف المؤكد يزيله.
                                if (!isSupersededOutcome(opResult) &&
                                    opResult.mergeConflicts.isNullOrEmpty() &&
                                    PushWireContract.visibleDroppedFields(opResult.droppedFields).isEmpty()
                                ) {
                                    runCatchingCancellable {
                                        if (PushWireContract.mapOperation(row.op) == "delete") {
                                            syncIngestorRegistry.deleteAncestor(
                                                row.entity, row.localUuid
                                            )
                                        } else {
                                            syncIngestorRegistry.saveAncestor(
                                                row.entity, row.localUuid,
                                                PushWireContract.decodePayload(row.payload),
                                                mergeExisting = true
                                            )
                                        }
                                    }.onFailure {
                                        Log.w(
                                            "OutboxRepository",
                                            "تعذر حفظ ancestor بعد رفع ${row.entity}/${row.localUuid}",
                                            it
                                        )
                                    }
                                }
                                outboxDao.markDeliveredPrimary(row.id)
                                outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
                                if (isSupersededOutcome(opResult)) {
                                    superseded++
                                } else {
                                    applied++
                                    // وصل الصف الخادم مطبَّقاً: أي تعارض
                                    // dead-letter تاريخي له حُسم، فيُنظَّف
                                    // فوراً ولا ينتظر مسح اليتيم.
                                    syncConflictsDao.deleteResolvedDeadLetterConflicts(
                                        row.entity, row.localUuid
                                    )
                                    // رفع نظيف مطبَّق لنفس الصف تحققٌ أن
                                    // المحلي صار نسخة الخادم: تعارض
                                    // adoption_failed:merged التاريخي له
                                    // يُخفى بلا حذف. merged نفسه لا يخفي
                                    // (اعتماده الناجح يخفي عبر ingestor،
                                    // وفشله سجّل صفاً جديداً تواً)، وإعادة
                                    // التشغيل skipped لا تخفي وحدها.
                                    if (opResult.skipped != true &&
                                        opResult.status != "merged" &&
                                        adoptionVerified
                                    ) {
                                        runCatchingCancellable {
                                            syncConflictsDao.hideAdoptionFailedMerged(
                                                row.entity, row.localUuid,
                                                System.currentTimeMillis()
                                            )
                                        }.onFailure {
                                            Log.w(
                                                "OutboxRepository",
                                                "تعذر إخفاء adoption_failed تاريخي لـ${row.entity}/${row.localUuid}",
                                                it
                                            )
                                        }
                                    }
                                }
                            }
                            isDuplicateRejection(opResult) -> {
                                // ✅ (فجوة #9) duplicate: نفس الهوية
                                // الطبيعية موجودة خادمياً — تكرار حميد لا
                                // يُعاد حتى dead-letter. يُسلَّم الصف
                                // (يُرفع تجميد السحب) ويُسجَّل تعارضاً
                                // مرئياً بالقيد المسمى في العقد.
                                val errorText = "duplicate" +
                                    (opResult.constraint?.let { " ($it)" } ?: "") +
                                    ": ${opResult.error ?: "rejected"}"
                                recordConflict(
                                    row, "duplicate", errorText,
                                    resolution = "duplicate:${opResult.constraint ?: "natural_key"}"
                                )
                                // ✅ اعتماد الفائز (بند 2): الصف
                                // المضمّن إن أعاده Worker (هويته قد
                                // تختلف — مفتاح طبيعي) وإلا جلب
                                // بهويتنا إن كان التكرار لنفس UUID.
                                // غياب الصفين يبقي التعارض المرئي
                                // وحده — لا اختراع هوية فائز.
                                adoptServerWinner(row, opResult, allowDifferentUuid = true)
                                outboxDao.markDeliveredPrimary(row.id)
                                outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
                                superseded++
                            }
                            isPermanentRejection(opResult) -> {
                                // Permanent rejections are terminal for this idempotency
                                // key. Never fetch a generic pull page here: the row may
                                // be outside that page, and retrying it can create an
                                // unbounded rejection/reconciliation loop on small devices.
                                if (isPermissionRevokedStatus(opResult.status)) {
                                    // سحب صلاحية المنفّذ: رفض دائم مرئي
                                    // بلا تسوية تلقائية (LOCAL_ADOPT
                                    // كان سيعيد الإرسال بهوية الجلسة
                                    // الحالية وSERVER_ADOPT يطمس
                                    // التعديل المحلي) وبلا حرق
                                    // محاولات — العيب في الصلاحية لا
                                    // في الصف. يبقى dead-letter +
                                    // تعارضاً مرئياً، وإعادة المحاولة
                                    // اليدوية بعد إعادة المنح/الدخول
                                    // تجدّد actor (retryDeadLetter).
                                    val errorText = permissionRevokedErrorText(opResult)
                                    Log.w(
                                        "OutboxRepository",
                                        "$errorText (${row.entity}/${row.localUuid})"
                                    )
                                    recordConflict(
                                        row, PERMISSION_REVOKED_STATUS, errorText
                                    )
                                    outboxDao.unrecordHttpAttempt(row.id)
                                    outboxDao.markDeadLetterPrimary(row.id, errorText)
                                    outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
                                    permissionRevoked++
                                } else {
                                    val errorText = "${opResult.status}" +
                                        (opResult.constraint?.let { " ($it)" } ?: "") +
                                        ": ${opResult.error ?: "rejected"}"
                                    // ✅ P0.5 (PLAN_SYNC_FIELDS_CALCULATIONS.md §3-DoD):
                                    // تسوية الرفض الدائم (LOCAL_ADOPT/SERVER_ADOPT/MANUAL)
                                    // بحارس حدّي يمنع الحلقة: بعد 3 محاولات bump يصبح
                                    // القرار MANUAL نهائياً — وفشل جلب النسخة الخادمية
                                    // يعني MANUAL (السلوك السابق) كما هو.
                                    val reconciled = reconcilePermanentRejection(row, deviceId, errorText)
                                    if (!reconciled) {
                                        recordConflict(row, opResult.status ?: "rejected", errorText)
                                    }
                                    outboxDao.markDeadLetterPrimary(row.id, errorText)
                                    outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
                                }
                            }
                            else -> {
                                // خطأ عابر خادمي (internal_error/حالة
                                // مجهولة/خطأ عقد قابل للإصلاح، بند 8):
                                // لا حرق محاولة ولا دفن مهما تكرر —
                                // الدفن للرفض الدائم وحده. يبقى pending
                                // مع تصعيد backoff، وسقف WorkManager
                                // يمنع إعادة أبدية ساخنة.
                                var errorText = opResult.error ?: "temporary failure"
                                val contractError = isRecoverableContractError(opResult)
                                if (contractError) {
                                    // خطأ عقد قابل للإصلاح له سقف متتالٍ: بلا سقف
                                    // كان الصف يُعاد إرساله كل دورة (الدفن
                                    // بالمحاولات أُلغي) فلا يُدفن ولا يظهر
                                    // للمراجعة أبداً. العدّ في نص الخطأ المحفوظ.
                                    val count = priorContractErrorCount(row.primaryLastError) + 1
                                    errorText = if (count >= MAX_CONTRACT_ERROR_RETRIES) {
                                        "$CONTRACT_ERROR_LIMIT_PREFIX ($count/$MAX_CONTRACT_ERROR_RETRIES): ${opResult.error ?: "rejected"}"
                                    } else {
                                        contractErrorText(count, opResult.error)
                                    }
                                }
                                if (contractError && errorText.startsWith(CONTRACT_ERROR_LIMIT_PREFIX)) {
                                    Log.w("OutboxRepository", "خطأ عقد استنفد السقف لـ${row.entity}/${row.localUuid}: $errorText")
                                    recordConflict(row, "contract_error_limit", errorText)
                                    outboxDao.markDeadLetterPrimary(row.id, errorText)
                                    outboxDao.markProcessing(row.id, "completed", System.currentTimeMillis(), WORKER_NAME)
                                    return@forEachIndexed
                                }
                                outboxDao.markAttemptError(row.id, errorText)
                                outboxDao.unrecordHttpAttempt(row.id)
                                lastDrainHadTransientFailure = true
                                failureReason = errorText
                                outboxDao.markProcessing(row.id, "pending", System.currentTimeMillis(), WORKER_NAME)
                            }
                        }
                    }
                },
                onFailure = { error ->
                    // ✅ لا دفن شبكي (بند 3): فشل عابر (لا رد/408/429/
                    // 5xx) يعيد الصفوف pending دون عدّ محاولة ودون
                    // دفن مهما تكرر، مع إشارة صريحة لتصعيد backoff.
                    // رد HTTP غير عابر (4xx) حُسبت محاولته في الخدمة
                    // فيخضع لسقف الدفن وحده.
                    // فشل دفعة كاملة (شبكة أو HTTP 4xx/5xx) عابر
                    // دائماً لأغراض الدفن (بند 8): 401/403/404 عقد/
                    // اعتمادات، و400 قد يكون صفاً واحداً يسمّم الدفعة
                    // — دفن الكل بعد 5 ردود يفقد بيانات سليمة. الرفض
                    // الدائم يصل نتيجةً لكل عملية على حدة فيُدفن وحده.
                    lastDrainHadTransientFailure = true
                    failureReason = (error as? PushFailureException)?.userReason
                        ?: error.message
                    batchRows.forEach { row ->
                        outboxDao.markAttemptError(row.id, error.message ?: "network error")
                        outboxDao.markProcessing(row.id, "pending", System.currentTimeMillis(), WORKER_NAME)
                    }
                }
            )
        }

        } catch (failure: Throwable) {
            // إلغاء الدورة (إيقاف نظام/خدمة) أو أي فشل غير متوقع
            // يقطعها بعد الحجز (تسوية/تسجيل تعارض/خطأ برمجي) لا
            // يترك صفوفاً محجوزة processing عالقة تستبعدها الدورة
            // التالية: تُعاد pending فوراً في سياق غير قابل للإلغاء
            // وحده (NonCancellable بلا تبديل dispatcher — التبديل
            // يعيد رمي الإلغاء عند العودة فيُسقط ما بعد الكتابة)،
            // ثم يُعاد رمي الفشل الأصلي كما هو. إعادة الرفع بنفس
            // مفتاح idempotency آمنة ولو كان الطلب وصل الخادم.
            // فشل الاسترداد نفسه يُسجَّل ولا يطمس الفشل الأصلي،
            // واسترداد بداية الدورة التالية يلتقط ما بقي.
            withContext(NonCancellable) {
                runCatching { outboxDao.recoverStaleProcessing() }
                    .onFailure {
                        Log.w("OutboxRepository", "تعذر استرداد processing بعد قطع الدورة", it)
                    }
            }
            throw failure
        }

        // Fully delivered rows can finally leave the queue.
        outboxDao.cleanupDelivered()
        return DrainOutcome(
            applied, superseded, lastDrainHadTransientFailure, failureReason,
            permissionRevokedCount = permissionRevoked
        )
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
    suspend fun recoverStaleProcessing(): Int {
        // القفل تفرضه الدالة نفسها: إن كانت دورة تصريف حية تملكه
        // فحجوزاتها ليست يتيمة — يُتخطى الاسترداد (الدورة نفسها
        // استردت عند بدئها وتسترد عند قطعها) بدل فك حجزها وإرسال
        // مكرر. بلا دورة حية يُسترد الكل تحت القفل فلا سباق مطالبة.
        if (!drainMutex.tryLock()) return 0
        return try {
            outboxDao.recoverStaleProcessing()
        } finally {
            drainMutex.unlock()
        }
    }

    /**
     * ✅ (فجوة #27) استرداد `processing` العالق بمهلة 5 دقائق داخل
     * العملية الحية — يُستدعى في بداية كل دورة دفع وقبل بوابة السحب.
     * @return عدد الصفوف المستردة إلى pending.
     */
    suspend fun recoverTimedOutProcessing(
        nowMillis: Long = System.currentTimeMillis()
    ): Int {
        // كالاسترداد الشامل: حجز دورة حية قد يتجاوز المهلة على شبكة
        // بطيئة، فلا يُفك من تحتها؛ بوابة السحب/الرفع تستدعيه بلا
        // دورة حية (قفل العملية) فيعمل كالمعتاد.
        if (!drainMutex.tryLock()) return 0
        return try {
            outboxDao.recoverStaleProcessingBefore(nowMillis - PROCESSING_TIMEOUT_MS)
        } finally {
            drainMutex.unlock()
        }
    }

    /**
     * Dead-letter rows for manual review/retry.
     * These are local-origin rows that exhausted retries or got permanent rejections.
     */
    fun getDeadLetter(): Flow<List<OutboxEntity>> = outboxDao.getDeadLetterPrimary()

    /**
     * Retry a dead-letter row by resetting it to pending for re-push.
     *
     * إعادة المحاولة قرار يدوي صريح ممن يجلس الآن: actor المحفوظ
     * يُجدَّد بجلسة المعيد (بعد إعادة منح الصلاحية/الدخول تغيّرت
     * credentialsVersion فالنسخة القديمة تُرفض permission_revoked
     * مجدداً)، وadmin المدمج يعيدها بلا actor. بلا جلسة بشرية
     * يبقى المنشئ المحفوظ كما هو — لا اختراع ولا تجريد هوية.
     * حمولة تالفة لا تُمس (دفنها الموثّق يبقى كما هو).
     */
    suspend fun retryDeadLetter(id: Long): Int {
        // مدفون إرثي محظور (devices/ليلة عادية بلا علامة) لا يعود
        // للطابور بإعادة محاولة يدوية — يُخفى ويبقى محفوظاً.
        val buried = outboxDao.getById(id)
        if (buried != null && (buried.entity == "devices" ||
                (buried.entity == "booking_nights" &&
                    !buried.payload.contains("\"${PushWireContract.UPLOAD_BOOKING_TOTALS_KEY}\"")))
        ) {
            outboxDao.hideById(id)
            return 0
        }
        val sessionUser = sessionManager.currentUser.value
        if (sessionUser != null) {
            val row = outboxDao.getById(id)
            if (row != null) {
                val payload = runCatching {
                    com.marina.marina.data.sync.SyncJsonValues
                        .parseObjectStrict(row.payload).toMutableMap()
                }.getOrNull()
                if (payload != null) {
                    payload.remove(PushWireContract.ACTOR_PAYLOAD_KEY)
                    currentSessionActor()?.let { actor ->
                        payload[PushWireContract.ACTOR_PAYLOAD_KEY] =
                            PushWireContract.actorPayloadValue(actor)
                    }
                    outboxDao.updateDeadLetterPayload(id, gson.toJson(payload))
                }
            }
        }
        return outboxDao.retryDeadLetter(id)
    }

    /**
     * تجاهل صف dead-letter نهائياً (قرار مستخدم صريح من شاشة الصحة):
     * الحذف محروس بحالة الدفن في الـDAO فلا يمس صفاً معلّقاً/قيد دفع لو
     * تغيّرت حالته بين العرض والتأكيد.
     *
     * @return عدد الصفوف المحذوفة (0 أو 1).
     */
    suspend fun discardDeadLetter(id: Long): Int = outboxDao.discardDeadLetter(id)

    /** الرفض الدائم (dead-letter): conflict/validation_error/permission_revoked. */
    private fun isPermanentRejection(result: WorkerPushResult): Boolean =
        result.success != true && isPermanentStatus(result.status) &&
            !isRecoverableContractError(result)

    /** تكرار حميد فاشل الشكل: يُسلَّم ويُسجَّل، لا يُعاد أبداً (#9). */
    private fun isDuplicateRejection(result: WorkerPushResult): Boolean =
        result.success != true && isDuplicateStatus(result.status)

    /**
     * اعتماد نسخة الخادم الفائزة محلياً (بند 2): الصف المضمّن في
     * نتيجة الدفع (`record`/`superseded`) إن حضر، وإلا جلبه بنقطة
     * record/سحب مفتلر بالكيان وUUID (بند 9)، ثم استيعابه بتجاوز
     * LWW لهذا الصف وحده. بلا رفع: الاعتماد كتابة محلية فقط،
     * ومتأثرو الحجوزات يُجمعون لإعادة اشتقاق SyncManager.
     *
     * حراس: تعديل محلي أحدث غير مسلّم لنفس الصف يؤجّل الاعتماد
     * لحسمه هو؛ صف بهوية مختلفة لا يُعتمد إلا في duplicate
     * الطبيعي ([allowDifferentUuid])؛ كيان مختلف لا يُعتمد أبداً.
     *
     * @return true إن طُبّق الصف الفائز فعلاً.
     */
    private suspend fun adoptServerWinner(
        row: OutboxEntity,
        result: WorkerPushResult?,
        allowDifferentUuid: Boolean = false
    ): Boolean {
        if (row.localUuid.isBlank()) return false
        val deferredByNewerEdit = runCatchingCancellable {
            outboxDao.hasOtherPendingLocalEdit(row.entity, row.localUuid, row.id)
        }.getOrDefault(false)
        if (deferredByNewerEdit) {
            Log.i(
                "OutboxRepository",
                "أُجّل اعتماد فائز ${row.entity}/${row.localUuid}: تعديل محلي أحدث غير مسلّم"
            )
            return false
        }
        val embedded = result?.serverWinnerRecord()
        val serverRow = embedded ?: runCatchingCancellable {
            syncService.fetchServerRecord(row.entity, row.localUuid).getOrNull()
        }.getOrNull() ?: return false

        val rowEntity = (serverRow["_entity"] as? String)?.let {
            com.marina.marina.data.sync.SyncWireFields.canonicalEntity(it)
        }
        if (rowEntity != null && rowEntity != row.entity) {
            Log.w(
                "OutboxRepository",
                "رفض اعتماد صف كيان مختلف: ${row.entity} مقابل $rowEntity"
            )
            return false
        }
        val serverUuid = serverRow["local_uuid"] as? String
        if (serverUuid.isNullOrBlank()) return false
        if (!allowDifferentUuid && serverUuid != row.localUuid) return false

        val tagged = if (serverRow["_entity"] is String) serverRow
            else serverRow + ("_entity" to row.entity)
        val report = runCatchingCancellable { syncIngestorRegistry.ingestServerWinner(tagged) }
            .getOrNull() ?: return false
        noteAdoptedAffected(report.affectedBookingUuids)
        val adopted = report.applied == 1 && !report.hasFailures && !report.hasDeferred
        if (adopted) {
            Log.i(
                "OutboxRepository",
                "اعتُمدت نسخة الخادم الفائزة لـ${row.entity}/${row.localUuid} (status=${result?.status})"
            )
        }
        return adopted
    }

    /**
     * ✅ P0.5 — تسوية الرفض الدائم (PLAN_SYNC_FIELDS_CALCULATIONS.md §3-DoD:
     * Reconciliation LOCAL_ADOPT/SERVER_ADOPT/MANUAL عند الرفض الدائم).
     *
     * تُجلب النسخة الخادمية للصف بمعرّفه (لا صفحة عامة)، ثم تُقارن طوابع LWW
     * مع الحمولة المحلية:
     *  • LOCAL_ADOPT (المحلي أحدث): bump vector_clock ثم إعادة إرسال كصف
     *    جديد بمفتاح idempotency طازج — والحارس [MAX_RECONCILIATION_BUMPS]
     *    يحصر عدد مرات الرفع بعد التسوية فلا حلقة رفض/تسوية لا نهائية.
     *  • SERVER_ADOPT (الخادم أحدث): تُستوعب النسخة الخادمية محلياً عبر
     *    ingestor (نفس مسار السحب: ترجمة FK + LWW + حجر).
     *  • MANUAL (تعارض متزامن، بيانات ناقصة، أو فشل جلب النسخة الخادمية):
     *    يعود القرار للمُستدعِي فيسجل sync_conflicts — السلوك السابق.
     *
     * @return true إذا حُسم الصف بالتسوية (لا تعارض يدوي يُسجَّل).
     */
    private suspend fun reconcilePermanentRejection(
        row: OutboxEntity,
        deviceId: String,
        errorText: String
    ): Boolean {
        val local = runCatching { PushWireContract.decodePayload(row.payload) }.getOrNull() ?: return false
        if (SyncReconciliation.reconciliationBumps(local["vector_clock"] as? String) >= MAX_RECONCILIATION_BUMPS) {
            return false
        }

        val serverRow = runCatchingCancellable {
            syncService.fetchServerRecord(row.entity, row.localUuid).getOrNull()
        }.getOrNull() ?: return false

        // بوابة المحتوى: فرق مشتق/وصفي فقط بين الحمولة المرفوضة ونسخة
        // الخادم لا يستحق تعارضاً يدوياً مرئياً — تُعتمد نسخة الخادم
        // قسرياً (المحتوى الجوهري واحد، والطوابع/النسخة تتقارب)
        // ويُحسم الصف. فشل/تأجيل الاستيعاب يعيد القرار للمسار
        // اليدوي كالمعتاد.
        if (!SyncConflictGate.hasSubstantiveDifference(local, serverRow)) {
            val report = runCatchingCancellable {
                syncIngestorRegistry.ingestServerWinner(serverRow)
            }.getOrNull()
            if (report != null) noteAdoptedAffected(report.affectedBookingUuids)
            val resolved = report != null && report.applied == 1 &&
                !report.hasFailures && !report.hasDeferred
            if (resolved) {
                Log.i(
                    "OutboxRepository",
                    "تسوية مشتقة فقط: حُسم ${row.entity}/${row.localUuid} دون تعارض مرئي ($errorText)"
                )
            }
            return resolved
        }

        // قبر خادمي لا يُحيا بتسوية تلقائية: تعديل محلي غير حذف
        // خسر أمام tombstone فقراره يدوي/اعتماد خادم، لا LOCAL_ADOPT
        // يعيد إرساله update فيحيي المحذوف (تسوية الرفض الدائم).
        val serverDeleted = (serverRow["deleted_at"] as? Number)?.toLong()
            ?.let { it > 0L } == true
        val localIsDelete = PushWireContract.mapOperation(row.op) == "delete" ||
            ((local["deleted_at"] as? Number)?.toLong()?.let { it > 0L } == true)
        if (serverDeleted && !localIsDelete) {
            val report = runCatchingCancellable {
                syncIngestorRegistry.ingestServerWinner(serverRow)
            }.getOrNull()
            if (report != null) noteAdoptedAffected(report.affectedBookingUuids)
            return report?.applied == 1 && !report.hasFailures && !report.hasDeferred
        }

        // الطوابع تُطبَّع لثوانٍ قبل المقارنة: طابع محلي إرثي بالميلي
        // (≈1.7e12) كان يُقارن بطابع خادمي بالثواني (≈1.7e9) فيفوز
        // محلياً دائماً فيُعاد الإرسال بلا جدوى حتى ينتهي السقف.
        fun epochSeconds(value: Any?): Long? = when (value) {
            is Number -> com.marina.marina.data.sync.SyncEpochs.toSeconds(value.toLong())
            is String -> value.trim().toLongOrNull()
                ?.let { com.marina.marina.data.sync.SyncEpochs.toSeconds(it) }
            else -> null
        }
        return when (
            SyncReconciliation.decide(
                localLastModifiedSec = epochSeconds(local["last_modified"]),
                localVersion = (local["version"] as? Number)?.toInt(),
                remoteLastModifiedSec = epochSeconds(serverRow["last_modified"]),
                remoteVersion = (serverRow["version"] as? Number)?.toInt(),
                localVectorClock = local["vector_clock"] as? String,
                remoteVectorClock = serverRow["vector_clock"] as? String
            )
        ) {
            ReconciliationAction.LOCAL_ADOPT -> {
                val payload = local.toMutableMap()
                // base الأصلي يُحفظ ويمرَّر صراحة: إسقاطه كان يعيد
                // التسوية إلى LWW أعمى بدل الدمج الثلاثي.
                @Suppress("UNCHECKED_CAST")
                val originalBase = (payload.remove(PushWireContract.BASE_PAYLOAD_KEY)
                    as? Map<*, *>)?.entries
                    ?.filter { it.key is String }
                    ?.associate { (it.key as String) to it.value }
                payload["vector_clock"] = SyncReconciliation.bumpVectorClock(
                    local["vector_clock"] as? String,
                    deviceId
                )
                // العملية الأصلية كما هي: حذف مرفوض يبقى حذفاً، لا
                // يتحول update فيحيي الصف على الخادم.
                // ليلة تعديل سعر مُعلَّمة تحتفظ بسماح رفعها: منعه كان
                // يجعل LOCAL_ADOPT لصف booking_nights مستحيلاً (المرجع
                // -1 ← تعارض وdead-letter) رغم قرار التسوية.
                val requeued = enqueue(
                    entity = row.entity, op = row.op,
                    localUuid = row.localUuid, payload = payload,
                    base = originalBase,
                    allowBookingNights = row.entity == "booking_nights" &&
                        PushWireContract.isTruthyMarker(payload[PushWireContract.UPLOAD_BOOKING_TOTALS_KEY])
                )
                if (requeued == -1L) {
                    // بوابة outbox رفضت (devices/ليلة عادية): لا
                    // تسوية وهمية — تعارض مرئي وdead-letter كالمعتاد.
                    return false
                }
                Log.i(
                    "OutboxRepository",
                    "تسوية LOCAL_ADOPT: أُعيد إرسال ${row.entity}/${row.localUuid} بعد رفض دائم ($errorText)"
                )
                true
            }
            ReconciliationAction.SERVER_ADOPT -> {
                // اعتماد قسري: حسم التسوية اختار الخادم، فلا يعيد
                // LWW الاستيعابِ رفضَه بطابع محلي أحدث ظاهرياً.
                val report = runCatchingCancellable { syncIngestorRegistry.ingestServerWinner(serverRow) }
                    .getOrNull()
                if (report != null) noteAdoptedAffected(report.affectedBookingUuids)
                val adopted = report?.applied == 1 && !report.hasFailures && !report.hasDeferred
                if (adopted) {
                    Log.i(
                        "OutboxRepository",
                        "تسوية SERVER_ADOPT: أُعتمدت النسخة الخادمية لـ${row.entity}/${row.localUuid}"
                    )
                }
                adopted
            }
            ReconciliationAction.MANUAL -> false
        }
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
    private suspend fun recordConflict(
        row: OutboxEntity,
        status: String,
        errorText: String,
        resolution: String = "dead_letter:$status"
    ) {
        runCatchingCancellable {
            // لا تعارض مكرر لنفس الصف والحسم والخطأ مهما أُعيدت المحاولة.
            if (syncConflictsDao.hasConflict(
                    row.entity, row.localUuid, resolution,
                    row.payload, errorText.take(2_000)
                )
            ) return
            syncConflictsDao.insert(
                SyncConflictEntity(
                    logId = row.id,
                    targetTable = row.entity,
                    uuid = row.localUuid,
                    resolution = resolution,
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
