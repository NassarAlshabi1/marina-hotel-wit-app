package com.marina.marina.data.remote

import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.auth.LocalAdminAuth
import com.marina.marina.data.auth.LocalSessionToken
import com.marina.marina.di.EncryptedSharedPreferencesManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton

/**
 * ✅ (2026-09-24) أُعيدت كتابة الخدمة على العقد الحقيقي للـ Worker المنشور
 * (نفس مسار Flutter cloudflare_sync_manager.dart):
 *
 *  • login: POST /api/auth/login {username, password, device_id} →
 *    {token, user} — الاستجابة لا تحمل حقل success؛ وجود token = نجاح.
 *  • الدخول التلقائي: [ensureLoggedIn] يسجل الدخول بـ CloudflareConfig
 *    (admin/admin افتراضياً) عند غياب التوكن أو عندما يكون التوكن محلياً
 *    (local:admin-session من [LocalAdminAuth]) — الدخول المحلي يفتح
 *    التطبيق بلا شبكة، والمزامنة تُكمّل الدخول الشبكي كسولاً عند الحاجة.
 *  • pull: GET /api/sync/pull?cursor&limit&exclude_device — سحب دلتا
 *    عبر كل الجداول دفعة واحدة (كل سجل يحمل _entity) + epoch اختياري
 *    لإبطال المؤشر بعد استعادة/إعادة استيراد خادمية.
 *  • push: POST /api/sync/push {operations:[…]} — دفعة واحدة ≤100 عملية.
 */
@Singleton
class CloudflareSyncService @Inject constructor(
    private val api: CloudflareWorkerApi,
    private val config: CloudflareConfig,
    private val preferences: SyncPreferences
) {
    companion object {
        /** محاولات الدخول لأعطال الشبكة العابرة (DNS/socket) — نفس Flutter. */
        private const val LOGIN_ATTEMPTS = 2

        /** مهلة فحص ping — نفس 8s في _probeCustomEndpoint بـ Dart. */
        private const val PING_TIMEOUT_MS = 8_000L

        /** القيمة التي يفهمها الـ Worker (`=== '1'`) — نفس ما ترسله Dart. */
        const val FLAG_01 = "1"

        /**
         * سقف صفحات بحث صف التسوية في السحب المفتلر: 200×500=100 ألف
         * صف — أضعاف حجم D1 الحالي، وحارس حلقة فقط لا حد عملي.
         */
        private const val MAX_RECORD_SEARCH_PAGES = 200

        /**
         * هل انتهى JWT بحسب exp؟ فحص حداثة عميل فقط (لا تحقق توقيع —
         * الخادم وحده يتحقق). توكن غير JWT أو بلا exp يُعامل صالحاً
         * كما في 1.0.0.204 فلا يُفرض دخول جديد بلا دليل انتهاء.
         */
        internal fun isJwtExpired(token: String, nowEpochSec: Long): Boolean {
            val parts = token.split('.')
            if (parts.size != 3) return false
            return try {
                val payload = parts[1].replace('-', '+').replace('_', '/')
                val padded = payload.padEnd((payload.length + 3) / 4 * 4, '=')
                val json = String(
                    android.util.Base64.decode(padded, android.util.Base64.DEFAULT),
                    Charsets.UTF_8
                )
                val exp = com.google.gson.JsonParser.parseString(json)
                    .asJsonObject.get("exp")?.takeIf { it.isJsonPrimitive }
                    ?.asLong ?: return false
                exp <= nowEpochSec
            } catch (_: Exception) {
                false
            }
        }
        /** دور JWT من claim role دون تحقق توقيع (الخادم يحسم الرؤية). */
        internal fun jwtRole(token: String?): String? {
            if (token.isNullOrBlank()) return null
            return try {
                val parts = token.split('.')
                if (parts.size != 3) return null
                val payload = parts[1].replace('-', '+').replace('_', '/')
                val padded = payload.padEnd((payload.length + 3) / 4 * 4, '=')
                val json = String(
                    android.util.Base64.decode(padded, android.util.Base64.DEFAULT),
                    Charsets.UTF_8
                )
                com.google.gson.JsonParser.parseString(json)
                    .asJsonObject.get("role")?.takeIf { it.isJsonPrimitive }
                    ?.asString?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
            } catch (_: Exception) {
                null
            }
        }

        /** هل الدور مميّز الرؤية خادمياً (admin/manager/supervisor)؟ مجهول = null. */
        internal fun isPrivilegedRole(role: String?): Boolean? =
            when (role?.trim()?.lowercase()) {
                "admin", "manager", "supervisor" -> true
                null, "" -> null
                else -> false
            }

        /**
         * كشف بيئة اختبار (Robolectric) دون متغيرات CI غير مرئية
         * داخل Android: بصمة Robolectric أو وجود صنفه. جهاز حقيقي
         * لا يحقق أياً منهما.
         */
        internal fun isTestRuntime(
            fingerprint: String? = android.os.Build.FINGERPRINT,
            model: String? = android.os.Build.MODEL,
            robolectricPresent: Boolean = runCatching {
                Class.forName("org.robolectric.Robolectric")
            }.isSuccess
        ): Boolean =
            robolectricPresent ||
                fingerprint?.contains("robolectric", ignoreCase = true) == true ||
                model?.contains("robolectric", ignoreCase = true) == true
    }

    /**
     * أعلام الخادم نصياً كما يفعل Flutter بالضبط: `1` عند الطلب و`null`
     * عند عدمه. Dart ترسل `'1'` (cloudflare_sync_manager.dart
     * l.2633/2634/3679) والـ Worker يفحص `=== '1'` حرفياً، وتمرير Boolean
     * عبر Retrofit كان يُنتج `true` فتُهمل الأعلام صامتة — بما فيها
     * tombstones_only (يُهمل حتى في الـ Worker الحالي بفرع أندرويد:
     * worker/src/sync.ts l.220-221) وinclude_remaining وnormalize_timestamps.
     */
    private fun Boolean?.flag01(): String? = if (this == true) FLAG_01 else null

    /** كائن المستخدم من آخر دخول ناجح (id/username/role) — يستخدمه AuthRepository
     * لبناء هوية RBAC الحقيقية (Dart auth_local_store.dart l.355-412). */
    var lastLoginUser: WorkerLoginUser? = null
        private set

    /**
     * سبب آخر فشل شبكة/خادم بصياغة دقيقة للعرض (DNS/مهلة/TLS/HTTP…)
     * بدل «شبكة» العامة — يقرؤه مسار الرفع عند فشل الدخول الكسول.
     */
    @Volatile
    var lastFailureReason: String? = null
        private set

    // ─── Login ───────────────────────────────────────────────────

    /**
     * تسجيل دخول صريح باعتمادات معطاة. نجاح = استجابة تحمل token.
     * يُعيد التوكن ويحفظه (نفس عقد Flutter: _token + تخزين دائم).
     */
    suspend fun login(username: String, password: String): Result<String> =
        withContext(Dispatchers.IO) {
            val deviceId = ensureDeviceId()
            var lastError: Exception? = null
            repeat(LOGIN_ATTEMPTS) {
                try {
                    val response = api.login(
                        WorkerLoginRequest(username.trim(), password, deviceId)
                    ).execute()
                    val body = response.body()
                    val token = body?.token
                    if (response.isSuccessful && !token.isNullOrEmpty()) {
                        lastFailureReason = null
                        lastLoginUser = body.user
                        preferences.saveAuthToken(token)
                        preferences.notePullRoleScope(
                            isPrivilegedRole(body.user?.role ?: jwtRole(token))
                        )
                        return@withContext Result.success(token)
                    }
                    // 401 واضح — لا معنى لإعادة المحاولة بنفس الاعتمادات.
                    if (response.code() == 401 || response.code() == 400) {
                        return@withContext Result.failure(
                            Exception(body?.user?.let { "Invalid credentials" }
                                ?: "Login failed: HTTP ${response.code()}")
                        )
                    }
                    lastError = Exception("Login failed: HTTP ${response.code()}")
                    lastFailureReason = PushFailureReason.forHttp(response.code())
                } catch (cancelled: kotlinx.coroutines.CancellationException) {
                    throw cancelled
                } catch (e: Exception) {
                    lastError = e
                    lastFailureReason = PushFailureReason.forThrowable(e)
                }
            }
            Result.failure(lastError ?: Exception("Login failed"))
        }

    /**
     * الدخول التلقائي (طلب المستخدم 2026-09-11): يضمن توكن Worker صالحاً
     * قبل أي مزامنة. يعيد true عندما يكون التوكن الحالي JWT خادمياً أو
     * نجح الدخول بـ CloudflareConfig (admin/admin افتراضياً). يفشل بصمت
     * على الشبكات المحجوبة — دورة المزامنة تُبلَّغ وستعيد المحاولة لاحقاً.
     */
    suspend fun ensureLoggedIn(): Boolean {
        val current = preferences.getAuthToken()
        // التوكن المحلي (local:admin-session) يفتح التطبيق فقط — ليس Bearer
        // صالحاً لمسارات المزامنة؛ نحتاج JWT من الخادم. JWT منتهي exp
        // يُجدَّد تلقائياً بالاعتمادات المحفوظة كما في 1.0.0.204،
        // وفشل التجديد العابر لا يمسح التوكن ولا الاعتمادات.
        if (!current.isNullOrEmpty() && !LocalSessionToken.isLocal(current) &&
            !isJwtExpired(current, System.currentTimeMillis() / 1_000L)
        ) {
            // توسّع دور على رمز قائم يصفّر مؤشر السحب قبل أي سحب به.
            preferences.notePullRoleScope(isPrivilegedRole(jwtRole(current)))
            return true
        }
        val result = login(config.username, config.password)
        return result.isSuccess
    }

    /** هل بين أيدينا JWT خادمي صالح للمزامنة؟ */
    fun hasWorkerToken(): Boolean {
        val token = preferences.getAuthToken()
        return !token.isNullOrEmpty() && !LocalSessionToken.isLocal(token)
    }

    // ─── Health / stats ──────────────────────────────────────────

    /** فحص حيوية الخادم — يُستخدم من زر «فحص الاتصال» في شاشة الدخول. */
    suspend fun health(): Result<WorkerHealthResponse> = withContext(Dispatchers.IO) {
        try {
            val response = api.health().execute()
            val body = response.body()
            if (response.isSuccessful && body != null) Result.success(body)
            else Result.failure(Exception("HTTP ${response.code()}"))
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    /**
     * ✅ (2026-09-24) فحص ping خفيف — نقل `_probeCustomEndpoint` من
     * unified_sync_settings_screen.dart: GET /api/ping بمهلة 8 ثوانٍ —
     * عميل عادي بلا تدوير لنقيس العنوان نفسه. يعيد زمن الاستجابة بالمللي
     * ثانية عند النجاح.
     */
    suspend fun ping(): Result<Long> = withContext(Dispatchers.IO) {
        try {
            withTimeout(PING_TIMEOUT_MS) {
                val startedAt = System.currentTimeMillis()
                val response = api.ping().execute()
                val elapsed = System.currentTimeMillis() - startedAt
                val body = response.body()
                if (response.isSuccessful && body?.status == "ok") Result.success(elapsed)
                else Result.failure(Exception("HTTP ${response.code()}"))
            }
        } catch (e: kotlinx.coroutines.TimeoutCancellationException) {
            Result.failure(Exception("انتهت المهلة (8s)"))
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    /** Bounded authenticated D1 probe. Never reads business tables or changes a cursor. */
    suspend fun checkD1Connection(): Boolean = withContext(Dispatchers.IO) {
        kotlinx.coroutines.withTimeoutOrNull(PING_TIMEOUT_MS) {
            suspend fun authenticate(): Boolean {
                val response = api.login(WorkerLoginRequest(config.username, config.password, ensureDeviceId())).awaitProbeResponse()
                val body = response.body()
                val token = body?.token
                if (!response.isSuccessful || token.isNullOrBlank()) return false
                preferences.saveAuthToken(token)
                lastLoginUser = body.user
                preferences.notePullRoleScope(
                    isPrivilegedRole(body.user?.role ?: jwtRole(token))
                )
                return true
            }
            try {
                if (!hasWorkerToken() && !authenticate()) return@withTimeoutOrNull false
                var response = api.d1Health().awaitProbeResponse()
                // Expired JWT: refresh once, not an infinite retry or a bootstrap operation.
                if (response.code() == 401) {
                    if (!authenticate()) return@withTimeoutOrNull false
                    response = api.d1Health().awaitProbeResponse()
                }
                response.isSuccessful && response.body()?.status == "ok" && response.body()?.d1 == "ok"
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                false
            }
        } ?: false
    }

    /** عدّادات كل الجداول في D1 — تشخيص حالة القاعدة السحابية. */
    suspend fun stats(): Result<Map<String, Int>> = withContext(Dispatchers.IO) {
        try {
            val response = api.stats().execute()
            val body = response.body()
            if (response.isSuccessful && body?.tables != null) {
                Result.success(body.tables.mapValues { it.value.toInt() })
            } else {
                Result.failure(Exception("HTTP ${response.code()}"))
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    // ─── Pull ────────────────────────────────────────────────────

    /**
     * سحب دلتا (أو سحب كامل عند cursor=0). excludeDevice يمنع صدى
     * سجلات الجهاز نفسه (خطة 2.5) — ⚠️ (2026-09-25) السحب الكامل وحده
     * لا يمرره إطلاقاً (عقد Dart: excludeOwnDevice: !wasFullSync —
     * الجهاز يجب أن يتعلم ظلّ server_id لصفوفه هو). المؤشر المرجَع
     * دائماً هو مؤشر الخادم (updated_at المُخصص من sync_clock).
     */
    suspend fun pull(
        cursor: Long,
        limit: Int = CloudflareConfig.DELTA_PULL_BATCH_SIZE,
        excludeDevice: String? = null,
        includeRemaining: Boolean? = null,
        normalizeTimestamps: Boolean? = null,
        tombstonesOnly: Boolean = false,
        /**
         * ✅ (مراجعة UUID 2026-12-30 — W7) المكوّن الثاني لمؤشر السحب
         * (local_uuid آخر صف سُلِّم) — null أو فارغ = موضع على حدّ طابق
         * فقط (عقد cursor الرقمي، وهو ما يتوقعه Worker الأقدم).
         */
        cursorUuid: String? = null
    ): Result<WorkerPullResponse> = withContext(Dispatchers.IO) {
        val requestUuid = cursorUuid?.takeIf { it.isNotBlank() }
        try {
            var response = api.pull(
                cursor, limit, excludeDevice,
                includeRemaining.flag01(), normalizeTimestamps.flag01(),
                if (tombstonesOnly) FLAG_01 else null,
                cursorUuid = requestUuid
            ).execute()
            var body = response.body()

            // ✅ P0-18: Handle 401 by re-login (token kept until a new one succeeds), then retry once
            if (response.code() == 401) {
                val loginResult = login(config.username, config.password)
                if (loginResult.isSuccess) {
                    // Retry the pull with new token
                    response = api.pull(
                        cursor, limit, excludeDevice,
                        includeRemaining.flag01(), normalizeTimestamps.flag01(),
                        if (tombstonesOnly) FLAG_01 else null,
                        cursorUuid = requestUuid
                    ).execute()
                    body = response.body()
                } else {
                    return@withContext Result.failure(Exception("HTTP 401: re-login failed after token expiry"))
                }
            }
            
            when {
                response.isSuccessful && body != null -> Result.success(body)
                else -> Result.failure(Exception("HTTP ${response.code()}"))
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    /**
     * جلب صف خادمي واحد بالكيان وlocal_uuid للتسوية/اعتماد الفائز
     * (مراجعة 2026-12-18 بند 9). كان يبحث في أقدم 100 صف عبر كل
     * الجداول بلا فلتر فلا يجد الصف عملياً في ~13.8 ألف صف.
     *
     * الترتيب المتوافق مع تطور Worker:
     *  1. نقطة `GET /api/sync/record?entity=&local_uuid=` إن وُجدت
     *     (استجابة `{record:{…}}` أو الصف عارياً أو `{record:null}`
     *     لغياب مؤكد).
     *  2. سحب مفتلر `entity`+`local_uuid` مع تصفح بالمؤشر حتى نهاية
     *     الصفحات — Worker أقدم يتجاهل الفلتر فيعيد صفحات عامة،
     *     والتصفح يجد الصف أينما كان بدل أقدم 100 فقط. سقف صفحات
     *     سخي يحمي من حلقة مؤشر لا يتقدم.
     *
     * @return نجاح بقيمة null = الصف غير موجود خادمياً تأكيداً
     *   (حُذف فيزيائياً أو لم يصل أصلاً)؛ فشل = لم نعرف (شبكة/HTTP).
     */
    suspend fun fetchServerRecord(entity: String, localUuid: String): Result<Map<String, Any>?> =
        withContext(Dispatchers.IO) {
            if (!ensureLoggedIn()) {
                return@withContext Result.failure(Exception("Not authenticated"))
            }
            try {
                fetchRecordEndpoint(entity, localUuid)?.let { return@withContext it }
                fetchRecordViaFilteredPull(entity, localUuid)
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                Result.failure(e)
            }
        }

    /**
     * محاولة نقطة record؛ null = النقطة غير موجودة عند هذا Worker
     * (404/405/501 — أو صف غائب، والتمييز بينهما بسقوطنا للسحب
     * المفتلر الذي يؤكد الغياب) فجرّب البديل. أي نتيجة أخرى نهائية.
     */
    private suspend fun fetchRecordEndpoint(
        entity: String,
        localUuid: String
    ): Result<Map<String, Any>?>? {
        var response = api.record(entity, localUuid).execute()
        if (response.code() == 401) {
            if (!login(config.username, config.password).isSuccess) {
                return Result.failure(Exception("HTTP 401: re-login failed"))
            }
            response = api.record(entity, localUuid).execute()
        }
        return when {
            response.isSuccessful -> {
                val body = response.body()
                val recordElement = when {
                    body?.isJsonObject == true && body.asJsonObject.has("record") ->
                        body.asJsonObject.get("record")
                    body?.isJsonObject == true && body.asJsonObject.has("data") ->
                        body.asJsonObject.get("data")
                    else -> body
                }
                // {record:null} غياب مؤكد من نقطة تعرف الصفوف.
                if (recordElement == null || recordElement.isJsonNull) {
                    Result.success(null)
                } else {
                    val row = recordElement.toWireRecordMap()
                    if (row == null) {
                        Result.failure(Exception("record endpoint returned a row without local_uuid"))
                    } else {
                        Result.success(row.withEntityTag(entity))
                    }
                }
            }
            response.code() in setOf(404, 405, 501) -> null
            else -> Result.failure(Exception("HTTP ${response.code()}"))
        }
    }

    /** سحب مفتلر بالكيان/UUID مع تصفح كامل بالمؤشر حتى العثور أو النهاية. */
    private suspend fun fetchRecordViaFilteredPull(
        entity: String,
        localUuid: String
    ): Result<Map<String, Any>?> {
        val canonical = com.marina.marina.data.sync.SyncWireFields.canonicalEntity(entity)
        var cursor = 0L
        var reloggedIn = false
        repeat(MAX_RECORD_SEARCH_PAGES) {
            var response = api.pull(
                cursor = cursor,
                limit = CloudflareConfig.FULL_PULL_BATCH_SIZE,
                entity = entity,
                localUuid = localUuid
            ).execute()
            if (response.code() == 401 && !reloggedIn) {
                reloggedIn = true
                if (!login(config.username, config.password).isSuccess) {
                    return Result.failure(Exception("HTTP 401: re-login failed"))
                }
                response = api.pull(
                    cursor = cursor,
                    limit = CloudflareConfig.FULL_PULL_BATCH_SIZE,
                    entity = entity,
                    localUuid = localUuid
                ).execute()
            }
            val body = response.body()
            if (!response.isSuccessful || body == null) {
                return Result.failure(Exception("HTTP ${response.code()}"))
            }
            val match = body.changes.orEmpty().firstOrNull { change ->
                val changeEntity = (change["_entity"] as? String)?.let {
                    com.marina.marina.data.sync.SyncWireFields.canonicalEntity(it)
                }
                changeEntity == canonical && change["local_uuid"] == localUuid
            }
            if (match != null) return Result.success(match)
            if (body.hasMore != true) return Result.success(null)
            val nextCursor = body.cursor?.toLongOrNull() ?: return Result.success(null)
            // مؤشر لا يتقدم = نهاية عملية؛ لا حلقة لا نهائية.
            if (nextCursor <= cursor) return Result.success(null)
            cursor = nextCursor
        }
        return Result.failure(
            Exception("record search exceeded $MAX_RECORD_SEARCH_PAGES pages for $entity/$localUuid")
        )
    }

    /** وسم `_entity` إن غاب عن صف نقطة record — المستوعب يوجّه به. */
    private fun Map<String, Any>.withEntityTag(entity: String): Map<String, Any> =
        if (this["_entity"] is String) this else this + ("_entity" to entity)

    /**
     * ✅ (فجوة #7) جلب التعارضات الخادمية المسجلة لعرضها في شاشة صحة
     * المزامنة — كان السجل خلف endpoint للمدير ولا شاشة عميل تقرؤه،
     * فالتعديل الخاسر في تعارض متزامن يختفي بلا أثر مرئي.
     */
    suspend fun fetchServerConflicts(limit: Int = 50): Result<List<WorkerConflict>> =
        withContext(Dispatchers.IO) {
            try {
                if (!ensureLoggedIn()) {
                    return@withContext Result.failure(Exception("غير مسجل الدخول"))
                }
                val response = api.conflicts(limit).execute()
                val body = response.body()
                if (response.isSuccessful && body?.conflicts != null) {
                    Result.success(body.conflicts)
                } else {
                    Result.failure(Exception("HTTP ${response.code()}"))
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                Result.failure(e)
            }
        }

    // ─── Push ────────────────────────────────────────────────────

    /**
     * دفع دفعة عمليات. الاستدعاء مسؤول عن احترام سقف 100 عملية/نداء.
     * عقد النتيجة: نجاح الاستدعاء ≠ نجاح كل عملية — يُقرأ results لكل
     * عملية على حدة (success/skipped/status).
     *
     * ✅ لا دفن بالمحاولات (بندا 3 و8): [onHttpResponse] يُستدعى
     * مرة واحدة فقط حين يصل رد نجاح فعلي (2xx) يحمل نتائج لكل
     * عملية — الرفض الدائم الصريح داخل النتائج وحده يدفن صفه.
     * فشل الشبكة وكل HTTP غير الناجح (401/403/404 عقد/اعتمادات،
     * 408/429، 5xx، وحتى 400 قد يسمّمه صف واحد) عابر لأغراض
     * الدفن: [PushFailureException.isTransient] دون عدّ محاولة،
     * فلا تُدفن تعديلات جهازٍ شبكته تحجب Worker أو خادمه معطّل.
     * فحوص ما قبل الإرسال لا تعدّ أيضاً.
     */
    suspend fun push(
        operations: List<WorkerPushOperation>,
        onHttpResponse: suspend () -> Unit = {}
    ): Result<WorkerPushResponse> =
        withContext(Dispatchers.IO) {
            if (operations.isEmpty()) {
                return@withContext Result.success(
                    WorkerPushResponse(results = emptyList(), summary = WorkerPushSummary(0, 0, 0, 0))
                )
            }
            if (operations.size > CloudflareConfig.PUSH_BATCH_SIZE) {
                return@withContext Result.failure(
                    PushFailureException(null, "Max ${CloudflareConfig.PUSH_BATCH_SIZE} operations per batch")
                )
            }
            try {
                // ✅ جذري لا ترقيعي (تشخيص "مزامنة المصروفات لا تعمل"):
                // كان يُحجب كل دفعة فيها مصروف مصنَّف خلف فحص قدرة
                // استباقي (GET /api/health/d1) — أي تعثر في ذلك الفحص
                // وحده (مهلة 8 ثوانٍ، Worker قديم لا يُرجع الحقل، شبكة
                // متذبذبة) كان يرمي استثناءً يُصنَّف "عابر" فيُعاد محاولة
                // الدفعة كاملة إلى ما لا نهاية بلا أي تقدّم — لا المصروف
                // يُرفع ولا الدفعة تتخطّاه. الفحص كان زائداً أصلاً: الخادم
                // يتعامل مع عمود غير معروف بأمان تام عبر whitelist حي
                // بالمخطط الفعلي (`cleanInsertRecord`/`buildUpdateStatement`
                // في database.ts) — لا "no such column"، والعملية تنجح دوماً (توافق أمامي)
                // مع تعارض مرئي غير حاجب (`dropped_fields`) يلتقطه
                // [OutboxRepository] إن أُسقط العمود فعلاً. إسقاط الفحص
                // هنا يزيل نقطة الفشل الوحيدة ويترك الشبكة والخادم
                // يحكمان النتيجة الفعلية بدل تخمين محلي مسبق.
                var response = api.push(WorkerPushRequest(operations)).execute()

                // ✅ P0-18: Handle 401 by re-login (token kept until a new one succeeds), then retry once
                if (response.code() == 401) {
                        val loginResult = login(config.username, config.password)
                    if (loginResult.isSuccess) {
                        response = api.push(WorkerPushRequest(operations)).execute()
                    } else {
                        // إعادة الدخول فشلت (غالباً شبكة): عابر، لا عدّ.
                        return@withContext Result.failure(
                            PushFailureException(null, "HTTP 401: re-login failed after token expiry")
                        )
                    }
                }

                val body = response.body()
                if (PushFailureException.isCountableHttpStatus(response.code())) {
                    onHttpResponse()
                }
                when {
                    response.isSuccessful && body != null -> {
                        lastFailureReason = null
                        Result.success(body)
                    }
                    else -> Result.failure(
                        PushFailureException(response.code(), "HTTP ${response.code()}")
                    )
                }
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (e: PushFailureException) {
                lastFailureReason = e.userReason
                Result.failure(e)
            } catch (e: Exception) {
                // لا رد HTTP (DNS/socket/timeout/قدرة محلية): عابر دائماً.
                val failure = PushFailureException(null, e.message ?: "network error", e)
                lastFailureReason = failure.userReason
                Result.failure(failure)
            }
        }

    // ─── Device identity ─────────────────────────────────────────

    /**
     * ✅ P1: يسجّل الجهاز على الخادم مع توكن FCM.
     *
     * `/api/devices/register` كان موجوداً في الـ Worker ولا يُستدعى أبداً من
     * Android، فلا صف `devices` ولا إشعارات دفع. يُسجَّل مرة واحدة لكل
     * (deviceId, fcmToken) — لا طلب في كل إقلاع.
     */
    suspend fun registerDeviceIfNeeded(): Boolean = withContext(Dispatchers.IO) {
        // لا كتابة CI في devices: اختبارات Robolectric/الإطلاق
        // تشغّل الرسم الحقيقي وتسجيلها يلوّث D1 بجهاز وهمي.
        if (isTestRuntime()) return@withContext false
        val deviceId = ensureDeviceId()
        val token = preferences.getFcmToken()
        val signature = "$deviceId|${token.orEmpty()}"
        if (preferences.getLastDeviceRegistration() == signature) return@withContext true
        if (!ensureLoggedIn()) return@withContext false
        try {
            val response = api.registerDevice(
                WorkerDeviceRegisterRequest(
                    deviceId = deviceId,
                    fcmToken = token,
                    deviceName = android.os.Build.MODEL,
                    platform = "android",
                    localUuid = deviceId
                )
            ).execute()
            val body = response.body()
            if (response.isSuccessful && body?.registered == true) {
                preferences.saveLastDeviceRegistration(signature)
                true
            } else {
                false
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            false
        }
    }

    private fun ensureDeviceId(): String {
        val existing = preferences.getDeviceId()
        if (!existing.isNullOrEmpty()) return existing
        val deviceId = "cf_dev_${System.currentTimeMillis()}"
        preferences.saveDeviceId(deviceId)
        return deviceId
    }
}

/**
 * فشل دفع مصنّف (بندا 3 و8): [httpStatus] null = لم يصل رد HTTP
 * أصلاً. كل فشل دفعة كاملة عابر لأغراض الدفن — الشبكة و4xx
 * (اعتمادات/عقد/صف مسمّم) و5xx — فلا يستهلك سقفاً ولا يدفن؛
 * الرفض الدائم يصل نتيجةً صريحة لكل عملية في رد 2xx وحده.
 */
class PushFailureException(
    val httpStatus: Int?,
    message: String,
    cause: Throwable? = null
) : Exception(message, cause) {

    val isTransient: Boolean get() = !isCountableHttpStatus(httpStatus)

    /** سبب دقيق للعرض بدل «شبكة» العامة. */
    val userReason: String
        get() = httpStatus?.let { PushFailureReason.forHttp(it) }
            ?: cause?.let { PushFailureReason.forThrowable(it) }
            ?: message ?: "تعذر الاتصال بالخادم"

    companion object {
        /** رد يحمل نتائج لكل عملية (2xx) وحده يُحسب محاولة. */
        fun isCountableHttpStatus(status: Int?): Boolean =
            status != null && status in 200..299
    }
}

/** تفاصيل آمنة ومحدودة لخطأ مزامنة محفوظ محلياً لعرضه في شاشة التشخيص. */
data class SyncErrorRecord(
    val id: String = "",
    /** آخر مرة وقع فيها هذا الخطأ (يُحدَّث عند التكرار). */
    val occurredAtMillis: Long = 0L,
    val operation: String = "sync",
    val message: String = "",
    val pullCursor: Long = 0L,
    val deviceId: String? = null,
    /** أول مرة وقع فيها؛ 0 في السجلات الإرثية = [occurredAtMillis]. */
    val firstOccurredAtMillis: Long = 0L,
    /** عدد مرات وقوعه مجمّعة في هذا السجل الواحد. */
    val repeatCount: Int = 1
)

/**
 * تخزين حالة المزامنة (توكن/مؤشرات/جهاز) — نفس المفاتيح السابقة مع
 * إضافة مؤشر السحب العام (last pull cursor) الذي يفرضه عقد الخادم.
 */
@Singleton
class SyncPreferences @Inject constructor(
    private val preferencesManager: EncryptedSharedPreferencesManager
) {
    companion object {
        private const val KEY_AUTH_TOKEN = "auth_token"
        private const val KEY_FCM_TOKEN = "fcm_token"
        private const val KEY_DEVICE_REGISTRATION = "device_registration_signature"
        private const val KEY_LAST_PULL = "last_pull_ts"
        private const val KEY_LAST_PUSH = "last_push_ts"
        private const val KEY_DEVICE_ID = "device_id"
        private const val KEY_FULL_SYNC_COMPLETE = "full_sync_complete"
        private const val KEY_CURRENT_USER = "current_user_json"

        /** لحظة إصدار جلسة الدخول (ms) — انتهاء استعادة «تذكرني». */
        private const val KEY_SESSION_ISSUED_AT = "session_issued_at_ms"
        private const val KEY_LAST_PULL_CURSOR = "last_pull_cursor"
        /** ✅ W7: المكوّن الثاني للمؤشر المركّب ("" = لا مكوّن ثانٍ). */
        private const val KEY_LAST_PULL_CURSOR_UUID = "last_pull_cursor_uuid"
        private const val KEY_FULL_REPLAY_PENDING = "cf_full_replay_pending"
        private const val KEY_SYNC_EPOCH = "cf_sync_epoch"
        private const val KEY_PULL_ROLE_SCOPE = "cf_pull_role_scope"
        private const val KEY_PULL_ROLE_REPLAY_PENDING = "cf_pull_role_replay_pending"
        private const val KEY_SYNC_ERROR_HISTORY = "cf_sync_error_history"
        private const val MAX_SYNC_ERROR_MESSAGE_LENGTH = 2_500

        // ✅ (2026-09-24) مفاتيح إعدادات المزامنة — نفس سلاسل Dart حرفياً
        // (unified_sync_settings_screen.dart l.59-68) لضمان التوافق.
        private const val KEY_AUTO_SYNC_ENABLED = "appwrite_auto_sync_enabled"
        private const val KEY_SYNC_ON_STARTUP = "appwrite_sync_on_startup"
        private const val KEY_BATTERY_OPTIMIZATION = "battery_optimization_enabled"
        private const val KEY_WIFI_ONLY = "wifi_only_sync"
        private const val KEY_SMART_SYNC = "smart_sync_enabled"
        // ✅ أعيدت التسمية في الفرع المرجعي (Flutter b2b9e6ba): sync_enabled
        // بدل الاسم القديم المرتبط بـ Appwrite — مع ترحيل القيمة أدناه.
        private const val KEY_CLOUDFLARE_SYNC = "sync_enabled"
        private const val KEY_CLOUDFLARE_SYNC_LEGACY = "appwrite_sync_enabled"
        private const val KEY_REALTIME_SYNC = "appwrite_realtime_sync_enabled"
        private const val KEY_SYNC_INTERVAL = "appwrite_sync_interval_minutes"

        /** ✅ (2026-09-24) تفضيل «تذكرني» — نظير AuthLocalStore في Dart. */
        private const val KEY_REMEMBER_ME = "remember_me"

        /** ✅ (2026-09-25) علم تطبيع الطوابع الخادمي (normalize_timestamps مرة واحدة). */
        private const val KEY_TS_NORMALIZATION_DONE = "cf_timestamp_normalization_done"

        /**
         * ✅ مسح الحذفيات التاريخي لمرة واحدة — نفس مفتاحي Dart
         * (`_kTombstoneSweepDoneKey` / `_kTombstoneSweepCursorKey`،
         * cloudflare_sync_manager.dart l.277-296): العلم يُضبط فقط على
         * اكتمال مسح ناجح، والمؤشر يُحفظ بعد كل صفحة مطبَّقة كي يستأنف
         * فشل شبكي من حيث توقف بدل إعادة المسح من الصفر.
         */
        private const val KEY_TOMBSTONE_SWEEP_DONE = "cf_tombstone_sweep_done"
        private const val KEY_TOMBSTONE_SWEEP_CURSOR = "cf_tombstone_sweep_cursor"
        /** ✅ W7: المكوّن الثاني لمؤشر مسح الحذفيات. */
        private const val KEY_TOMBSTONE_SWEEP_CURSOR_UUID = "cf_tombstone_sweep_cursor_uuid"

        /**
         * ✅ علم مرئي: [OutboxPushWorker] استنفد محاولاته غير العابرة
         * وبقيت صفوف pending بلا تقدم خلفي — يُقرأ من الشاشة الرئيسية
         * (ليس فقط شاشة تشخيص المزامنة) كي لا يكتشف المستخدم تعليق
         * رفع مالي إلا بفتح شاشة عميقة يدوياً.
         */
        private const val KEY_OUTBOX_WORKER_ESCALATED = "cf_outbox_worker_escalated"
    }

    /** عمق دورات السحب الجارية؛ يحميه قفل [SyncPreferences] نفسه. */
    private var pullCycleDepth = 0

    private val syncErrorHistoryGson = Gson()
    private val syncErrorHistoryType = object : TypeToken<List<SyncErrorRecord>>() {}.type

    /** حفظ آخر الأخطاء محلياً؛ لا تُخزّن حمولة السجلات أو رموز الدخول. */
    @Synchronized
    fun recordSyncError(
        operation: String,
        message: String,
        pullCursor: Long,
        deviceId: String?
    ) {
        val safeMessage = message
            .replace(Regex("(?i)bearer\\s+[^\\s,;]+"), "Bearer [محذوف]")
            .take(MAX_SYNC_ERROR_MESSAGE_LENGTH)
        val entry = SyncErrorRecord(
            id = UUID.randomUUID().toString(),
            occurredAtMillis = System.currentTimeMillis(),
            operation = operation.take(40),
            message = safeMessage,
            pullCursor = pullCursor,
            deviceId = deviceId?.take(100)
        )
        // تجميع المتكرر (DNS كل دورة) في سجل واحد بعدّاد، مع انتهاء
        // القديم وسقف السجلات المميزة — لا تراكم بلا حد.
        val updated = com.marina.marina.data.sync.SyncErrorHistoryPolicy.record(
            getSyncErrorHistoryRaw(), entry, entry.occurredAtMillis
        )
        preferencesManager.saveString(KEY_SYNC_ERROR_HISTORY, syncErrorHistoryGson.toJson(updated))
    }

    /** يُضبط عند تصعيد [OutboxPushWorker]، ويُمسح عند أي رفع يُستأنف. */
    fun setOutboxWorkerEscalated(value: Boolean) {
        preferencesManager.putBoolean(KEY_OUTBOX_WORKER_ESCALATED, value)
    }

    fun isOutboxWorkerEscalated(): Boolean =
        preferencesManager.getBoolean(KEY_OUTBOX_WORKER_ESCALATED, false)

    private fun getSyncErrorHistoryRaw(): List<SyncErrorRecord> {
        val serialized = preferencesManager.getString(KEY_SYNC_ERROR_HISTORY) ?: return emptyList()
        return runCatching {
            syncErrorHistoryGson.fromJson<List<SyncErrorRecord>>(serialized, syncErrorHistoryType)
                .orEmpty()
        }.getOrDefault(emptyList())
    }

    /**
     * السجل معروضاً مضغوطاً: المكرر الإرثي (قبل التجميع) يُدمج بعدّاد
     * والمنتهي يُحذف، ويُحفظ الضغط مرة واحدة إن تغيّر شيء.
     */
    @Synchronized
    fun getSyncErrorHistory(): List<SyncErrorRecord> {
        val raw = getSyncErrorHistoryRaw()
        val compacted = com.marina.marina.data.sync.SyncErrorHistoryPolicy.compact(
            raw, System.currentTimeMillis()
        )
        if (compacted != raw) {
            preferencesManager.saveString(
                KEY_SYNC_ERROR_HISTORY, syncErrorHistoryGson.toJson(compacted)
            )
        }
        return compacted
    }

    @Synchronized
    fun clearSyncErrorHistory() {
        preferencesManager.saveString(KEY_SYNC_ERROR_HISTORY, "[]")
    }

    /** يثبّت المستخدم الداخل (JSON) كي تحتفظ استعادة الجلسة بالهوية الحقيقية. */
    fun saveCurrentUserJson(json: String) {
        // متين: لقطة الجلسة يجب أن تنجو إغلاقاً فورياً بعد الدخول.
        preferencesManager.saveStringDurable(KEY_CURRENT_USER, json)
    }

    fun getCurrentUserJson(): String? {
        return preferencesManager.getString(KEY_CURRENT_USER)
    }

    fun clearCurrentUser() {
        preferencesManager.saveStringDurable(KEY_CURRENT_USER, "")
    }

    /** ختم إصدار الجلسة عند كل دخول ناجح؛ الاستعادة تفرض انتهاءه. */
    fun saveSessionIssuedAt(millis: Long) {
        preferencesManager.saveLongDurable(KEY_SESSION_ISSUED_AT, millis)
    }

    /** 0 = لا ختم (جلسة قبل هذا العقد) — الاستعادة ترفضها إغلاقاً آمناً. */
    fun getSessionIssuedAt(): Long = preferencesManager.getLong(KEY_SESSION_ISSUED_AT, 0L)

    fun clearSessionIssuedAt() {
        preferencesManager.saveLongDurable(KEY_SESSION_ISSUED_AT, 0L)
    }

    fun saveAuthToken(token: String) {
        // متين: دخول الخادم يُحتفظ به عبر إغلاق فوري كما في 1.0.0.204.
        preferencesManager.saveStringDurable(KEY_AUTH_TOKEN, token)
    }

    fun getAuthToken(): String? {
        return preferencesManager.getString(KEY_AUTH_TOKEN)
    }

    fun clearAuthToken() {
        preferencesManager.saveStringDurable(KEY_AUTH_TOKEN, "")
    }

    /** ✅ P1: توكن FCM للجهاز — يُخزّن من onNewToken ويُرسل للخادم. */
    fun saveFcmToken(token: String) {
        preferencesManager.saveString(KEY_FCM_TOKEN, token)
    }

    fun getFcmToken(): String? {
        val value = preferencesManager.getString(KEY_FCM_TOKEN)
        return value?.takeIf { it.isNotBlank() }
    }

    /** بصمة آخر تسجيل جهاز ناجح (deviceId|token) لمنع التكرار. */
    fun getLastDeviceRegistration(): String? = preferencesManager.getString(KEY_DEVICE_REGISTRATION)

    fun saveLastDeviceRegistration(signature: String) {
        preferencesManager.saveString(KEY_DEVICE_REGISTRATION, signature)
    }

    fun saveLastPullTs(ts: Long) {
        preferencesManager.saveLong(KEY_LAST_PULL, ts)
    }

    fun getLastPullTs(): Long {
        return preferencesManager.getLong(KEY_LAST_PULL, 0L)
    }

    fun saveLastPushTs(ts: Long) {
        preferencesManager.saveLong(KEY_LAST_PUSH, ts)
    }

    fun getLastPushTs(): Long {
        return preferencesManager.getLong(KEY_LAST_PUSH, 0L)
    }

    fun saveDeviceId(deviceId: String) {
        preferencesManager.saveString(KEY_DEVICE_ID, deviceId)
    }

    fun getDeviceId(): String? {
        return preferencesManager.getString(KEY_DEVICE_ID)
    }

    fun isFullSyncComplete(): Boolean {
        return preferencesManager.getBoolean(KEY_FULL_SYNC_COMPLETE, false)
    }

    fun setFullSyncComplete(complete: Boolean) {
        preferencesManager.putBoolean(KEY_FULL_SYNC_COMPLETE, complete)
    }

    // ─── مؤشر السحب العام (عقد worker: cursor updated_at) ───────

    fun prepareForLocalRestore() {
        preferencesManager.commitValues(mapOf(
            KEY_CLOUDFLARE_SYNC to false,
            KEY_LAST_PULL_CURSOR to 0L,
            KEY_LAST_PULL_CURSOR_UUID to "",
            KEY_LAST_PULL to 0L,
            KEY_FULL_REPLAY_PENDING to true,
            KEY_FULL_SYNC_COMPLETE to false,
            KEY_TS_NORMALIZATION_DONE to false
        ))
    }

    /**
     * ✅ W7: يُكتب المكوّنان معاً في تعديل واحد — مؤشر طابقه تقدّم وUUIDه
     * لم يفعل (أو العكس) يصف موضعاً لم يصل إليه العميل قط.
     * [cursorUuid] = null/فارغ يمسح المكوّن الثاني (حدّ طابق فقط).
     */
    fun saveLastPullCursor(cursor: Long, cursorUuid: String? = null) {
        preferencesManager.saveLongAndString(
            KEY_LAST_PULL_CURSOR, cursor,
            KEY_LAST_PULL_CURSOR_UUID, cursorUuid?.takeIf { it.isNotBlank() } ?: ""
        )
    }

    /**
     * نقطة تفتيش سحب ذرية: المؤشر بمكوّنيه وepoch وأعلام replay
     * واكتمال المزامنة في commitValues واحدة — موت العملية بين
     * كتابات منفصلة كان يترك مؤشر جيل مع epoch جيل آخر أو علم
     * replay ممسوحاً فوق صفحات لم تكتمل. null يعني «لا تغيير».
     */
    @Synchronized
    fun commitPullCheckpoint(
        cursor: Long,
        cursorUuid: String? = null,
        epoch: String? = null,
        fullReplayPending: Boolean? = null,
        fullSyncComplete: Boolean? = null
    ) {
        val values = mutableMapOf<String, Any>(
            KEY_LAST_PULL_CURSOR to cursor,
            KEY_LAST_PULL_CURSOR_UUID to
                (cursorUuid?.takeIf { it.isNotBlank() } ?: "")
        )
        epoch?.trim()?.takeIf { it.isNotEmpty() }
            ?.let { values[KEY_SYNC_EPOCH] = it }
        fullReplayPending?.let { values[KEY_FULL_REPLAY_PENDING] = it }
        fullSyncComplete?.let { values[KEY_FULL_SYNC_COMPLETE] = it }
        preferencesManager.commitValues(values)
    }

    fun getLastPullCursor(): Long {
        return preferencesManager.getLong(KEY_LAST_PULL_CURSOR, 0L)
    }

    /** المكوّن الثاني للمؤشر، أو null إن لم يُخزَّن (عقد cursor الرقمي). */
    fun getLastPullCursorUuid(): String? =
        preferencesManager.getString(KEY_LAST_PULL_CURSOR_UUID)?.takeIf { it.isNotBlank() }

    // ─── مسح الحذفيات التاريخي (نظير _sweepHistoricalTombstones) ───

    fun isTombstoneSweepDone(): Boolean =
        preferencesManager.getBoolean(KEY_TOMBSTONE_SWEEP_DONE, false)

    fun setTombstoneSweepDone(done: Boolean) {
        preferencesManager.putBoolean(KEY_TOMBSTONE_SWEEP_DONE, done)
    }

    /** مؤشر استئناف المسح — يبدأ من صفر ويُحفظ بعد كل صفحة مطبَّقة. */
    fun getTombstoneSweepCursor(): Long =
        preferencesManager.getLong(KEY_TOMBSTONE_SWEEP_CURSOR, 0L)

    fun getTombstoneSweepCursorUuid(): String? =
        preferencesManager.getString(KEY_TOMBSTONE_SWEEP_CURSOR_UUID)?.takeIf { it.isNotBlank() }

    /** ✅ W7: المكوّنان معاً في تعديل واحد (انظر [saveLastPullCursor]). */
    fun saveTombstoneSweepCursor(cursor: Long, cursorUuid: String? = null) {
        preferencesManager.saveLongAndString(
            KEY_TOMBSTONE_SWEEP_CURSOR, cursor,
            KEY_TOMBSTONE_SWEEP_CURSOR_UUID, cursorUuid?.takeIf { it.isNotBlank() } ?: ""
        )
    }

    /** تنظيف مؤشر الاستئناف بعد اكتمال المسح (العلم وحده يكفي بعدها). */
    fun clearTombstoneSweepCursor() {
        saveTombstoneSweepCursor(0L, null)
    }

    /**
     * إعادة تعيين المؤشر المسموم إلى سحب كامل نظيف — نظير كتلة Dart
     * (l.553-575 وl.2534-2552): تصفير المؤشر + إسقاط علامة full sync +
     * طلب إعادة لعب كاملة في الدورة القادمة. الكتابة commit متزامن لأن
     * القرار حارس سلامة بيانات لا تحسين.
     */
    @Synchronized
    fun resetPullCursorForFreshReplay() {
        preferencesManager.commitValues(
            mapOf(
                KEY_LAST_PULL_CURSOR to 0L,
                KEY_LAST_PULL_CURSOR_UUID to "",
                KEY_FULL_SYNC_COMPLETE to false,
                KEY_FULL_REPLAY_PENDING to true,
                KEY_PULL_ROLE_REPLAY_PENDING to false
            )
        )
    }

    /**
     * بداية دورة سحب: توسّع دور مؤجل من دورة ماتت/فشلت يُستهلك هنا
     * قبل قراءة المؤشر، فلا تبدأ الدورة من نقطة تجاوزت صفوفاً حساسة
     * لم تكن مرئية للدور المقيّد. الدورات المتداخلة (إعادة لعب epoch)
     * تستهلكه أيضاً قبل قراءة مؤشرها.
     */
    @Synchronized
    fun beginPullCycle() {
        pullCycleDepth++
        if (preferencesManager.getBoolean(KEY_PULL_ROLE_REPLAY_PENDING, false)) {
            resetPullCursorForFreshReplay()
        }
    }

    /**
     * نهاية دورة سحب: إن توسّع الدور أثناءها (401 ثم دخول مميّز مثلاً)
     * فالمؤشر الذي ثبّتته الدورة تجاوز صفوفاً لم ترها صفحاتها الأولى؛
     * يُصفَّر الآن ويُطلب replay كامل بدل أن تطمسه نهاية الدورة.
     * الفشل أيضاً يستهلك العلم: إعادة اللعب من الصفر هي الاسترداد.
     */
    @Synchronized
    fun endPullCycle() {
        if (pullCycleDepth > 0) pullCycleDepth--
        if (pullCycleDepth == 0 &&
            preferencesManager.getBoolean(KEY_PULL_ROLE_REPLAY_PENDING, false)
        ) {
            resetPullCursorForFreshReplay()
        }
    }

    fun isPullRoleReplayPending(): Boolean =
        preferencesManager.getBoolean(KEY_PULL_ROLE_REPLAY_PENDING, false)

    fun isFullReplayPending(): Boolean = preferencesManager.getBoolean(KEY_FULL_REPLAY_PENDING, false)

    fun setFullReplayPending(pending: Boolean) {
        preferencesManager.putBoolean(KEY_FULL_REPLAY_PENDING, pending)
    }

    /** آخر جيل خادمي معتمد؛ null قبل أول استجابة Worker تحمل epoch. */
    fun getSyncEpoch(): String? =
        preferencesManager.getString(KEY_SYNC_EPOCH)?.trim()?.takeIf { it.isNotEmpty() }

    fun saveSyncEpoch(epoch: String) {
        preferencesManager.saveString(KEY_SYNC_EPOCH, epoch.trim())
    }

    /**
     * نطاق رؤية السحب (مؤشر فوق غير مرئي): صفوف حساسة (app_users/
     * رواتب/تدقيق) لا يراها غير المدير، فمؤشر تقدم في جلسته يخفيها
     * عن جلسة مدير لاحقة على الجهاز نفسه إلى الأبد. عند توسّع
     * النطاق مقيّد→مميّز يُصفَّر المؤشر ويُطلب replay كامل؛ التضييق
     * لا يصفّر (المرئي سابقاً لا يُنسى). دور مجهول لا يغيّر شيئاً.
     *
     * @return true إن صُفّر المؤشر لتوسّع النطاق.
     */
    @Synchronized
    fun notePullRoleScope(privileged: Boolean?): Boolean {
        if (privileged == null) return false
        val scope = if (privileged) "privileged" else "restricted"
        val previous = preferencesManager.getString(KEY_PULL_ROLE_SCOPE)
        if (previous == scope) return false
        if (previous == "restricted" && privileged) {
            if (pullCycleDepth > 0) {
                // أثناء سحب جارٍ: التصفير الفوري تطمسه نهاية الدورة
                // بمؤشرها المحلي المتقدم. علم دائم يُكتب قبل حفظ
                // النطاق (موت العملية بينهما يعيد الاستهلاك لا يفقده)
                // ويُستهلك عند نهاية الدورة أو بداية التالية.
                preferencesManager.commitValues(
                    mapOf(
                        KEY_PULL_ROLE_REPLAY_PENDING to true,
                        KEY_PULL_ROLE_SCOPE to scope
                    )
                )
            } else {
                preferencesManager.commitValues(
                    mapOf(
                        KEY_LAST_PULL_CURSOR to 0L,
                        KEY_LAST_PULL_CURSOR_UUID to "",
                        KEY_FULL_SYNC_COMPLETE to false,
                        KEY_FULL_REPLAY_PENDING to true,
                        KEY_PULL_ROLE_REPLAY_PENDING to false,
                        KEY_PULL_ROLE_SCOPE to scope
                    )
                )
            }
            return true
        }
        preferencesManager.saveStringDurable(KEY_PULL_ROLE_SCOPE, scope)
        return false
    }

    fun getPullRoleScope(): String? =
        preferencesManager.getString(KEY_PULL_ROLE_SCOPE)

    // ─── ✅ (2026-09-25) علم تطبيع الطوابع الخادمي ───────────────
    //
    // normalize_timestamps=1 يُطلب في أول صفحة من أول سحب كامل فقط
    // (شفاء خادمي لطوابع المللي القديمة — عقد Dart
    // _timestampNormalizationDone) — الطلب في كل دورة يضاعف زمن السحب.

    fun isTimestampNormalizationDone(): Boolean =
        preferencesManager.getBoolean(KEY_TS_NORMALIZATION_DONE, false)

    fun setTimestampNormalizationDone(done: Boolean) {
        preferencesManager.putBoolean(KEY_TS_NORMALIZATION_DONE, done)
    }

    // ─── ✅ (2026-09-24) إعدادات المزامنة — نفس مفاتيح Dart ─────
    //
    // نقل 1:1 لمفاتيح unified_sync_settings_screen.dart (فرع
    // feat/cloudflare-sync-execution) — «هذه المفاتيح متوافقة مع
    // القارئات الحقيقية في sync_performance_optimizer.dart و
    // smart_sync_manager.dart — لا مفاتيح ميتة» (تعليق Dart P0).

    /** تفعيل المزامنة التلقائية (appwrite_auto_sync_enabled — افتراضياً true). */
    fun getAutoSyncEnabled(): Boolean =
        preferencesManager.getBoolean(KEY_AUTO_SYNC_ENABLED, true)

    fun setAutoSyncEnabled(enabled: Boolean) {
        preferencesManager.putBoolean(KEY_AUTO_SYNC_ENABLED, enabled)
    }

    /** المزامنة عند بدء التشغيل (appwrite_sync_on_startup — افتراضياً true). */
    fun getSyncOnStartup(): Boolean =
        preferencesManager.getBoolean(KEY_SYNC_ON_STARTUP, true)

    fun setSyncOnStartup(enabled: Boolean) {
        preferencesManager.putBoolean(KEY_SYNC_ON_STARTUP, enabled)
    }

    /** تحسين البطارية (battery_optimization_enabled — افتراضياً true). */
    fun getBatteryOptimization(): Boolean =
        preferencesManager.getBoolean(KEY_BATTERY_OPTIMIZATION, true)

    fun setBatteryOptimization(enabled: Boolean) {
        preferencesManager.putBoolean(KEY_BATTERY_OPTIMIZATION, enabled)
    }

    /** WiFi فقط (wifi_only_sync — افتراضياً false). */
    fun getWifiOnly(): Boolean =
        preferencesManager.getBoolean(KEY_WIFI_ONLY, false)

    fun setWifiOnly(enabled: Boolean) {
        preferencesManager.putBoolean(KEY_WIFI_ONLY, enabled)
    }

    /** المزامنة الذكية (smart_sync_enabled — افتراضياً true). */
    fun getSmartSyncEnabled(): Boolean =
        preferencesManager.getBoolean(KEY_SMART_SYNC, true)

    fun setSmartSyncEnabled(enabled: Boolean) {
        preferencesManager.putBoolean(KEY_SMART_SYNC, enabled)
    }

    /** تفعيل مزامنة Cloudflare (sync_enabled — افتراضياً true). */
    fun getCloudflareSyncEnabled(): Boolean {
        preferencesManager.migrateBooleanKey(
            KEY_CLOUDFLARE_SYNC_LEGACY,
            KEY_CLOUDFLARE_SYNC
        )
        return preferencesManager.getBoolean(KEY_CLOUDFLARE_SYNC, true)
    }

    fun setCloudflareSyncEnabled(enabled: Boolean) {
        preferencesManager.putBoolean(KEY_CLOUDFLARE_SYNC, enabled)
    }

    /** المزامنة الفورية Realtime (appwrite_realtime_sync_enabled — افتراضياً true). */
    fun getRealtimeSyncEnabled(): Boolean =
        preferencesManager.getBoolean(KEY_REALTIME_SYNC, true)

    fun setRealtimeSyncEnabled(enabled: Boolean) {
        preferencesManager.putBoolean(KEY_REALTIME_SYNC, enabled)
    }

    /** فترة المزامنة بالدقائق (appwrite_sync_interval_minutes — افتراضياً 15). */
    fun getSyncIntervalMinutes(): Int =
        preferencesManager.getLong(KEY_SYNC_INTERVAL, 15L).toInt()

    fun setSyncIntervalMinutes(minutes: Int) {
        preferencesManager.saveLong(KEY_SYNC_INTERVAL, minutes.toLong())
    }

    /** ✅ «تذكرني» — الافتراضي true مثل Dart (_rememberMe = true). */
    fun getRememberMe(): Boolean = preferencesManager.getBoolean(KEY_REMEMBER_ME, true)

    fun setRememberMe(value: Boolean) {
        preferencesManager.putBooleanDurable(KEY_REMEMBER_ME, value)
    }
}


/**
 * تصنيف سبب فشل الاتصال بصياغة عربية دقيقة: رسالة «شبكة» العامة
 * كانت تخفي DNS والحجب والمهلة وTLS و5xx كلها فلا يعرف المستخدم
 * ولا التشخيص أين انقطع الطريق.
 */
object PushFailureReason {
    fun forHttp(status: Int): String = when {
        status == 401 || status == 403 -> "رفض الخادم الدخول (HTTP $status)"
        status == 408 -> "انتهت مهلة الخادم (HTTP 408)"
        status == 429 -> "تجاوز حد الطلبات على الخادم (HTTP 429)"
        status in 521..530 -> "نقطة Cloudflare لا تصل إلى الخادم (HTTP $status)"
        status >= 500 -> "خطأ داخل الخادم (HTTP $status)"
        else -> "رفض الخادم الطلب (HTTP $status)"
    }

    fun forThrowable(error: Throwable): String {
        var current: Throwable? = error
        while (current != null) {
            when (current) {
                is java.net.UnknownHostException ->
                    return "تعذر حل اسم الخادم (DNS) — الشبكة أو الحجب يمنع الوصول"
                is java.net.SocketTimeoutException,
                is java.io.InterruptedIOException ->
                    return "انتهت مهلة الاتصال بالخادم"
                is javax.net.ssl.SSLException ->
                    return "فشل اتصال TLS/SSL الآمن بالخادم"
                is java.net.ConnectException ->
                    return "رُفض الاتصال بالخادم"
                is java.net.SocketException ->
                    return "قُطع الاتصال بالخادم أثناء الرفع"
            }
            current = current.cause
        }
        return error.message?.takeIf { it.isNotBlank() }
            ?: "تعذر الاتصال بالخادم"
    }
}
