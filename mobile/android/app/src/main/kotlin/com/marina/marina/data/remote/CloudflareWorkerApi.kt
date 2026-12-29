package com.marina.marina.data.remote

import com.google.gson.Gson
import com.google.gson.GsonBuilder
import com.google.gson.JsonElement
import com.google.gson.JsonObject
import com.google.gson.JsonSerializationContext
import com.google.gson.JsonDeserializer
import com.google.gson.JsonSerializer
import com.google.gson.annotations.SerializedName
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.sync.SyncJsonValues
import java.lang.reflect.Type
import retrofit2.Call
import retrofit2.http.Body
import retrofit2.http.DELETE
import retrofit2.http.GET
import retrofit2.http.POST
import retrofit2.http.PUT
import retrofit2.http.Query

// ═══════════════════════════════════════════════════════════════
//  CloudflareWorkerApi — عقد السلك الحقيقي للـ Worker المنشور
//
//  ✅ (2026-09-24) أُعيدت كتابة الواجهة لتطابق worker/src (فرع
//  feat/cloudflare-sync-execution) بدل العقد التخيّلي السابق:
//   • login: POST /api/auth/login {username, password, device_id}
//       → {token, user:{id, username, role}} — لا حقل success إطلاقاً.
//   • pull: GET /api/sync/pull?cursor=&limit=&exclude_device=
//       → {changes:[{_entity, ...row}], cursor:"N", epoch, has_more,
//          remaining, errors, server_time} — GET وليس POST.
//   • push: POST /api/sync/push {operations:[PushOperation]} (≤100)
//       → {results:[{idempotencyKey, success, entityId?, error?,
//          skipped?, status?}], summary, server_time}.
//   • health/stats: نقاط فحص حيّة موجودة فعلاً على الخادم.
//   • حُذفت /api/d1/query و /api/d1/exec — لا وجود لهما على الـ worker؛
//     الوصول المباشر لـ D1 عبر REST يتم في [CloudflareD1Service].
// ═══════════════════════════════════════════════════════════════

// ─── Auth DTOs ────────────────────────────────────────────────

data class WorkerLoginRequest(
    @SerializedName("username") val username: String,
    @SerializedName("password") val password: String,
    @SerializedName("device_id") val deviceId: String = ""
)

data class WorkerLoginResponse(
    @SerializedName("token") val token: String?,
    @SerializedName("user") val user: WorkerLoginUser?
)

data class WorkerLoginUser(
    @SerializedName("id") val id: String?,
    @SerializedName("username") val username: String?,
    @SerializedName("role") val role: String?
)

data class WorkerHealthResponse(
    @SerializedName("status") val status: String?,
    @SerializedName("version") val version: String?
)

data class WorkerStatsResponse(
    @SerializedName("tables") val tables: Map<String, Double>?
)

/** ✅ (2026-09-24) استجابة /api/ping — فحص شبكة خفيف (نفس عقد worker/src/index.ts). */
data class WorkerPingResponse(
    @SerializedName("status") val status: String?,
    @SerializedName("timestamp") val timestamp: Long?,
    @SerializedName("server_time") val serverTime: Long?
)

// ─── Pull DTOs (GET /api/sync/pull) ───────────────────────────

/**
 * صفحة سحب — changes قائمة سجلات مفتوحة: كل سجل يحمل كل أعمدة صف D1
 * (snake_case) + حقل `_entity` الذي يضيفه الخادم لكل سجل (database.ts
 * pullChanges) ليتمكن العميل من توجيه السجل للجدول الصحيح بلا تخمين.
 */
data class WorkerPullResponse(
    @SerializedName("changes") val changes: List<Map<String, Any>>?,
    /** المؤشر التالي كسلسلة (الخادم يرسله toString). */
    @SerializedName("cursor") val cursor: String?,
    /**
     * ✅ (مراجعة UUID 2026-12-30 — W7) المكوّن الثاني لمؤشر السحب المركّب:
     * local_uuid آخر صف سُلِّم. null = المؤشر على حدّ طابع فقط.
     */
    @SerializedName("cursor_uuid") val cursorUuid: String? = null,
    /**
     * ✅ W7: يرسله Worker الداعم للمؤشر المركّب في كل رد. غيابه (null)
     * يعني Worker أقدم يتجاهل معامل `cursor_uuid` — فلا يُعتمد عليه
     * العميل ولا يُرسَل، ويبقى على عقد cursor الرقمي كما هو.
     */
    @SerializedName("keyset_cursor") val keysetCursor: Boolean? = null,
    /** جيل قاعدة D1؛ null من Workers الأقدم قبل migration 0010. */
    @SerializedName("epoch") val epoch: String?,
    @SerializedName("has_more") val hasMore: Boolean?,
    /** عدد الصفوف الباقية بعد cursor — null ما لم يُطلب include_remaining. */
    @SerializedName("remaining") val remaining: Double?,
    /** جداول فشلت هذه الجولة — غير فارغة = دورة فاشلة (لا نقدّم المؤشر). */
    @SerializedName("errors") val errors: List<WorkerPullError>?,
    @SerializedName("server_time") val serverTime: Double?,
    @SerializedName("repair_pending") val repairPending: Boolean? = null,
    @SerializedName("normalization") val normalization: WorkerNormalization? = null
)

data class WorkerNormalization(
    @SerializedName("complete") val complete: Boolean? = null,
    @SerializedName("remaining") val remaining: Double? = null
)

data class WorkerPullError(
    @SerializedName("entity") val entity: String?,
    @SerializedName("error") val error: String?
)

// ─── Push DTOs (POST /api/sync/push) ──────────────────────────

/**
 * عملية دفع واحدة — عقد PushOperation في worker/src/database.ts:
 * idempotencyKey + entity + operation(create|update|delete) + data
 * + vectorClock + updatedAt + deviceId اختياري.
 */
data class WorkerPushOperation(
    @SerializedName("idempotencyKey") val idempotencyKey: String,
    @SerializedName("entity") val entity: String,
    @SerializedName("operation") val operation: String,
    @SerializedName("data") val data: Map<String, Any>,
    @SerializedName("vectorClock") val vectorClock: String,
    @SerializedName("updatedAt") val updatedAt: Long,
    @SerializedName("deviceId") val deviceId: String? = null,
    /**
     * ✅ الدمج الثلاثي (2026-12-16): لقطة القيم الجوهرية قبل تعديل
     * الجهاز — الخادم يقارن base/incoming/server حقلاً بحقل فلا يطمس
     * LWW تعديلاً بصمت. غيابها (null) يبقي حسم LWW الحالي، وهو حال
     * عملاء Dart/القدامى ومواقع تحديث لا تملك لقطة سابقة.
     */
    @SerializedName("base") val base: Map<String, Any>? = null,
    /**
     * منفّذ العملية من حساب `app_users` (عقد سحب الصلاحية): الخادم
     * يقارن الهوية و[WorkerPushActor.credentialsVersion] بالحساب
     * الحي فيرفض بعد التعطيل/تغيير الاعتمادات بنتيجة
     * `success:false, status:'permission_revoked'`. غيابه (null)
     * توافقٌ لحساب admin المدمج بلا cloudUserId وللصفوف الإرثية
     * بلا منشئ معروف — لا تُخترع هوية أبداً.
     */
    @SerializedName("actor") val actor: WorkerPushActor? = null
)

/** هوية منفّذ عملية الرفع كما يشترطها عقد Worker حرفياً. */
data class WorkerPushActor(
    @SerializedName("appUserUuid") val appUserUuid: String,
    @SerializedName("credentialsVersion") val credentialsVersion: Int
)

data class WorkerPushRequest(
    @SerializedName("operations") val operations: List<WorkerPushOperation>
)

/**
 * ✅ عقد base/deviceId (2026-12-19): الحقلان الاختياريان الغائبان
 * يُحذفان من السلك ولا يخرجان null. Gson مهيّأ بـ serializeNulls
 * لمسح حقول data الصريح (فجوة #10)، فكان كل إنشاء/حذف/تحديث
 * بلا لقطة يرسل "base":null فيرفضه Worker validation_error
 * ويُدفن dead-letter — دفعة غرفة 103 شاهدة. مسح data الصريح
 * (JsonNull داخل الخريطة) يبقى كما هو.
 */
object WorkerPushOperationSerializer : JsonSerializer<WorkerPushOperation> {
    override fun serialize(
        src: WorkerPushOperation,
        typeOfSrc: Type,
        context: JsonSerializationContext
    ): JsonElement {
        val out = JsonObject()
        out.addProperty("idempotencyKey", src.idempotencyKey)
        out.addProperty("entity", src.entity)
        out.addProperty("operation", src.operation)
        out.add("data", context.serialize(src.data))
        out.addProperty("vectorClock", src.vectorClock)
        out.addProperty("updatedAt", src.updatedAt)
        src.deviceId?.let { out.addProperty("deviceId", it) }
        src.base?.let { out.add("base", context.serialize(it)) }
        // actor الغائب يُحذف من السلك (لا null) كـbase/deviceId —
        // admin المدمج والصفوف الإرثية بلا منشئ معروف يبقيان متوافقين.
        src.actor?.let { actor ->
            out.add("actor", JsonObject().apply {
                addProperty("appUserUuid", actor.appUserUuid)
                addProperty("credentialsVersion", actor.credentialsVersion)
            })
        }
        return out
    }
}

/** Gson السلك الوحيد لRetrofit: serializeNulls لمسح data + حذف الاختياري الغائب. */
fun workerWireGson(): Gson = GsonBuilder()
    .serializeNulls()
    .registerTypeAdapter(WorkerPushOperation::class.java, WorkerPushOperationSerializer)
    .registerTypeAdapter(WorkerAiRequest::class.java, WorkerAiRequestSerializer)
    // خرائط السجل الواصلة (سحب/صف فائز): null الصريح يبقى حاضراً
    // والأرقام لا تمر بـDouble — Gson الافتراضي يحذف الأول ويفقد
    // دقة الثاني فوق 2^53 فيُملأ افتراضي مكان مسحٍ مقصود.
    .registerTypeAdapter(
        object : TypeToken<Map<String, Any>>() {}.type,
        JsonDeserializer<Map<String, Any>> { element, _, _ ->
            if (element.isJsonObject) SyncJsonValues.fromObject(element.asJsonObject)
            else emptyMap()
        }
    )
    .create()

data class WorkerPushResponse(
    @SerializedName("results") val results: List<WorkerPushResult>?,
    @SerializedName("summary") val summary: WorkerPushSummary?
)

data class WorkerPushResult(
    @SerializedName("idempotencyKey") val idempotencyKey: String?,
    @SerializedName("success") val success: Boolean?,
    @SerializedName("entity") val entity: String?,
    @SerializedName("entityId") val entityId: String?,
    @SerializedName("error") val error: String?,
    /** إعادة إرسال بنفس المفتاح — نجاح شكلي. */
    @SerializedName("skipped") val skipped: Boolean?,
    /**
     * تصنيف الرفض: validation_error | conflict | duplicate (فجوة #9:
     * نفس الهوية الطبيعية موجودة خادمياً — تكرار حميد لا يُعاد) |
     * permission_revoked (سُحبت صلاحية actor/عُطّل حسابه — رفض دائم
     * مرئي قابل لإعادة محاولة يدوية بعد إعادة المنح) |
     * internal_error | deleted (F1: التعديل خسر لصالح tombstone).
     */
    @SerializedName("status") val status: String?,
    /** اسم قيد SQLite الذي فشل (عقد #9) — للتشخيص وعرض التعارض. */
    @SerializedName("constraint") val constraint: String? = null,
    /**
     * حقول أسقطها الخادم رغم نجاح العملية (عقد #20: عمود غير معروف أو
     * مسح null لعمود NOT NULL) — تُسجَّل تعارضاً مرئياً لا تُبتلع.
     */
    @SerializedName("dropped_fields") val droppedFields: List<String>? = null,
    /**
     * ✅ الدمج الثلاثي: حقول غيّرها الجهاز والخادم لقيمتين مختلفتين
     * فبقيت القيمة الخادمية — تُسجَّل تعارضاً مرئياً لا تُبتلع.
     */
    @SerializedName("merge_conflicts") val mergeConflicts: List<String>? = null,
    /**
     * ✅ اعتماد نسخة الخادم (مراجعة 2026-12-18 بند 2): حين لا تُطبَّق
     * العملية كما هي (merged/lost_race/duplicate/superseded-LWW) قد
     * يعيد Worker الصف الفائز كاملاً هنا ليُعتمد محلياً فوراً — السحب
     * التالي لن يجلبه (استبعاد جهازنا + مؤشر تجاوز طابعه). النوع
     * [JsonElement] تسامحاً مع شكلين محتملين أثناء تطور العقد: كائن
     * صف، أو غياب الحقل عند Worker أقدم (حينها يُجلب الصف بنقطة
     * record/سحب مفتلر — انظر CloudflareSyncService.fetchServerRecord).
     */
    @SerializedName("record") val record: JsonElement? = null,
    /**
     * علم/صف «حُسمت لصالح نسخة خادمية» — قد يصل Boolean (مع [record]
     * منفصلاً) أو كائن الصف الفائز نفسه؛ يُفسَّر في
     * [serverWinnerRecord] دون افتراض شكل واحد يكسر تحليل الاستجابة.
     */
    @SerializedName("superseded") val superseded: JsonElement? = null
) {
    /**
     * الصف الفائز المضمّن في النتيجة إن حضر: `record` كائناً، أو
     * `superseded` كائناً. يُحوَّل لخريطة سلك (snake_case + `_entity`
     * إن وُسم) جاهزة للاستيعاب؛ القيم المتداخلة تبقى JsonElement
     * كما في صفوف السحب بعد Gson — المستوعب يتعامل مع Number/String.
     */
    fun serverWinnerRecord(): Map<String, Any>? {
        val obj = when {
            record?.isJsonObject == true -> record
            superseded?.isJsonObject == true -> superseded
            else -> return null
        }
        return obj.toWireRecordMap()
    }

    /** هل أعلن الخادم أن نسخته فازت (علم superseded أو حالة صريحة)؟ */
    fun isSuperseded(): Boolean =
        status == "superseded" ||
            (superseded?.isJsonPrimitive == true && superseded.asJsonPrimitive.isBoolean &&
                superseded.asBoolean) ||
            superseded?.isJsonObject == true
}

/**
 * تحويل كائن JSON خام (صف فائز مضمّن أو استجابة نقطة record) إلى
 * خريطة سلك كصفوف السحب بلا فقدان: null الصريح يبقى JsonNull
 * حاضراً (مسح مقصود لا يُملأ افتراضياً عند المستوعب) والأرقام
 * Long/BigDecimal بنصّها (لا Double يفقد الدقة فوق 2^53).
 * يعيد null إن لم يكن كائناً أو بلا local_uuid — صف بلا هوية UUID
 * لا يُعتمد أبداً.
 */
internal fun JsonElement?.toWireRecordMap(): Map<String, Any>? {
    if (this?.isJsonObject != true) return null
    val out = SyncJsonValues.fromObject(asJsonObject)
    return out.takeIf { (it["local_uuid"] as? String)?.isNotBlank() == true }
}

/** صف تعارض خادمي (sync_conflicts في D1) — entity_id هو local_uuid. */
data class WorkerConflict(
    @SerializedName("entity") val entity: String? = null,
    @SerializedName("entity_id") val entityId: String? = null,
    @SerializedName("resolution") val resolution: String? = null,
    @SerializedName("created_at") val createdAt: Long? = null,
    @SerializedName("device_id") val deviceId: String? = null
)

data class WorkerConflictsResponse(
    @SerializedName("conflicts") val conflicts: List<WorkerConflict>? = null,
    @SerializedName("limit") val limit: Int? = null
)

data class WorkerPushSummary(
    @SerializedName("total") val total: Int?,
    @SerializedName("success") val success: Int?,
    @SerializedName("failed") val failed: Int?,
    @SerializedName("skipped") val skipped: Int?
)

// ─── AI DTOs (POST /api/ai/query) ─────────────────────────────

/**
 * طلب مساعد Cloudflare AI — نفس عقد Dart `cloudflare_ai_service`:
 * `{prompt}` للاستعلام/الطلب، أو `{plan, confirm:true}` لتنفيذ
 * خطة معلّقة بعد تأكيد المستخدم. الخطة JSON خام كما أعادها
 * الخادم (يُطبّعها ويتحقق منها خادمياً قبل أي كتابة).
 */
data class WorkerAiRequest(
    @SerializedName("prompt") val prompt: String? = null,
    @SerializedName("plan") val plan: JsonElement? = null,
    @SerializedName("confirm") val confirm: Boolean? = null
)

/** الحقول الغائبة تُحذف من السلك ولا تخرج null (serializeNulls عام). */
object WorkerAiRequestSerializer : JsonSerializer<WorkerAiRequest> {
    override fun serialize(
        src: WorkerAiRequest,
        typeOfSrc: Type,
        context: JsonSerializationContext
    ): JsonElement {
        val out = JsonObject()
        src.prompt?.let { out.addProperty("prompt", it) }
        src.plan?.let { out.add("plan", it) }
        src.confirm?.let { out.addProperty("confirm", it) }
        return out
    }
}

data class WorkerAiResponse(
    @SerializedName("answer") val answer: String? = null,
    @SerializedName("plan") val plan: JsonElement? = null,
    @SerializedName("requires_confirmation") val requiresConfirmation: Boolean? = null,
    @SerializedName("rows") val rows: List<Map<String, Any>>? = null,
    @SerializedName("error") val error: String? = null
)

// ─── Telegram config DTOs (GET/PUT /api/telegram-config) ─────

/**
 * جسم رفع إعداد Telegram الذي أدخله المدير. ليست data class عمدًا:
 * toString لا يكشف التوكن أو Chat ID إن وصل الكائن إلى سجل/خطأ.
 * لا قيمة افتراضية أو سرّ مدمج هنا إطلاقًا.
 */
class WorkerTelegramConfigRequest(
    @SerializedName("botToken") val botToken: String,
    @SerializedName("chatId") val chatId: String
) {
    override fun toString(): String = "WorkerTelegramConfigRequest(redacted)"
}

/**
 * رد إعداد Telegram المحمي: `{configured, botToken?, chatId?}`.
 * الحقول غائبة عند `configured=false`. ليست data class للسبب نفسه
 * أعلاه، ولا يُقرأ جسم الخطأ أو يُسجَّل في مسار هذا الإعداد.
 */
class WorkerTelegramConfigResponse(
    @SerializedName("configured") val configured: Boolean? = null,
    @SerializedName("botToken") val botToken: String? = null,
    @SerializedName("chatId") val chatId: String? = null
) {
    override fun toString(): String =
        "WorkerTelegramConfigResponse(configured=$configured, redacted)"
}

// ─── API interface ────────────────────────────────────────────

interface CloudflareWorkerApi {

    @POST("/api/auth/login")
    fun login(@Body request: WorkerLoginRequest): Call<WorkerLoginResponse>

    /**
     * سحب دلتا عبر كل الجداول — مؤشر الخادم updated_at هو المرجع دائماً.
     * ✅ (2026-09-25) معاملات اختيارية بعقد sync.ts:
     *  • include_remaining=1 — COUNT خادمي للمتبقي (السحب الكامل فقط،
     *    يُعيّن كل 5 صفحات كما في Dart — تخفيف الحمل الخادمي ~80%).
     *  • normalize_timestamps=1 — شفاء خادمي لطوابع المللي القديمة
     *    (الصفحة الأولى من السحب الكامل مرة واحدة فقط).
     *  • tombstones_only=1 — مسح تقارب الحذفيات التاريخي لمرة واحدة
     *    (عقد sync.ts l.217-246 وdatabase.ts l.265-275): يجلب الصفوف
     *    المحذوفة فقط بمؤشر المسح المستقل — نظير `_sweepHistoricalTombstones`
     *    في Dart؛ لا يمس المؤشر الرئيسي.
     *
     * ⚠️ القيم نصية `"1"` لا `Boolean`: Dart ترسل
     * `include_remaining/normalize_timestamps/tombstones_only` بالقيمة
     * النصية `'1'` (cloudflare_sync_manager.dart l.2633/2634/3679)، و
     * الـ Worker يفحص `=== '1'` حرفياً — أي قيمة أخرى (`true`) تُهمل
     * صامتة. Retrofit يحوّل `Boolean` إلى `"true"` لذا النوع هنا `String?`.
     */
    @GET("/api/sync/pull")
    fun pull(
        @Query("cursor") cursor: Long,
        @Query("limit") limit: Int,
        @Query("exclude_device") excludeDevice: String? = null,
        @Query("include_remaining") includeRemaining: String? = null,
        @Query("normalize_timestamps") normalizeTimestamps: String? = null,
        @Query("tombstones_only") tombstonesOnly: String? = null,
        /**
         * ✅ جلب صف تسوية مفتلر (بند 9): Worker الأحدث يقيّد الصفحة
         * بكيان واحد و/أو local_uuid واحد؛ الأقدم يتجاهل المعاملين
         * فيعيد صفحة عامة — المستدعي يتصفح بالمؤشر حتى يجد الصف
         * بدل الاكتفاء بأقدم 100 صف عبر كل الجداول.
         */
        @Query("entity") entity: String? = null,
        @Query("local_uuid") localUuid: String? = null,
        /**
         * ✅ W7: المكوّن الثاني لمؤشر السحب (local_uuid آخر صف سُلِّم).
         * يُرسل فقط حين يخزّنه العميل من رد خادم أعلن `keyset_cursor`؛
         * Worker أقدم يتجاهله، لذلك لا يُرسَل إلا بعد رؤية العلم.
         */
        @Query("cursor_uuid") cursorUuid: String? = null
    ): Call<WorkerPullResponse>

    /**
     * ✅ نقطة صف واحد للتسوية (بند 9): GET /api/sync/record?entity=&
     * local_uuid= — الاستجابة تُقرأ خاماً (JsonElement) تسامحاً مع
     * `{record:{…}}` أو الصف عارياً؛ Worker أقدم بلا النقطة يعيد
     * 404 فيسقط المستدعي للسحب المفتلر.
     */
    @GET("/api/sync/record")
    fun record(
        @Query("entity") entity: String,
        @Query("local_uuid") localUuid: String
    ): Call<JsonElement>

    /** دفع دفعة عمليات outbox — سقف 100 عملية/نداء (حد الخادم). */
    @POST("/api/sync/push")
    fun push(@Body request: WorkerPushRequest): Call<WorkerPushResponse>

    /**
     * تسجيل الجهاز وتوكن FCM — `worker/src/index.ts` l.567.
     * `deviceId` إلزامي (هو مرساة هوية المزامنة)، وبقية الحقول اختيارية.
     */
    @POST("/api/devices/register")
    fun registerDevice(@Body request: WorkerDeviceRegisterRequest): Call<WorkerDeviceRegisterResponse>

    @GET("/api/health/d1")
    fun d1Health(): Call<WorkerD1HealthResponse>

    @GET("/health")
    fun health(): Call<WorkerHealthResponse>

    /** ✅ فحص شبكة خفيف بلا مصادقة ولا rate-limit — لقياس النطاق المخصّص. */
    @GET("/api/ping")
    fun ping(): Call<WorkerPingResponse>

    @GET("/api/stats")
    fun stats(): Call<WorkerStatsResponse>

    /**
     * مساعد Cloudflare Workers AI — القراءة من D1، والكتابات لا
     * تنفذ إلا بطلب ثانٍ `confirm=true` وبدور admin/manager خادمياً
     * (`worker/src/ai.ts` handleAiRequest).
     */
    @POST("/api/ai/query")
    fun aiQuery(@Body request: WorkerAiRequest): Call<WorkerAiResponse>

    /** ✅ (فجوة #7) تعارضات خادمية مسجلة — للمدير فقط خادمياً. */
    @GET("/api/sync/conflicts")
    fun conflicts(@Query("limit") limit: Int = 50): Call<WorkerConflictsResponse>

    /**
     * إعداد Telegram عبر مسار محمي مستقل عن pull/outbox العامين.
     * GET متاح لكل مستخدم مصادق ليُجلب مرة واحدة ويُحفظ مشفرًا
     * محليًا ويعمل تلقائيًا؛ العرض/التعديل في الواجهة للمدير فقط.
     * المصادقة والتبديل بين النطاقات من العميل القائم نفسه.
     */
    @GET("/api/telegram-config")
    fun telegramConfig(): Call<WorkerTelegramConfigResponse>

    /** رفع إعداد أدخله المدير فقط — الخادم يفرض الدور أيضًا. */
    @PUT("/api/telegram-config")
    fun putTelegramConfig(
        @Body request: WorkerTelegramConfigRequest
    ): Call<WorkerTelegramConfigResponse>

    /**
     * حذف الإعداد المركزي — admin/manager فقط خادميًا (staff ‏403)،
     * والرد `{configured:false}`. لا جسم طلب ولا قيم تُرسل.
     */
    @DELETE("/api/telegram-config")
    fun deleteTelegramConfig(): Call<WorkerTelegramConfigResponse>
}

/** Authenticated SELECT 1 probe; worker liveness alone is not D1 reachability. */
data class WorkerD1HealthResponse(
    @SerializedName("status") val status: String? = null,
    @SerializedName("d1") val d1: String? = null,
    @SerializedName("expense_kind") val expenseKindSupported: Boolean? = null
)

data class WorkerDeviceRegisterRequest(
    @SerializedName("deviceId") val deviceId: String,
    @SerializedName("fcmToken") val fcmToken: String? = null,
    @SerializedName("deviceName") val deviceName: String? = null,
    @SerializedName("platform") val platform: String? = null,
    @SerializedName("localUuid") val localUuid: String? = null
)

data class WorkerDeviceRegisterResponse(
    @SerializedName("registered") val registered: Boolean? = null,
    @SerializedName("deviceId") val deviceId: String? = null
)
