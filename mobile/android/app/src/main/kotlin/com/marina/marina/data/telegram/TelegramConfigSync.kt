package com.marina.marina.data.telegram

import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.WorkerTelegramConfigRequest
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** نتيجة بوابة الخادم بلا أي نص خطأ خام قد يحمل قيمة حساسة. */
sealed interface TelegramConfigGatewayResult {
    class Configured(val credentials: TelegramCredentials) :
        TelegramConfigGatewayResult {
        override fun toString(): String =
            "TelegramConfigGatewayResult.Configured(redacted)"
    }

    data object Absent : TelegramConfigGatewayResult
    data object Unavailable : TelegramConfigGatewayResult
    data object Failure : TelegramConfigGatewayResult
}

/** مسار محمي مستقل: لا outbox ولا pull عام ولا سجلات قيم. */
interface TelegramConfigGateway {
    suspend fun fetch(): TelegramConfigGatewayResult
    suspend fun upload(
        credentials: TelegramCredentials
    ): TelegramConfigGatewayResult

    /** DELETE الخادمي؛ Absent = تأكيد `{configured:false}`. */
    suspend fun delete(): TelegramConfigGatewayResult
}

enum class TelegramConfigFetchOutcome {
    CONFIGURED_FROM_SERVER,
    SERVER_ABSENT,
    ALREADY_FETCHED,
    LOCAL_PRESENT,
    PENDING_UPLOAD_UPLOADED,
    /** حذف معلّق بلا جلسة مدير: لا جلب يُحيي ولا حذف بيد موظف. */
    PENDING_DELETE,
    UNAVAILABLE,
    RETRYABLE_FAILURE
}

enum class TelegramConfigUploadOutcome {
    UPLOADED,
    UNAVAILABLE,
    RETRYABLE_FAILURE,
    NOT_MANAGER,
    NOT_CONFIGURED,
    PENDING_DELETE
}

enum class TelegramConfigDeleteOutcome {
    /** مُسح محليًا وأكّد الخادم الحذف. */
    DELETED,

    /** مُسح محليًا فورًا وبقي الحذف الخادمي معلّقًا لإعادة لاحقة. */
    PENDING_DELETE,
    NOT_MANAGER,

    /** تعذر المسح المحلي المتين؛ لم يُرسل DELETE فوق إعداد باقٍ. */
    LOCAL_CLEAR_FAILED
}

/**
 * جلب إعداد Telegram مرة واحدة لكل تثبيت/حساب لجميع المستخدمين
 * المصادقين، وحفظه مشفرًا محليًا ليعمل تلقائيًا. الرفع والحذف
 * admin/manager فقط مطابقة لعقد Worker (`PUT`/`DELETE
 * /api/telegram-config` — staff ‏403 خادميًا)، أما الجلب فلا
 * يُقيَّد بالدور؛ [canManageConfig] هو بوابة الدور المحلية.
 *
 * حذف المدير يمسح محليًا فورًا ويعلّق الحذف الخادمي ذرّيًا قبل
 * إرسال DELETE؛ فشل الشبكة/503 يبقي التعليق لإعادة في جلسة
 * مدير لاحقة، وما دام معلّقًا لا GET إطلاقًا — لأي دور — فلا
 * يُحيا الإعداد محليًا ولا يُعاد جلبه، والموظف لا يحذف ولا
 * يُكمل حذفًا معلّقًا. فشل الجلب/503 لا يعلّم الإتمام ولا يمنع
 * العمل أوفلاين. لا تُسجَّل أي قيمة ولا يمر الإعداد بـoutbox
 * أو pull العام.
 */
@Singleton
class TelegramConfigSyncCoordinator internal constructor(
    private val store: TelegramConfigLocalStore,
    private val gateway: TelegramConfigGateway
) {
    @Inject
    constructor(
        store: TelegramSettingsStore,
        gateway: WorkerTelegramConfigGateway
    ) : this(store as TelegramConfigLocalStore, gateway)

    private val mutex = Mutex()

    suspend fun ensureFetchedOnce(
        accountId: String,
        canManageConfig: Boolean
    ): TelegramConfigFetchOutcome {
        if (accountId.isBlank()) {
            return TelegramConfigFetchOutcome.RETRYABLE_FAILURE
        }
        return mutex.withLock {
            ensureFetchedOnceLocked(accountId, canManageConfig)
        }
    }

    private suspend fun ensureFetchedOnceLocked(
        accountId: String,
        canManageConfig: Boolean
    ): TelegramConfigFetchOutcome {
        if (store.hasPendingDelete()) {
            // قصد حذف مدير لم يؤكده الخادم بعد: أي GET هنا قد
            // يُحيي الإعداد محليًا، وأي DELETE بيد موظف ممنوع.
            if (!canManageConfig) {
                return TelegramConfigFetchOutcome.PENDING_DELETE
            }
            return when (deletePendingLocked(accountId)) {
                DeleteAttempt.DELETED ->
                    TelegramConfigFetchOutcome.SERVER_ABSENT
                DeleteAttempt.UNAVAILABLE ->
                    TelegramConfigFetchOutcome.UNAVAILABLE
                DeleteAttempt.FAILURE,
                DeleteAttempt.LOCAL_CLEAR_FAILED ->
                    TelegramConfigFetchOutcome.RETRYABLE_FAILURE
            }
        }
        if (store.isConfigured()) {
            if (store.hasPendingUpload() && canManageConfig) {
                return when (uploadPendingLocked(accountId, canManageConfig)) {
                    TelegramConfigUploadOutcome.UPLOADED ->
                        TelegramConfigFetchOutcome.PENDING_UPLOAD_UPLOADED
                    TelegramConfigUploadOutcome.UNAVAILABLE ->
                        TelegramConfigFetchOutcome.UNAVAILABLE
                    else -> TelegramConfigFetchOutcome.RETRYABLE_FAILURE
                }
            }
            // إعداد محلي قائم (مجلوب سابقًا أو أدخله المدير) لا يُطمس
            // بجلب جديد؛ تعليم الحساب الحالي يغلق مرة-واحدة له.
            // الموظف لا يرفع معلّقًا أبدًا، لكنه يستعمل المحلي كما هو.
            if (!store.hasFetchedConfig(accountId) &&
                !store.markConfigFetched(accountId, serverAbsent = false)
            ) {
                return TelegramConfigFetchOutcome.RETRYABLE_FAILURE
            }
            return TelegramConfigFetchOutcome.LOCAL_PRESENT
        }

        if (store.hasFetchedConfig(accountId)) {
            return if (store.isServerConfigAbsent(accountId)) {
                TelegramConfigFetchOutcome.SERVER_ABSENT
            } else {
                TelegramConfigFetchOutcome.ALREADY_FETCHED
            }
        }

        return when (val result = gateway.fetch()) {
            is TelegramConfigGatewayResult.Configured -> {
                if (store.hasPendingDelete()) {
                    // دفاع أخير: رد GET لا يُحيي إعدادًا قيد الحذف.
                    TelegramConfigFetchOutcome.PENDING_DELETE
                } else if (store.isConfigured()) {
                    // إدخال مدير أثناء GET أحدث من رد الخادم: لا طمس.
                    if (!store.hasFetchedConfig(accountId)) {
                        store.markConfigFetched(accountId, serverAbsent = false)
                    }
                    TelegramConfigFetchOutcome.LOCAL_PRESENT
                } else {
                    when (store.saveFromServer(result.credentials, accountId)) {
                        TelegramSaveResult.SAVED ->
                            TelegramConfigFetchOutcome.CONFIGURED_FROM_SERVER
                        // تعذر Keystore/قيمة غير صالحة: لا تعليم إتمام.
                        else -> TelegramConfigFetchOutcome.RETRYABLE_FAILURE
                    }
                }
            }
            TelegramConfigGatewayResult.Absent -> {
                if (store.hasPendingDelete()) {
                    TelegramConfigFetchOutcome.PENDING_DELETE
                } else if (store.isConfigured()) {
                    if (!store.hasFetchedConfig(accountId)) {
                        store.markConfigFetched(accountId, serverAbsent = false)
                    }
                    TelegramConfigFetchOutcome.LOCAL_PRESENT
                } else if (store.markConfigFetched(accountId, serverAbsent = true)) {
                    TelegramConfigFetchOutcome.SERVER_ABSENT
                } else {
                    TelegramConfigFetchOutcome.RETRYABLE_FAILURE
                }
            }
            TelegramConfigGatewayResult.Unavailable ->
                TelegramConfigFetchOutcome.UNAVAILABLE
            TelegramConfigGatewayResult.Failure ->
                TelegramConfigFetchOutcome.RETRYABLE_FAILURE
        }
    }

    /** حفظ محلي فوري للمدير فقط؛ الرفع خطوة شبكية منفصلة قابلة لإعادة المحاولة. */
    fun saveLocalAsManager(
        accountId: String,
        canManageConfig: Boolean,
        botToken: String,
        chatId: String
    ): TelegramSaveResult? {
        if (!canManageConfig) return null
        return store.saveLocal(botToken, chatId, accountId)
    }

    suspend fun uploadPendingAsManager(
        accountId: String,
        canManageConfig: Boolean
    ): TelegramConfigUploadOutcome {
        if (!canManageConfig) return TelegramConfigUploadOutcome.NOT_MANAGER
        return mutex.withLock { uploadPendingLocked(accountId, canManageConfig) }
    }

    private suspend fun uploadPendingLocked(
        accountId: String,
        canManageConfig: Boolean
    ): TelegramConfigUploadOutcome {
        if (!canManageConfig) return TelegramConfigUploadOutcome.NOT_MANAGER
        // قصد الحذف المعلّق يسبق أي رفع: PUT هنا يُحيي خادميًا
        // إعدادًا حذفه المدير. حفظ جديد وحده يلغي التعليق.
        if (store.hasPendingDelete()) {
            return TelegramConfigUploadOutcome.PENDING_DELETE
        }
        val credentials = store.credentials()
            ?: return TelegramConfigUploadOutcome.NOT_CONFIGURED
        return when (gateway.upload(credentials)) {
            is TelegramConfigGatewayResult.Configured -> {
                // إن تغيّر الإدخال أثناء PUT يبقى علم المعلّق للأحدث؛
                // الرفع نفسه نجح فلا يُعامل كفشل شبكة.
                store.markUploadCompleted(accountId, credentials)
                TelegramConfigUploadOutcome.UPLOADED
            }
            TelegramConfigGatewayResult.Unavailable ->
                TelegramConfigUploadOutcome.UNAVAILABLE
            TelegramConfigGatewayResult.Absent,
            TelegramConfigGatewayResult.Failure ->
                TelegramConfigUploadOutcome.RETRYABLE_FAILURE
        }
    }

    /**
     * حذف المدير (admin/manager فقط): مسح محلي فوري وتعليق
     * خادمي ذرّي أولًا — [onLocalCleared] يُستدعى عندها مباشرة
     * لتحديث الواجهة قبل الشبكة — ثم DELETE. فشل الشبكة/503
     * يبقي التعليق لإعادة لاحقة دون إحياء محلي؛ الموظف يُرفض
     * قبل أي مسح أو طلب.
     */
    suspend fun deleteAsManager(
        accountId: String,
        canManageConfig: Boolean,
        onLocalCleared: () -> Unit = {}
    ): TelegramConfigDeleteOutcome {
        if (!canManageConfig) {
            return TelegramConfigDeleteOutcome.NOT_MANAGER
        }
        return mutex.withLock {
            when (deletePendingLocked(accountId, onLocalCleared)) {
                DeleteAttempt.DELETED ->
                    TelegramConfigDeleteOutcome.DELETED
                DeleteAttempt.UNAVAILABLE,
                DeleteAttempt.FAILURE ->
                    TelegramConfigDeleteOutcome.PENDING_DELETE
                DeleteAttempt.LOCAL_CLEAR_FAILED ->
                    TelegramConfigDeleteOutcome.LOCAL_CLEAR_FAILED
            }
        }
    }

    private enum class DeleteAttempt {
        DELETED,
        UNAVAILABLE,
        FAILURE,
        LOCAL_CLEAR_FAILED
    }

    /**
     * محاولة حذف واحدة تحت [mutex] (مُسلسلة مع الجلب/الرفع فلا
     * يسبق DELETE رفعًا ولا يلحق جلبٌ يُحيي). المسح المحلي
     * والتعليق يسبقان الشبكة دائمًا، حتى عند إعادة محاولة
     * معلّق سابق.
     */
    private suspend fun deletePendingLocked(
        accountId: String,
        onLocalCleared: () -> Unit = {}
    ): DeleteAttempt {
        if (!store.clearForPendingDelete(accountId)) {
            return DeleteAttempt.LOCAL_CLEAR_FAILED
        }
        onLocalCleared()
        return when (gateway.delete()) {
            TelegramConfigGatewayResult.Absent ->
                if (store.markDeleteCompleted(accountId)) {
                    DeleteAttempt.DELETED
                } else if (store.isConfigured()) {
                    // حفظ مدير أحدث أثناء DELETE: الخادم حُذف
                    // والجديد معلّق الرفع — لا تعليق حذف فوقه.
                    DeleteAttempt.DELETED
                } else {
                    // تعذر إنهاء التعليق محليًا: إعادة DELETE
                    // لاحقة آمنة (حذف غائب يرد configured=false).
                    DeleteAttempt.FAILURE
                }
            TelegramConfigGatewayResult.Unavailable ->
                DeleteAttempt.UNAVAILABLE
            is TelegramConfigGatewayResult.Configured,
            TelegramConfigGatewayResult.Failure ->
                DeleteAttempt.FAILURE
        }
    }
}

/**
 * بوابة Worker عبر العميل المصادق القائم نفسه (JWT + تبديل النطاق).
 * لا يُقرأ جسم الخطأ ولا يُسجَّل؛ 503 و404 (Worker أقدم بلا المسار)
 * «غير متاح» بلا كسر، وبقية الأخطاء فشل قابل لإعادة المحاولة.
 */
@Singleton
class WorkerTelegramConfigGateway internal constructor(
    private val api: CloudflareWorkerApi,
    private val ensureLoggedIn: suspend () -> Boolean
) : TelegramConfigGateway {

    @Inject
    constructor(
        api: CloudflareWorkerApi,
        syncService: CloudflareSyncService
    ) : this(api, syncService::ensureLoggedIn)

    override suspend fun fetch(): TelegramConfigGatewayResult =
        withContext(Dispatchers.IO) {
            try {
                ensureLoggedInBestEffort()
                val response = api.telegramConfig().execute()
                val body = response.body()
                when {
                    response.isSuccessful && body?.configured == true -> {
                        val token = body.botToken
                        val chatId = body.chatId
                        if (token != null && chatId != null &&
                            TelegramCredentialValidator.isValidToken(token) &&
                            TelegramCredentialValidator.isValidChatId(chatId)
                        ) {
                            TelegramConfigGatewayResult.Configured(
                                TelegramCredentials(
                                    TelegramCredentialValidator.normalizeToken(token),
                                    TelegramCredentialValidator.normalizeChatId(chatId)
                                )
                            )
                        } else {
                            TelegramConfigGatewayResult.Failure
                        }
                    }
                    response.isSuccessful && body?.configured == false ->
                        TelegramConfigGatewayResult.Absent
                    response.code() == 503 || response.code() == 404 ->
                        TelegramConfigGatewayResult.Unavailable
                    else -> TelegramConfigGatewayResult.Failure
                }.also {
                    // جسم الخطأ لا يُقرأ أبدًا في هذا المسار الحساس.
                    response.errorBody()?.close()
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                TelegramConfigGatewayResult.Failure
            }
        }

    override suspend fun upload(
        credentials: TelegramCredentials
    ): TelegramConfigGatewayResult = withContext(Dispatchers.IO) {
        try {
            ensureLoggedInBestEffort()
            val response = api.putTelegramConfig(
                WorkerTelegramConfigRequest(
                    botToken = credentials.botToken,
                    chatId = credentials.chatId
                )
            ).execute()
            val body = response.body()
            when {
                response.isSuccessful && body?.configured != false ->
                    TelegramConfigGatewayResult.Configured(credentials)
                response.code() == 503 || response.code() == 404 ->
                    TelegramConfigGatewayResult.Unavailable
                else -> TelegramConfigGatewayResult.Failure
            }.also {
                response.errorBody()?.close()
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            TelegramConfigGatewayResult.Failure
        }
    }

    override suspend fun delete(): TelegramConfigGatewayResult =
        withContext(Dispatchers.IO) {
            try {
                ensureLoggedInBestEffort()
                val response = api.deleteTelegramConfig().execute()
                val body = response.body()
                when {
                    // عقد DELETE: ‏200 `{configured:false}`.
                    response.isSuccessful && body?.configured == false ->
                        TelegramConfigGatewayResult.Absent
                    response.code() == 503 || response.code() == 404 ->
                        TelegramConfigGatewayResult.Unavailable
                    // 403 (دور غير admin/manager خادميًا) وغيره:
                    // فشل يبقي الحذف معلّقًا، لا إحياء محلي.
                    else -> TelegramConfigGatewayResult.Failure
                }.also {
                    response.errorBody()?.close()
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                TelegramConfigGatewayResult.Failure
            }
        }

    private suspend fun ensureLoggedInBestEffort() {
        try {
            ensureLoggedIn()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // فشل الدخول الكسول لا يمنع المحاولة؛ الرد يصنّف النتيجة.
        }
    }
}
