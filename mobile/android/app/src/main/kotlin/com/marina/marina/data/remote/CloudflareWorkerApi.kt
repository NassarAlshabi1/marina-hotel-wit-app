package com.marina.marina.data.remote

import com.google.gson.annotations.SerializedName
import retrofit2.Call
import retrofit2.http.Body
import retrofit2.http.GET
import retrofit2.http.POST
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
    @SerializedName("base") val base: Map<String, Any>? = null
)

data class WorkerPushRequest(
    @SerializedName("operations") val operations: List<WorkerPushOperation>
)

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
    @SerializedName("merge_conflicts") val mergeConflicts: List<String>? = null
)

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
        @Query("tombstones_only") tombstonesOnly: String? = null
    ): Call<WorkerPullResponse>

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

    /** ✅ (فجوة #7) تعارضات خادمية مسجلة — للمدير فقط خادمياً. */
    @GET("/api/sync/conflicts")
    fun conflicts(@Query("limit") limit: Int = 50): Call<WorkerConflictsResponse>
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
