package com.marina.marina.data.auth

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.google.gson.Gson
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.AppUserAccount
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.repository.AppUsersRepository
import com.marina.marina.domain.repository.LocalAppUserAuth
import com.marina.marina.domain.session.UserSessionManager
import dagger.Lazy
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * استعادة جلسة بإغلاق آمن (مراجعة 2026-12-18 أمن 3): JSON غائب/
 * فاسد لا يفترض مديراً، فحص وجود/نشاط/credentials_version،
 * انتهاء 30 يوماً دون فتح؛ توكن المزامنة المنتهي/الممسوح
 * لا يقتل جلسة المستخدم، والاستعادة تجدّد الختم منزلقاً.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class SessionRestoreFailClosedTest {

    private lateinit var context: Context
    private lateinit var preferences: SyncPreferences
    private lateinit var sessions: UserSessionManager
    private var account: AppUserAccount? = null

    private val fakeUsers = object : AppUsersRepository {
        override fun observeAccounts() = emptyFlow<List<AppUserAccount>>()
        override suspend fun create(
            fullName: String, username: String, password: String,
            confirmPassword: String, userType: String, permissions: Set<String>
        ) = error("unused")
        override suspend fun update(
            localUuid: String, fullName: String, userType: String,
            permissions: Set<String>, newPassword: String,
            confirmPassword: String, currentUsername: String?
        ) = error("unused")
        override suspend fun updatePermissions(
            localUuid: String, permissions: Set<String>, currentUsername: String?
        ) = error("unused")
        override suspend fun setActive(
            localUuid: String, active: Boolean, currentUsername: String?
        ) = error("unused")
        override suspend fun delete(localUuid: String, currentUsername: String?) =
            error("unused")
        override suspend fun authenticate(username: String, password: String) =
            if (username == "fixture-admin") {
                LocalAppUserAuth.Success(
                    AppUserAccount(
                        localUuid = "uuid-fixture-admin",
                        username = "fixture-admin",
                        fullName = "Fixture Admin",
                        userType = "admin",
                        permissions = setOf("all")
                    )
                )
            } else {
                LocalAppUserAuth.NotFound
            }
        override suspend fun accountByUuid(localUuid: String): AppUserAccount? =
            account?.takeIf { it.localUuid == localUuid }
    }

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
        preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        sessions = UserSessionManager()
        sessions.endSession()
        account = null
        preferences.setRememberMe(true)
        preferences.saveAuthToken("synthetic-jwt")
        preferences.saveDeviceId("synthetic-device")
        preferences.saveSessionIssuedAt(System.currentTimeMillis())
    }

    @After
    fun tearDown() {
        sessions.endSession()
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
    }

    private fun repository() = AuthRepositoryImpl(
        Lazy { error("Restore must not construct the remote graph") },
        preferences,
        sessions,
        Lazy { fakeUsers }
    )

    @Test
    fun missingUserJsonNeverAssumesAdmin() = runBlocking {
        preferences.saveCurrentUserJson("")
        assertNull(repository().restoreSession())
        assertNull(sessions.currentUser.value)
        // بقايا جلسة المستخدم مُسحت فلا تُبعث، وتوكن دخول الخادم
        // منفصل يُحتفظ به كما في 1.0.0.204.
        assertTrue(preferences.getCurrentUserJson().isNullOrEmpty())
        assertEquals("synthetic-jwt", preferences.getAuthToken())
    }

    @Test
    fun corruptUserJsonNeverAssumesAdmin() = runBlocking {
        preferences.saveCurrentUserJson("{not-json")
        assertNull(repository().restoreSession())
        assertNull(sessions.currentUser.value)
        assertFalse(sessions.isSessionActive)
    }

    @Test
    fun expiredSessionStampIsRejected() = runBlocking {
        val user = AuthUser(username = "admin", userType = "admin", permissions = listOf("all"))
        preferences.saveCurrentUserJson(Gson().toJson(user))
        preferences.saveSessionIssuedAt(
            System.currentTimeMillis() - AuthRepositoryImpl.SESSION_TTL_MS - 1_000L
        )
        assertNull(repository().restoreSession())
        assertNull(sessions.currentUser.value)
    }

    @Test
    fun missingSessionStampIsRejected() = runBlocking {
        val user = AuthUser(username = "admin", userType = "admin", permissions = listOf("all"))
        preferences.saveCurrentUserJson(Gson().toJson(user))
        preferences.clearSessionIssuedAt()
        assertNull(repository().restoreSession())
    }

    private fun appUserSnapshot(credentialsVersion: Int) = AuthUser(
        username = "sami", fullName = "سامي", userType = "employee",
        cloudUserId = "uuid-sami", permissions = listOf("dashboard", "rooms.view"),
        credentialsVersion = credentialsVersion
    )

    private fun liveAccount(
        active: Boolean = true,
        credentialsVersion: Int = 3,
        permissions: Set<String> = setOf("dashboard", "rooms.view")
    ) = AppUserAccount(
        localUuid = "uuid-sami", username = "sami", fullName = "سامي",
        userType = "employee", permissions = permissions, active = active,
        credentialsVersion = credentialsVersion
    )

    @Test
    fun disabledAppUserSessionIsCut() = runBlocking {
        account = liveAccount(active = false)
        preferences.saveCurrentUserJson(Gson().toJson(appUserSnapshot(3)))
        assertNull(repository().restoreSession())
        assertNull(sessions.currentUser.value)
    }

    @Test
    fun deletedAppUserSessionIsCut() = runBlocking {
        account = null
        preferences.saveCurrentUserJson(Gson().toJson(appUserSnapshot(3)))
        assertNull(repository().restoreSession())
    }

    @Test
    fun credentialsVersionChangeCutsSession() = runBlocking {
        // كلمة/صلاحيات تغيّرت منذ الدخول (النسخة زادت).
        account = liveAccount(credentialsVersion = 4)
        preferences.saveCurrentUserJson(Gson().toJson(appUserSnapshot(3)))
        assertNull(repository().restoreSession())
        // جلسة المستخدم قُطعت، ودخول الخادم الخدمي محفوظ منفصلاً.
        assertTrue(preferences.getCurrentUserJson().isNullOrEmpty())
        assertEquals("synthetic-jwt", preferences.getAuthToken())
    }

    @Test
    fun downgradedPermissionsApplyFromLiveAccount() = runBlocking {
        // لقطة قبل عقد النسخة (0): تُفحص وتُبنى الصلاحيات من
        // الحساب الحي المخفّض لا من اللقطة القديمة الأوسع.
        account = liveAccount(credentialsVersion = 7, permissions = setOf("dashboard"))
        preferences.saveCurrentUserJson(Gson().toJson(appUserSnapshot(0)))
        val restored = repository().restoreSession()
        assertEquals(setOf("dashboard"), restored!!.permissions.toSet())
        assertEquals(7, restored.credentialsVersion)
        assertEquals(restored, sessions.currentUser.value)
    }

    @Test
    fun matchingAppUserSessionRestores() = runBlocking {
        account = liveAccount()
        preferences.saveCurrentUserJson(Gson().toJson(appUserSnapshot(3)))
        val restored = repository().restoreSession()
        assertEquals("sami", restored!!.username)
        assertFalse(restored.isAdmin)
    }

    @Test
    fun expiredSyncJwtDoesNotKillUserSession() = runBlocking {
        // توكن المزامنة الخدمي منفصل عن جلسة المستخدم: انتهاء exp
        // أو مسحه عند 401 مزامنة لا يفرض دخولاً جديداً (2026-12-18).
        fun b64(text: String) = android.util.Base64.encodeToString(
            text.toByteArray(Charsets.UTF_8),
            android.util.Base64.URL_SAFE or android.util.Base64.NO_PADDING or
                android.util.Base64.NO_WRAP
        )
        val expired = "${b64("""{"alg":"HS256"}""")}.${b64("""{"exp":1000000000}""")}.sig"
        preferences.saveAuthToken(expired)
        val user = AuthUser(username = "worker-user", userType = "employee")
        preferences.saveCurrentUserJson(Gson().toJson(user))
        assertEquals("worker-user", repository().restoreSession()!!.username)
    }

    @Test
    fun clearedSyncTokenStillRestoresSession() = runBlocking {
        // 401 مزامنة مسح التوكن وفشل الدخول الخدمي: الجلسة تبقى.
        preferences.clearAuthToken()
        val user = AuthUser(username = "admin", userType = "admin", permissions = listOf("all"))
        preferences.saveCurrentUserJson(Gson().toJson(user))
        assertEquals("admin", repository().restoreSession()!!.username)
        assertTrue(sessions.isSessionActive)
    }

    @Test
    fun successfulRestoreRenewsStampSliding() = runBlocking {
        val user = AuthUser(username = "admin", userType = "admin", permissions = listOf("all"))
        preferences.saveCurrentUserJson(Gson().toJson(user))
        val oldStamp = System.currentTimeMillis() - 29L * 24 * 60 * 60 * 1_000
        preferences.saveSessionIssuedAt(oldStamp)
        assertEquals("admin", repository().restoreSession()!!.username)
        // الختم تجدّد لليوم فلا تنتهي الجلسة غداً رغم قرب الشهر.
        assertTrue(preferences.getSessionIssuedAt() > oldStamp)
        assertFalse(
            AuthRepositoryImpl.isSessionExpired(
                preferences.getSessionIssuedAt(),
                System.currentTimeMillis() + 29L * 24 * 60 * 60 * 1_000
            )
        )
    }

    @Test
    fun localLoginPreservesServerToken() = runBlocking {
        // دخول محلي لا يكتب فوق JWT خادم قائم — الاحتفاظ بدخول
        // الخادم كما في 1.0.0.204. كلمة المدير المدمج hash فقط ولا
        // تظهر في الاختبارات، فيُمارَس المسار المحلي بحساب fixture
        // (نفس preserveServerTokenOrSaveLocal للدخولين المحليين).
        val result = repository().login("fixture-admin", "synthetic-password", rememberMe = true)
        assertTrue(result.isSuccess)
        assertEquals("synthetic-jwt", preferences.getAuthToken())
    }

    @Test
    fun jwtExpiryDetectionOnlyOnProvenExp() {
        fun b64(text: String) = android.util.Base64.encodeToString(
            text.toByteArray(Charsets.UTF_8),
            android.util.Base64.URL_SAFE or android.util.Base64.NO_PADDING or
                android.util.Base64.NO_WRAP
        )
        val now = 2_000_000_000L
        val expired = "${b64("{}")}.${b64("{\"exp\":1000000000}")}.sig"
        val valid = "${b64("{}")}.${b64("{\"exp\":3000000000}")}.sig"
        assertTrue(
            com.marina.marina.data.remote.CloudflareSyncService
                .isJwtExpired(expired, now)
        )
        assertFalse(
            com.marina.marina.data.remote.CloudflareSyncService
                .isJwtExpired(valid, now)
        )
        // توكن غير JWT لا دليل انتهاء عليه — يُحتفظ به كما في 204.
        assertFalse(
            com.marina.marina.data.remote.CloudflareSyncService
                .isJwtExpired("opaque-token", now)
        )
    }

    @Test
    fun logoutSessionIsNotResurrected() = runBlocking {
        val user = AuthUser(username = "admin", userType = "admin", permissions = listOf("all"))
        preferences.saveCurrentUserJson(Gson().toJson(user))
        repository().logout()
        assertNull(repository().restoreSession())
        assertNull(sessions.currentUser.value)
    }
}
