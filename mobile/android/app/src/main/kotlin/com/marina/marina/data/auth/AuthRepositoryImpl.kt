package com.marina.marina.data.auth

import com.google.gson.Gson
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.domain.model.AppUserAccount
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.repository.AppUsersRepository
import com.marina.marina.domain.repository.AuthRepository
import com.marina.marina.domain.repository.LocalAppUserAuth
import com.marina.marina.domain.session.UserSessionManager
import dagger.Lazy
import javax.inject.Inject
import javax.inject.Singleton

@Singleton
class AuthRepositoryImpl @Inject constructor(
    private val syncServiceProvider: Lazy<CloudflareSyncService>,
    private val preferences: SyncPreferences,
    private val sessionManager: UserSessionManager,
    // كسول كي لا يبني دخولُ الحساب المدمج/استعادةُ الجلسة رسمَ قاعدة البيانات.
    private val appUsersRepositoryProvider: Lazy<AppUsersRepository>
) : AuthRepository {

    // Restoring/local login/logout need preferences, not Retrofit/OkHttp.
    // Keep the same singleton service for explicit remote authentication.
    private val syncService: CloudflareSyncService get() = syncServiceProvider.get()
    private val gson = Gson()

    companion object {
        /**
         * عمر جلسة الاحتفاظ الأقصى دون فتح: 30 يوماً من آخر دخول
         * أو استعادة ناجحة (تجديد منزلق عند كل فتح)، بعدها دخول
         * جديد بكلمة المرور. جلسة تُستخدم يومياً لا تنتهي عملياً
         * بأمر المالك «الاحتفاظ بالجلسة» (2026-12-18).
         */
        internal const val SESSION_TTL_MS = 30L * 24L * 60L * 60L * 1_000L

        /** هل انتهت جلسة مختومة عند [issuedAtMs] بحلول [nowMs]؟ غياب الختم = منتهية. */
        internal fun isSessionExpired(issuedAtMs: Long, nowMs: Long): Boolean =
            issuedAtMs <= 0L || nowMs < issuedAtMs || nowMs - issuedAtMs > SESSION_TTL_MS
    }

    override suspend fun login(username: String, password: String, rememberMe: Boolean): Result<AuthUser> {
        // أمر المالك (2026-12-18): الجلسة تُحتفظ دائماً وتُستعاد
        // عند كل فتح — خانة «تذكرني» لم تعد تقطع الاحتفاظ، وقيمة
        // قديمة false مخزنة لا تحبس المستخدم في دخول كل مرة.
        preferences.setRememberMe(true)

        // Built-in administrator: the fixed local account unlocks the app locally.
        // Checked BEFORE the network so the login screen works offline
        // and never depends on Worker availability.
        if (LocalAdminAuth.matches(username, password)) {
            return Result.success(startLocalAdminSession(username))
        }

        // حسابات app_users المتزامنة تدخل محلياً بلا شبكة وبصلاحياتها
        // الفعلية (نظير validateCredentials في Dart: محلي ثم سحابي).
        // الترتيب مقصود: المدمج أولاً كما هو، ثم app_users، ثم Worker —
        // فلا ينكسر مسار Worker القائم: إن لم يوجد الحساب محلياً أو لم
        // تطابق كلمته محلياً جرّبنا Worker كما اليوم (قد يكون حسابه في
        // جدول users المنفصل). الاستثناء الوحيد: حساب محلي معطّل كلمته
        // صحيحة يُرفض صراحة ولا يُفتح له باب خلفي عبر Worker.
        when (val local = appUsersRepositoryProvider.get().authenticate(username, password)) {
            is LocalAppUserAuth.Success ->
                return Result.success(startLocalAppUserSession(local.account))
            LocalAppUserAuth.Disabled ->
                return Result.failure(
                    IllegalStateException("هذا الحساب معطّل — راجع مدير النظام")
                )
            LocalAppUserAuth.NotFound, LocalAppUserAuth.InvalidPassword -> Unit
        }

        val tokenResult = syncService.login(username, password)
        return tokenResult.fold(
            onSuccess = { _ ->
                ensureDeviceId()
                // Dart auth_local_store.dart l.355-412 — the Worker response
                // carries the REAL user metadata (id / username / role). The
                // role drives RBAC: 'admin' -> permissions ['all']; every other
                // role keeps its own (restricted) permission set.
                val workerUser = syncService.lastLoginUser
                // دور غائب/فارغ لا يترجم مديراً (إغلاق آمن): موظف
                // بلا صلاحيات حتى يثبت الخادم غير ذلك.
                val role = workerUser?.role?.trim()?.lowercase()
                    ?.takeIf { it.isNotEmpty() } ?: "employee"
                val user = AuthUser(
                    id = workerUser?.id?.toLongOrNull()?.toInt() ?: 1,
                    username = workerUser?.username?.trim() ?: username.trim(),
                    fullName = workerUser?.username?.trim() ?: username.trim(),
                    userType = role,
                    permissions = if (role == "admin") listOf("all") else emptyList()
                )
                persistUser(user)
                sessionManager.startSession(user)
                Result.success(user)
            },
            onFailure = { Result.failure(it) }
        )
    }

    /**
     * استعادة جلسة «تذكرني» بإغلاق آمن (مراجعة 2026-12-18 أمن 3):
     * JSON هوية غائب/فاسد لا يفترض مديراً أبداً — كان غيابه مع
     * توكن متبقٍّ يفتح جلسة admin/all كاملة. كل شك يقطع الجلسة
     * ويمسح بقاياها فيعود المستخدم لشاشة الدخول:
     *  • لا ختم إصدار أو تجاوز 30 يوماً دون فتح أو ختم مستقبلي
     *    (ساعة رجعت).
     *  • هوية app_users (cloudUserId): فحص وجود/نشاط/
     *    credentials_version مقابل الحساب الحي — تعطيل/حذف/تغيير
     *    كلمة أو صلاحيات (يزيد النسخة) يقطع الجلسة، والصلاحيات
     *    تُبنى من الحساب الحالي لا اللقطة. لقطة قبل عقد النسخة
     *    (0) تُعتمد بعد فحص الوجود/النشاط وتُختم بالنسخة الحالية.
     * جلسة المستخدم منفصلة عن توكن المزامنة (2026-12-18): التوكن
     * نفسه كان يُكتب فوقه JWT خدمي ويُمسح عند 401 مزامنة أو ينتهي
     * exp فيقتل جلسة صالحة ويفرض دخولاً جديداً. حضور الجلسة هو
     * لقطة الهوية المشفرة + ختمها — تسجيل الخروج يمسحهما معاً،
     * فلا تُبعث جلسة خرجت. عطل قاعدة بيانات عابر عند فحص الحساب
     * لا يمسح الجلسة: يُرفض هذا الفتح فقط وتُعاد المحاولة لاحقاً.
     * استعادة ناجحة تجدّد الختم (منزلق) فلا تنتهي جلسة مستخدمة.
     */
    override suspend fun restoreSession(): AuthUser? {
        val now = System.currentTimeMillis()
        if (isSessionExpired(preferences.getSessionIssuedAt(), now)) {
            // لا ختم = لا جلسة محفوظة أصلاً (أو قبل عقد الختم):
            // مسح البقايا مرة واحدة، وبعد دخول واحد تُحتفظ الجلسة.
            if (preferences.getCurrentUserJson().isNullOrBlank() &&
                preferences.getSessionIssuedAt() <= 0L
            ) {
                return null
            }
            clearStoredSession()
            return null
        }

        val stored = preferences.getCurrentUserJson()
        val snapshot = if (!stored.isNullOrBlank()) {
            try { gson.fromJson(stored, AuthUser::class.java) } catch (_: Exception) { null }
        } else null
        if (snapshot == null || snapshot.username.isBlank()) {
            clearStoredSession()
            return null
        }

        val appUserUuid = snapshot.cloudUserId?.trim()?.takeIf { it.isNotEmpty() }
        val restored = if (appUserUuid != null) {
            val account = try {
                appUsersRepositoryProvider.get().accountByUuid(appUserUuid)
            } catch (_: Exception) {
                // عطل عابر (قفل/ترحيل قاعدة): إغلاق آمن لهذا الفتح
                // دون مسح الجلسة، فتُستعاد في فتح لاحق بدل دخول جديد.
                return null
            }
            if (account == null || !account.active) {
                clearStoredSession()
                return null
            }
            if (snapshot.credentialsVersion > 0 &&
                snapshot.credentialsVersion != account.credentialsVersion
            ) {
                // كلمة/صلاحيات/تفعيل تغيّرت منذ الدخول: قطع الجلسة.
                clearStoredSession()
                return null
            }
            // صلاحيات/نوع من الحساب الحي — تخفيض وصل بالمزامنة
            // يسري فوراً ولو لم تُقطع الجلسة.
            val fresh = AuthUser(
                id = 0,
                username = account.username,
                fullName = account.displayName,
                userType = account.userType,
                cloudUserId = account.localUuid,
                permissions = if (account.isAdminAccount) listOf("all")
                    else account.permissions.toList(),
                credentialsVersion = account.credentialsVersion
            )
            if (fresh != snapshot) {
                try {
                    preferences.saveCurrentUserJson(gson.toJson(fresh))
                } catch (_: Exception) {
                    // تحديث اللقطة أفضل جهد؛ الجلسة الحية صحيحة.
                }
            }
            fresh
        } else {
            snapshot
        }
        // تجديد منزلق: كل فتح ناجح يمدّ الاحتفاظ 30 يوماً أخرى،
        // فلا يفاجأ مستخدم يومي بدخول جديد بعد شهر من أول دخول.
        preferences.saveSessionIssuedAt(now)
        sessionManager.startSession(restored)
        return restored
    }

    override fun logout() {
        sessionManager.endSession()
        clearStoredSession()
    }

    /**
     * مسح بقايا جلسة مستخدم مرفوضة/منتهية كي لا تُبعث في إقلاع
     * لاحق — دون مسح توكن دخول الخادم (JWT المزامنة منفصل ويُحتفظ
     * به كما في 1.0.0.204؛ كان مسحه هنا يفرض دخول خادم جديد بعد
     * كل رفض جلسة محلية). التوكن المحلي وحده يُمسح.
     */
    private fun clearStoredSession() {
        val token = preferences.getAuthToken()
        if (!token.isNullOrEmpty() && LocalSessionToken.isLocal(token)) {
            preferences.saveAuthToken("")
        }
        preferences.clearCurrentUser()
        preferences.clearSessionIssuedAt()
    }

    /**
     * الدخول المحلي لا يكتب فوق JWT خادم قائم: الاحتفاظ بدخول
     * الخادم كما في 1.0.0.204 يعني مزامنة جاهزة فوراً بلا دخول
     * جديد. التوكن المحلي يُحفظ فقط عند غياب توكن خادم.
     */
    private fun preserveServerTokenOrSaveLocal(localToken: String) {
        val current = preferences.getAuthToken()
        if (current.isNullOrEmpty() || LocalSessionToken.isLocal(current)) {
            preferences.saveAuthToken(localToken)
        }
    }

    private fun persistUser(user: AuthUser) {
        // ختم الإصدار مع كل دخول ناجح — الاستعادة تفرض انتهاءه.
        preferences.saveSessionIssuedAt(System.currentTimeMillis())
        try {
            preferences.saveCurrentUserJson(gson.toJson(user))
        } catch (_: Exception) {
            // Persistence is best-effort; the in-memory session still works.
        }
    }

    private fun startLocalAdminSession(username: String): AuthUser {
        preserveServerTokenOrSaveLocal(LocalAdminAuth.LOCAL_ADMIN_TOKEN)
        ensureDeviceId()
        val user = AuthUser(
            id = 1,
            username = username.trim().ifEmpty { LocalAdminAuth.ADMIN_USERNAME },
            fullName = "Admin",
            userType = "admin",
            permissions = listOf("all")
        )
        persistUser(user)
        sessionManager.startSession(user)
        return user
    }

    /**
     * جلسة حساب `app_users` محلية: توكن محلي بهوية UUID (ليس JWT —
     * المزامنة تسجّل دخولها الخدمي الكسول كما مع الحساب المدمج)،
     * والصلاحيات الفعلية من JSON الحساب؛ المدير (`admin`/`all`)
     * يحصل `all` كما في Dart.
     */
    private fun startLocalAppUserSession(account: AppUserAccount): AuthUser {
        preserveServerTokenOrSaveLocal(LocalSessionToken.forAppUser(account.localUuid))
        ensureDeviceId()
        val user = AuthUser(
            id = 0,
            username = account.username,
            fullName = account.displayName,
            userType = account.userType,
            cloudUserId = account.localUuid,
            permissions = if (account.isAdminAccount) listOf("all")
                else account.permissions.toList(),
            credentialsVersion = account.credentialsVersion
        )
        persistUser(user)
        sessionManager.startSession(user)
        return user
    }

    private fun ensureDeviceId(): String {
        val existing = preferences.getDeviceId()
        if (existing != null) return existing
        val deviceId = "cf_dev_${System.currentTimeMillis()}"
        preferences.saveDeviceId(deviceId)
        return deviceId
    }
}
