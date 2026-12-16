package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.auth.AuthRepositoryImpl
import com.marina.marina.data.auth.LocalSessionToken
import com.marina.marina.data.auth.PasswordHasher
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.AppUserEntity
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.di.DatabaseModule
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.AppUserException
import com.marina.marina.domain.repository.LocalAppUserAuth
import com.marina.marina.domain.session.UserSessionManager
import dagger.Lazy
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * قسم المستخدمين والصلاحيات فوق app_users: إنشاء/تعديل/حذف ناعم/
 * تعطيل/مصفوفة حية ذرّياً مع outbox بالـUUID، credentials_version،
 * ودخول محلي بلا شبكة (PBKDF2 + ترحيل legacy + رفض المعطّل).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AppUsersRepositoryTest {

    private lateinit var context: Context
    private lateinit var db: AppDatabase
    private lateinit var repo: AppUsersRepositoryImpl

    @Before
    fun openInMemoryDatabase() {
        context = ApplicationProvider.getApplicationContext()
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        repo = AppUsersRepositoryImpl(db.appUsersDao(), outboxRepository(), db)
    }

    @After
    fun closeDatabase() = db.close()

    /** بناء OutboxRepository بلا شبكة — نفس نمط RepositorySyncGapsTest. */
    private fun outboxRepository(): OutboxRepository {
        val syncPreferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        val workerApi = java.lang.reflect.Proxy.newProxyInstance(
            CloudflareWorkerApi::class.java.classLoader,
            arrayOf(CloudflareWorkerApi::class.java)
        ) { _, method, _ ->
            throw AssertionError("Unexpected network call in app users test: ${method.name}")
        } as CloudflareWorkerApi
        val syncService = CloudflareSyncService(
            api = workerApi,
            config = CloudflareConfig(context),
            preferences = syncPreferences
        )
        return OutboxRepository(
            outboxDao = db.outboxDao(),
            syncService = syncService,
            preferences = syncPreferences,
            syncIngestorRegistry = SyncIngestorRegistry(
                db = db, roomsDao = db.roomsDao(), bookingsDao = db.bookingsDao(),
                paymentsDao = db.paymentsDao(), expensesDao = db.expensesDao(),
                employeesDao = db.employeesDao(), debtsDao = db.debtsDao(),
                bookingNotesDao = db.bookingNotesDao(), bookingNightsDao = db.bookingNightsDao(),
                bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
                guestInfosDao = db.guestInfosDao(), shiftNotesDao = db.shiftNotesDao(),
                salaryCyclesDao = db.salaryCyclesDao(), salaryPaymentsDao = db.salaryPaymentsDao(),
                salaryWithdrawalsDao = db.salaryWithdrawalsDao(),
                salaryCarryOverLogsDao = db.salaryCarryOverLogsDao(),
                appUsersDao = db.appUsersDao(), devicesDao = db.devicesDao(),
                cashTransactionsDao = db.cashTransactionsDao(), auditLogsDao = db.auditLogsDao(),
                paymentVoidsDao = db.paymentVoidsDao(), priceAdjustmentsDao = db.priceAdjustmentsDao(),
                inventoryDao = db.inventoryDao(), blacklistEntriesDao = db.blacklistEntriesDao(),
                hotelDayLedgerDao = db.hotelDayLedgerDao(),
                outboxDao = db.outboxDao(), syncConflictsDao = db.syncConflictsDao()
            ),
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    private suspend fun pending(): List<OutboxEntity> =
        db.outboxDao().getPendingPrimary().first().filter { it.entity == "app_users" }

    private suspend fun createSami() = repo.create(
        fullName = "سامي الموظف", username = "sami",
        password = "1234", confirmPassword = "1234",
        userType = "employee", permissions = setOf("dashboard", "rooms.view")
    )

    @Test
    fun createStoresHashedPasswordAndEnqueuesInsertByUuid() = runBlocking {
        val account = createSami()
        assertTrue(account.localUuid.isNotBlank())
        assertEquals(1, account.credentialsVersion)
        assertTrue(account.active)

        val row = requireNotNull(db.appUsersDao().getByLocalUuid(account.localUuid))
        assertTrue(PasswordHasher.isHashed(row.password))
        assertTrue(PasswordHasher.verify("1234", row.password))
        assertEquals("employee", row.role)
        assertEquals(setOf("dashboard", "rooms.view"), repo.parsePermissions(row.permissions))

        val rows = pending()
        assertEquals(listOf("insert"), rows.map { it.op })
        assertEquals(account.localUuid, rows.single().localUuid)
        assertTrue(rows.single().payload.contains("\"username\":\"sami\""))
        assertTrue(rows.single().payload.contains("\"credentials_version\":1"))
        // الهوية UUID حصراً: id الرقمي لا يسافر في الحمولة.
        assertFalse(rows.single().payload.contains("\"id\":"))
    }

    @Test
    fun createRejectsReservedAndDuplicateCaseInsensitively() = runBlocking {
        createSami()
        listOf("admin", "Admin", "SAMI", " sami ").forEach { name ->
            try {
                repo.create("x", name, "1234", "1234", "employee", setOf("dashboard"))
                fail("كان يجب رفض $name")
            } catch (expected: AppUserException) {
                // متوقع
            }
        }
        assertEquals(1, repo.observeAccounts().first().size)
    }

    @Test
    fun updatePasswordAndPermissionsBumpCredentialsVersion() = runBlocking {
        val account = createSami()
        // تغيير الاسم وحده لا يزيد النسخة (لا قطع جلسات بلا سبب).
        val renamed = repo.update(
            account.localUuid, "سامي الجديد", "employee",
            setOf("dashboard", "rooms.view"), "", "", "admin"
        )
        assertEquals(1, renamed.credentialsVersion)

        val passwordChanged = repo.update(
            account.localUuid, "سامي الجديد", "employee",
            setOf("dashboard", "rooms.view"), "5678", "5678", "admin"
        )
        assertEquals(2, passwordChanged.credentialsVersion)
        val row = requireNotNull(db.appUsersDao().getByLocalUuid(account.localUuid))
        assertTrue(PasswordHasher.verify("5678", row.password))
        assertFalse(PasswordHasher.verify("1234", row.password))

        // مصفوفة حية + إزالة الكل لغير المدير.
        val permsChanged = repo.updatePermissions(
            account.localUuid, setOf("dashboard", "payments"), "admin"
        )
        assertEquals(3, permsChanged.credentialsVersion)
        val cleared = repo.updatePermissions(account.localUuid, emptySet(), "admin")
        assertEquals(4, cleared.credentialsVersion)
        assertTrue(cleared.permissions.isEmpty())
        // حفظ بلا تغيير لا يزيد النسخة ولا يضيف outbox.
        val pendingBefore = pending().size
        val unchanged = repo.updatePermissions(account.localUuid, emptySet(), "admin")
        assertEquals(4, unchanged.credentialsVersion)
        assertEquals(pendingBefore, pending().size)
    }

    @Test
    fun adminTypeStoresAllModuleKeysAndCannotBeEmptied() = runBlocking {
        val boss = repo.create(
            "المدير", "boss", "1234", "1234", "admin", emptySet()
        )
        assertEquals(13, boss.permissions.size)
        assertTrue(boss.isAdminAccount)
        try {
            repo.updatePermissions(boss.localUuid, emptySet(), "admin")
            fail("إفراغ صلاحيات مدير يجب أن يُمنع")
        } catch (expected: AppUserException) {
            // متوقع
        }
        // آخر مدير نشط لا يُحذف ولا يُعطّل ولا يُخفّض.
        try {
            repo.delete(boss.localUuid, "admin"); fail("حذف آخر مدير")
        } catch (expected: AppUserException) { /* متوقع */ }
        try {
            repo.setActive(boss.localUuid, false, "admin"); fail("تعطيل آخر مدير")
        } catch (expected: AppUserException) { /* متوقع */ }
        try {
            repo.update(boss.localUuid, "المدير", "employee", setOf("dashboard"), "", "", "admin")
            fail("تخفيض آخر مدير")
        } catch (expected: AppUserException) { /* متوقع */ }
    }

    @Test
    fun deactivateBlocksLocalLoginAndReactivateRestores() = runBlocking {
        val account = createSami()
        val deactivated = repo.setActive(account.localUuid, false, "admin")
        assertFalse(deactivated.active)
        assertEquals(2, deactivated.credentialsVersion)
        assertEquals(LocalAppUserAuth.Disabled, repo.authenticate("sami", "1234"))
        // كلمة خاطئة على حساب معطّل = InvalidPassword (يسقط لمسار Worker).
        assertEquals(LocalAppUserAuth.InvalidPassword, repo.authenticate("sami", "9999"))

        repo.setActive(account.localUuid, true, "admin")
        val success = repo.authenticate("SAMI", "1234")
        assertTrue(success is LocalAppUserAuth.Success)
        val loggedIn = (success as LocalAppUserAuth.Success).account
        assertNotNull(loggedIn.lastLogin)
        assertEquals(setOf("dashboard", "rooms.view"), loggedIn.permissions)
    }

    @Test
    fun authenticateUnknownAndWrongPassword() = runBlocking {
        createSami()
        assertEquals(LocalAppUserAuth.NotFound, repo.authenticate("nobody", "1234"))
        assertEquals(LocalAppUserAuth.InvalidPassword, repo.authenticate("sami", "0000"))
    }

    @Test
    fun legacyPlaintextPasswordMigratesOnLogin() = runBlocking {
        val now = System.currentTimeMillis() / 1000
        db.appUsersDao().insert(
            AppUserEntity(
                username = "legacy", password = "old-pass", fullName = "قديم",
                userType = "supervisor", permissions = "[\"dashboard\",\"rooms\"]",
                active = true, credentialsVersion = 3, role = "supervisor",
                localUuid = "uuid-legacy", createdAt = now, updatedAt = now,
                lastModified = now, createdAtEpoch = now, lastModifiedEpoch = now
            )
        )
        val success = repo.authenticate("legacy", "old-pass")
        assertTrue(success is LocalAppUserAuth.Success)
        val row = requireNotNull(db.appUsersDao().getByLocalUuid("uuid-legacy"))
        assertTrue(PasswordHasher.isHashed(row.password))
        assertTrue(PasswordHasher.verify("old-pass", row.password))
        // الترحيل لا يزيد credentials_version (الكلمة نفسها).
        assertEquals(3, row.credentialsVersion)
        assertNotNull(row.lastLogin)
        assertTrue(pending().any { it.localUuid == "uuid-legacy" && it.op == "update" })
    }

    @Test
    fun deleteIsSoftAndCurrentAccountProtected() = runBlocking {
        val account = createSami()
        try {
            repo.delete(account.localUuid, "sami")
            fail("حذف الحساب الحالي يجب أن يُمنع")
        } catch (expected: AppUserException) { /* متوقع */ }

        repo.delete(account.localUuid, "admin")
        assertTrue(repo.observeAccounts().first().isEmpty())
        val row = requireNotNull(db.appUsersDao().getByLocalUuid(account.localUuid))
        assertNotNull(row.deletedAt)
        assertFalse(row.active)
        assertEquals(LocalAppUserAuth.NotFound, repo.authenticate("sami", "1234"))
        // إنشاء+حذف قبل أي إرسال يندمجان في صف delete واحد (#17).
        assertEquals(listOf("delete"), pending().map { it.op })
        assertNull(db.appUsersDao().getByUsername("sami"))
    }

    @Test
    fun localLoginThroughAuthRepositoryWorksOfflineWithRealPermissions() = runBlocking {
        createSami()
        val preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        val sessions = UserSessionManager()
        val auth = AuthRepositoryImpl(
            Lazy { error("Local app-user login must not construct the remote graph") },
            preferences,
            sessions,
            Lazy { repo }
        )
        val user = auth.login("sami", "1234", rememberMe = true).getOrThrow()
        assertEquals("sami", user.username)
        assertEquals("سامي الموظف", user.fullName)
        assertEquals("employee", user.userType)
        assertEquals(setOf("dashboard", "rooms.view"), user.permissions.toSet())
        assertFalse(user.isAdmin)
        assertTrue(user.canPerform("rooms", "view"))
        assertEquals(user, sessions.currentUser.value)
        assertTrue(LocalSessionToken.isAppUserToken(preferences.getAuthToken()))
        // استعادة الجلسة تعمل بالتوكن المحلي بلا شبكة.
        assertEquals(user, auth.restoreSession())
        sessions.endSession()
    }

    @Test
    fun disabledLocalAccountLoginIsRefusedWithoutWorkerFallback() = runBlocking {
        val account = createSami()
        repo.setActive(account.localUuid, false, "admin")
        val preferences = SyncPreferences(EncryptedSharedPreferencesManager(context))
        val sessions = UserSessionManager()
        val auth = AuthRepositoryImpl(
            Lazy { error("Disabled local account must not fall through to Worker") },
            preferences,
            sessions,
            Lazy { repo }
        )
        val result = auth.login("sami", "1234", rememberMe = true)
        assertTrue(result.isFailure)
        assertTrue(result.exceptionOrNull()?.message?.contains("معطّل") == true)
        assertNull(sessions.currentUser.value)
    }
}
