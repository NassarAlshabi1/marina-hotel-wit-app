package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.google.gson.Gson
import com.google.gson.JsonParser
import com.marina.marina.data.auth.PasswordHasher
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.AppUsersDao
import com.marina.marina.data.local.entity.AppUserEntity
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.model.AppUserAccount
import com.marina.marina.domain.model.AppUserException
import com.marina.marina.domain.model.AppUserGuards
import com.marina.marina.domain.model.AppUserTypes
import com.marina.marina.domain.model.PermissionCatalog
import com.marina.marina.domain.model.PermissionGrantGuard
import com.marina.marina.domain.repository.AppUsersRepository
import com.marina.marina.domain.repository.LocalAppUserAuth
import com.marina.marina.domain.util.HotelTimeEngine
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.withContext

/**
 * مستخدمو التطبيق والصلاحيات فوق `app_users` المتزامن أصلاً (لا جدول
 * جديد ولا ترحيل): كل كتابة ذرّية (Room transaction) مع outbox enqueue
 * بهوية UUID — op الإنشاء `insert` محلياً ويحوّله PushWireContract إلى
 * `create` على السلك كما بقية المستودعات.
 *
 * `credentials_version` يزيد عند تغيير كلمة المرور/النوع/الصلاحيات/
 * حالة التفعيل (نظير Dart السحابي الذي يزيده عند كل تحديث بيانات
 * دخول؛ هنا تغيير الاسم وحده لا يزيده فلا تُقطع جلسات بلا سبب).
 * كلمات المرور PBKDF2 بصيغة Dart تماماً ([PasswordHasher]).
 */
@Singleton
class AppUsersRepositoryImpl @Inject constructor(
    private val dao: AppUsersDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase? = null
) : AppUsersRepository {

    private val gson = Gson()

    override fun observeAccounts(): Flow<List<AppUserAccount>> =
        dao.getAll().map { rows ->
            rows.map { it.toAccount() }.sortedBy { it.username.lowercase() }
        }

    override suspend fun create(
        fullName: String,
        username: String,
        password: String,
        confirmPassword: String,
        userType: String,
        permissions: Set<String>
    ): AppUserAccount {
        val normalizedType = AppUserTypes.normalize(userType)
        val storedPermissions = storedPermissions(normalizedType, permissions)
        AppUserGuards.validatePassword(password, confirmPassword, required = true)
        // التشفير خارج المعاملة (100 ألف تكرار) حتى لا تُحجز قاعدة البيانات.
        val hashed = withContext(Dispatchers.Default) { PasswordHasher.hash(password) }
        return databaseTransaction {
            val existing = dao.getAllOnce().map { it.toAccount() }
            AppUserGuards.validateCreate(
                fullName, username, password, confirmPassword,
                normalizedType, storedPermissions, existing
            )
            val now = SyncEpochs.nowSeconds()
            val nowIso = HotelTimeEngine.formatIso(System.currentTimeMillis())
            val entity = AppUserEntity(
                username = AppUserGuards.normalizeUsername(username),
                password = hashed,
                fullName = fullName.trim(),
                userType = normalizedType,
                permissions = gson.toJson(storedPermissions.toList()),
                active = true,
                lastLogin = 0,
                credentialsVersion = 1,
                role = normalizedType,
                localUuid = UUID.randomUUID().toString(),
                createdAt = now,
                updatedAt = now,
                lastModified = now,
                createdAtIso = nowIso,
                updatedAtIso = nowIso,
                createdAtEpoch = now,
                lastModifiedEpoch = now,
                version = 1
            )
            dao.insert(entity)
            outboxRepository.enqueueObject(ENTITY, "insert", entity.localUuid, entity)
            entity.toAccount()
        }
    }

    override suspend fun update(
        localUuid: String,
        fullName: String,
        userType: String,
        permissions: Set<String>,
        newPassword: String,
        confirmPassword: String,
        currentUsername: String?
    ): AppUserAccount {
        val normalizedType = AppUserTypes.normalize(userType)
        val storedPermissions = storedPermissions(normalizedType, permissions)
        AppUserGuards.validatePassword(newPassword, confirmPassword, required = false)
        val hashed = if (newPassword.isEmpty()) null
            else withContext(Dispatchers.Default) { PasswordHasher.hash(newPassword) }
        return databaseTransaction {
            val rows = dao.getAllOnce()
            val current = findTarget(rows, localUuid)
            val accounts = rows.map { it.toAccount() }
            AppUserGuards.validateUpdate(
                current.toAccount(), fullName, normalizedType, storedPermissions,
                newPassword, confirmPassword, accounts, currentUsername
            )
            val credentialsChanged = hashed != null ||
                current.userType.trim().lowercase() != normalizedType ||
                parsePermissions(current.permissions) != storedPermissions
            val updated = current.stamped().copy(
                fullName = fullName.trim(),
                userType = normalizedType,
                role = normalizedType,
                permissions = gson.toJson(storedPermissions.toList()),
                password = hashed ?: current.password,
                credentialsVersion = current.credentialsVersion + if (credentialsChanged) 1 else 0
            )
            dao.update(updated)
            outboxRepository.enqueueObject(ENTITY, "update", updated.localUuid, updated, baseObject = current)
            updated.toAccount()
        }
    }

    override suspend fun updatePermissions(
        localUuid: String,
        permissions: Set<String>,
        currentUsername: String?
    ): AppUserAccount = databaseTransaction {
        val rows = dao.getAllOnce()
        val current = findTarget(rows, localUuid)
        PermissionGrantGuard.requireNoOrphans(permissions)
        val cleaned = PermissionCatalog.sanitize(permissions)
        AppUserGuards.validatePermissionsSave(
            current.toAccount(), cleaned, rows.map { it.toAccount() }, currentUsername
        )
        if (parsePermissions(current.permissions) == cleaned) {
            return@databaseTransaction current.toAccount()
        }
        val updated = current.stamped().copy(
            permissions = gson.toJson(cleaned.toList()),
            credentialsVersion = current.credentialsVersion + 1
        )
        dao.update(updated)
        outboxRepository.enqueueObject(ENTITY, "update", updated.localUuid, updated, baseObject = current)
        updated.toAccount()
    }

    override suspend fun setActive(
        localUuid: String,
        active: Boolean,
        currentUsername: String?
    ): AppUserAccount = databaseTransaction {
        val rows = dao.getAllOnce()
        val current = findTarget(rows, localUuid)
        AppUserGuards.validateSetActive(
            current.toAccount(), active, rows.map { it.toAccount() }, currentUsername
        )
        if (current.active == active) return@databaseTransaction current.toAccount()
        val updated = current.stamped().copy(
            active = active,
            credentialsVersion = current.credentialsVersion + 1
        )
        dao.update(updated)
        outboxRepository.enqueueObject(ENTITY, "update", updated.localUuid, updated, baseObject = current)
        updated.toAccount()
    }

    override suspend fun delete(localUuid: String, currentUsername: String?) {
        databaseTransaction {
            val rows = dao.getAllOnce()
            val current = findTarget(rows, localUuid)
            AppUserGuards.validateDelete(
                current.toAccount(), rows.map { it.toAccount() }, currentUsername
            )
            val now = SyncEpochs.nowSeconds()
            val deleted = current.stamped(now).copy(
                active = false,
                deletedAt = now,
                deletedAtIso = HotelTimeEngine.formatIso(System.currentTimeMillis()),
                credentialsVersion = current.credentialsVersion + 1
            )
            dao.update(deleted)
            outboxRepository.enqueueObject(ENTITY, "delete", deleted.localUuid, deleted)
        }
    }

    override suspend fun authenticate(username: String, password: String): LocalAppUserAuth {
        val normalized = username.trim()
        if (normalized.isEmpty() || password.isEmpty()) return LocalAppUserAuth.NotFound
        val rows = dao.getAllOnce()
        // مطابقة الاسم بلا حساسية حالة (كما الإنشاء) مع تفضيل التطابق الحرفي
        // عند وجود مكررات قديمة تختلف بحالة الحرف فقط.
        val current = rows.firstOrNull { it.username == normalized }
            ?: rows.firstOrNull { it.username.equals(normalized, ignoreCase = true) }
            ?: return LocalAppUserAuth.NotFound
        val verified = withContext(Dispatchers.Default) {
            PasswordHasher.verify(password, current.password)
        }
        if (!verified) return LocalAppUserAuth.InvalidPassword
        if (!current.active) return LocalAppUserAuth.Disabled

        // نجاح: ترحيل نص صريح legacy إلى PBKDF2 (Dart) + last_login،
        // بلا زيادة credentials_version (كلمة المرور نفسها لم تتغير).
        val migratedHash = if (PasswordHasher.isHashed(current.password)) null
            else withContext(Dispatchers.Default) { PasswordHasher.hash(password) }
        val now = SyncEpochs.nowSeconds()
        val updated = databaseTransaction {
            // إعادة قراءة داخل المعاملة: قد يكون الحساب عُطّل/حُذف أثناء التحقق.
            val fresh = dao.getByLocalUuid(current.localUuid)
            if (fresh == null || fresh.deletedAt != null || !fresh.active) {
                return@databaseTransaction null
            }
            val stamped = fresh.stamped(now).copy(
                password = migratedHash ?: fresh.password,
                lastLogin = now
            )
            dao.update(stamped)
            outboxRepository.enqueueObject(ENTITY, "update", stamped.localUuid, stamped, baseObject = fresh)
            stamped
        } ?: return LocalAppUserAuth.Disabled
        return LocalAppUserAuth.Success(updated.toAccount())
    }


    override suspend fun accountByUuid(localUuid: String): AppUserAccount? {
        if (localUuid.isBlank()) return null
        val row = dao.getByLocalUuid(localUuid) ?: return null
        // deleted_at=0 إرثي ليس tombstone (نفس تطبيع المستوعب).
        if ((row.deletedAt ?: 0L) > 0L) return null
        return row.toAccount()
    }

    /** الهدف بالـUUID حصراً؛ صف قديم بلا UUID لا يُطابَق بصف آخر فارغ الهوية. */
    private fun findTarget(rows: List<AppUserEntity>, localUuid: String): AppUserEntity {
        if (localUuid.isBlank()) {
            throw AppUserException("هذا الحساب بلا هوية مزامنة بعد — زامِن أولاً ثم أعد المحاولة")
        }
        return rows.firstOrNull { it.localUuid == localUuid }
            ?: throw AppUserException("المستخدم غير موجود")
    }

    /**
     * صلاحيات التخزين: المدير مفاتيح الوحدات كلها (Dart)، وغيره
     * المُنقّاة بلا `all` حتى لا يتناقض النوع مع الصلاحيات (المصفوفة
     * لا تعرض `all` أصلاً؛ الترقية لمدير تكون بالنوع).
     */
    private fun storedPermissions(userType: String, permissions: Set<String>): Set<String> {
        // مفتاح يتيم محذوف من الكتالوج يفشل صراحة قبل الحفظ/النشر،
        // لا يُسقط صامتًا في sanitize فيبقى أثره مجهولًا.
        PermissionGrantGuard.requireNoOrphans(permissions)
        return if (userType == AppUserTypes.ADMIN) PermissionCatalog.moduleKeys.toSet()
        else PermissionCatalog.sanitize(permissions) - "all"
    }

    /** ختم مزامنة موحّد: طوابع بالثواني + version+1 (عقد بقية المستودعات). */
    private fun AppUserEntity.stamped(now: Long = SyncEpochs.nowSeconds()): AppUserEntity = copy(
        updatedAt = now,
        lastModified = now,
        lastModifiedEpoch = now,
        updatedAtIso = HotelTimeEngine.formatIso(System.currentTimeMillis()),
        version = version + 1
    )

    private fun AppUserEntity.toAccount(): AppUserAccount = AppUserAccount(
        localUuid = localUuid,
        username = username,
        fullName = fullName,
        userType = userType,
        permissions = parsePermissions(permissions),
        active = active,
        lastLogin = lastLogin?.takeIf { it > 0 },
        credentialsVersion = credentialsVersion
    )

    /** تحليل JSON الصلاحيات بتسامح: قائمة JSON (Dart) أو مفصولة بفواصل قديمة. */
    internal fun parsePermissions(raw: String?): Set<String> {
        val text = raw?.trim().orEmpty()
        if (text.isEmpty()) return emptySet()
        val parsed = try {
            if (text.startsWith("[")) {
                JsonParser.parseString(text).asJsonArray
                    .mapNotNull { runCatching { it.asString }.getOrNull() }
            } else {
                text.split(',').map { it.trim() }.filter { it.isNotEmpty() }
            }
        } catch (_: Exception) {
            emptyList()
        }
        return PermissionCatalog.sanitize(parsed)
    }

    private suspend fun <T> databaseTransaction(block: suspend () -> T): T {
        val database = db ?: return block()
        return database.withTransaction { block() }
    }

    companion object {
        const val ENTITY = "app_users"
    }
}
