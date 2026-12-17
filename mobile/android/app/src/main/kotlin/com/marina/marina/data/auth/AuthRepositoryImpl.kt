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
         * عمر جلسة «تذكرني» الأقصى: 30 يوماً من الدخول، بعدها
         * دخول جديد بكلمة المرور. التوكن المحلي بلا انتهاء كان
         * جلسة أبدية على جهاز مشترك (مراجعة 2026-12-18 أمن 3).
         */
        internal const val SESSION_TTL_MS = 30L * 24L * 60L * 60L * 1_000L

        /** هل انتهت جلسة مختومة عند [issuedAtMs] بحلول [nowMs]؟ غياب الختم = منتهية. */
        internal fun isSessionExpired(issuedAtMs: Long, nowMs: Long): Boolean =
            issuedAtMs <= 0L || nowMs < issuedAtMs || nowMs - issuedAtMs > SESSION_TTL_MS

        /**
         * انتهاء JWT خادمي من دعوى `exp` إن حملها (Worker الحالي قد
         * لا يختم انتهاءً — غيابها لا يرفض وحده، وختم جلستنا المحلي
         * يحكم الاستعادة). توكن غير JWT الشكل يعيد null.
         */
        internal fun jwtExpiryMillis(token: String): Long? {
            val parts = token.split('.')
            if (parts.size != 3) return null
            return try {
                val payload = String(
                    android.util.Base64.decode(
                        parts[1],
                        android.util.Base64.URL_SAFE or android.util.Base64.NO_PADDING or
                            android.util.Base64.NO_WRAP
                    ),
                    Charsets.UTF_8
                )
                val exp = com.google.gson.JsonParser.parseString(payload)
                    .asJsonObject.get("exp")?.takeIf { it.isJsonPrimitive }?.asLong
                exp?.times(1_000L)
            } catch (_: Exception) {
                null
            }
        }
    }

    override suspend fun login(username: String, password: String, rememberMe: Boolean): Result<AuthUser> {
        // ✅ (2026-09-24) حفظ تفضيل «تذكرني» — نفس عقد Dart (login_screen.dart
        // → authProvider.login(…, rememberMe:)) — يقرر استعادة الجلسة لاحقاً.
        preferences.setRememberMe(rememberMe)

        // Built-in administrator: admin/admin unlocks the app locally.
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
     *  • لا ختم إصدار أو تجاوز 30 يوماً أو ختم مستقبلي (ساعة رجعت).
     *  • هوية app_users (cloudUserId): فحص وجود/نشاط/
     *    credentials_version مقابل الحساب الحي — تعطيل/حذف/تغيير
     *    كلمة أو صلاحيات (يزيد النسخة) يقطع الجلسة، والصلاحيات
     *    تُبنى من الحساب الحالي لا اللقطة. لقطة قبل عقد النسخة
     *    (0) تُعتمد بعد فحص الوجود/النشاط وتُختم بالنسخة الحالية.
     *  • JWT خادمي منتهي الدعوى exp يُرفض.
     * توكن المزامنة قد يكون JWT خدمياً كتبه الدخول الكسول فوق
     * التوكن المحلي، لذا فحص app_users يتبع هوية اللقطة لا شكل
     * التوكن.
     */
    override suspend fun restoreSession(): AuthUser? {
        // ✅ «تذكرني» غير مفعّل = لا استعادة للجلسة (نفس Dart).
        if (!preferences.getRememberMe()) return null
        val token = preferences.getAuthToken()
        val deviceId = preferences.getDeviceId()
        // An empty token is what logout() leaves behind — treating it as
        // "session present" would resurrect a signed-out session, so an
        // empty token (or missing device id) means signed out.
        if (token.isNullOrEmpty() || deviceId == null) return null

        val now = System.currentTimeMillis()
        if (isSessionExpired(preferences.getSessionIssuedAt(), now)) {
            clearStoredSession()
            return null
        }
        val jwtExpiry = jwtExpiryMillis(token)
        if (jwtExpiry != null && jwtExpiry <= now) {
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
                null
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
        sessionManager.startSession(restored)
        return restored
    }

    override fun logout() {
        sessionManager.endSession()
        clearStoredSession()
    }

    /** مسح بقايا جلسة مرفوضة/منتهية كي لا تُبعث في إقلاع لاحق. */
    private fun clearStoredSession() {
        preferences.saveAuthToken("")
        preferences.clearCurrentUser()
        preferences.clearSessionIssuedAt()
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
        preferences.saveAuthToken(LocalAdminAuth.LOCAL_ADMIN_TOKEN)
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
        preferences.saveAuthToken(LocalSessionToken.forAppUser(account.localUuid))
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
