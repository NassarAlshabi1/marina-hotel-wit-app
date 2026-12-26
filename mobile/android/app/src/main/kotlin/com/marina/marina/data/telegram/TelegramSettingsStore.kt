package com.marina.marina.data.telegram

import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.util.CurrencyFormatter
import java.security.MessageDigest
import javax.inject.Inject
import javax.inject.Singleton

/**
 * اعتمادات Telegram كما أدخلها المستخدم على هذا الجهاز فقط.
 * ليست data class عمدًا: toString لا يكشف التوكن أو Chat ID في سجل.
 */
class TelegramCredentials internal constructor(
    val botToken: String,
    val chatId: String
) {
    override fun toString(): String = "TelegramCredentials(redacted)"
}

enum class TelegramSaveResult {
    SAVED,
    INVALID_TOKEN,
    INVALID_CHAT_ID,
    SECURE_STORAGE_UNAVAILABLE
}

/** رسالة واجهة آمنة لا تتضمن أي قيمة مدخلة. */
val TelegramSaveResult.userMessage: String?
    get() = when (this) {
        TelegramSaveResult.SAVED -> null
        TelegramSaveResult.INVALID_TOKEN -> "أدخل Bot Token صحيحًا"
        TelegramSaveResult.INVALID_CHAT_ID -> "أدخل Chat ID صحيحًا"
        TelegramSaveResult.SECURE_STORAGE_UNAVAILABLE ->
            "تعذر الحفظ الآمن بـKeystore؛ لم يُحفظ التوكن نصيًا. " +
                "يمكنك التخطي ومتابعة العمل أوفلاين"
    }

/** تحقق نقي قابل للاختبار — لا قيم افتراضية ولا أسرار مدمجة. */
object TelegramCredentialValidator {
    private val tokenPattern = Regex("^[0-9]+:[A-Za-z0-9_-]+$")
    private val numericChatPattern = Regex("^-?[0-9]+$")
    private val usernameChatPattern = Regex("^@[A-Za-z0-9_]{5,}$")

    fun normalizeToken(raw: String): String =
        CurrencyFormatter.normalizeDigits(raw).trim()

    fun normalizeChatId(raw: String): String =
        CurrencyFormatter.normalizeDigits(raw).trim()

    fun isValidToken(raw: String): Boolean = tokenPattern.matches(normalizeToken(raw))

    fun isValidChatId(raw: String): Boolean {
        val value = normalizeChatId(raw)
        return numericChatPattern.matches(value) || usernameChatPattern.matches(value)
    }
}

/**
 * هوية حساب علامة «جُلب مرة واحدة»: UUID السحابي إن حضر، وإلا اسم
 * الدخول المطبّع. لا تُحفظ الهوية نفسها في مفتاح العلامة؛ المتجر
 * يشتق منه بصمة SHA-256 قبل الكتابة.
 */
fun telegramAccountId(cloudUserId: String?, username: String): String {
    val cloud = cloudUserId?.trim()?.takeIf { it.isNotEmpty() }
    return if (cloud != null) {
        "cloud:$cloud"
    } else {
        "username:${username.trim().lowercase()}"
    }
}

/** سياسة حوار الإدخال الأول نقية: admin/manager + غياب خادمي مؤكد فقط. */
object TelegramPromptPolicy {
    fun shouldPrompt(
        canManageTelegram: Boolean,
        fetchedForAccount: Boolean,
        serverAbsent: Boolean,
        dismissed: Boolean,
        configured: Boolean
    ): Boolean =
        canManageTelegram && fetchedForAccount && serverAbsent && !dismissed && !configured
}

/** سطح التخزين المحلي الذي يحتاجه منسّق الجلب/الرفع/الحذف — قابل للاستبدال في الاختبارات. */
interface TelegramConfigLocalStore {
    fun credentials(): TelegramCredentials?
    fun isConfigured(): Boolean = credentials() != null
    fun hasFetchedConfig(accountId: String): Boolean
    fun isServerConfigAbsent(accountId: String): Boolean
    fun markConfigFetched(accountId: String, serverAbsent: Boolean): Boolean
    fun saveFromServer(
        credentials: TelegramCredentials,
        accountId: String
    ): TelegramSaveResult
    fun saveLocal(
        botToken: String,
        chatId: String,
        accountId: String?
    ): TelegramSaveResult
    fun hasPendingUpload(): Boolean
    fun markUploadCompleted(
        accountId: String,
        uploaded: TelegramCredentials
    ): Boolean
    fun shouldPromptOnFirstRun(accountId: String, canManageTelegram: Boolean): Boolean

    /** حذف خادمي معلّق: مُسح المحلي وبقي DELETE يُعاد لاحقًا. */
    fun hasPendingDelete(): Boolean

    /**
     * مسح الاعتمادات محليًا فورًا وتعليق الحذف الخادمي في commit
     * واحد، فلا يبقى إعداد يعمل محليًا ولا يضيع قصد الحذف عند
     * فشل الشبكة/503 أو إغلاق التطبيق.
     */
    fun clearForPendingDelete(accountId: String): Boolean

    /** تأكيد DELETE الخادمي: إنهاء التعليق وتعليم غياب الخادم. */
    fun markDeleteCompleted(accountId: String): Boolean
}

@Singleton
class TelegramSettingsStore @Inject constructor(
    private val preferences: EncryptedSharedPreferencesManager
) : TelegramConfigLocalStore {

    override fun credentials(): TelegramCredentials? {
        val token = preferences.getSecretStringStrict(KEY_BOT_TOKEN)
            ?.let(TelegramCredentialValidator::normalizeToken)
            ?: return null
        val chatId = preferences.getSecretStringStrict(KEY_CHAT_ID)
            ?.let(TelegramCredentialValidator::normalizeChatId)
            ?: return null
        if (!TelegramCredentialValidator.isValidToken(token) ||
            !TelegramCredentialValidator.isValidChatId(chatId)
        ) {
            return null
        }
        return TelegramCredentials(token, chatId)
    }

    override fun isConfigured(): Boolean = credentials() != null

    override fun hasFetchedConfig(accountId: String): Boolean =
        accountId.isNotBlank() &&
            preferences.getBoolean(fetchMarkerKey(accountId), false)

    override fun isServerConfigAbsent(accountId: String): Boolean =
        accountId.isNotBlank() &&
            preferences.getBoolean(serverAbsentMarkerKey(accountId), false)

    /**
     * تعليم إتمام الجلب لهذا الحساب فقط. لا يُستدعى عند فشل شبكة أو
     * 503، فتبقى إعادة المحاولة ممكنة ولا يُدّعى إتمام كاذب.
     */
    override fun markConfigFetched(
        accountId: String,
        serverAbsent: Boolean
    ): Boolean {
        if (accountId.isBlank()) return false
        return preferences.putBooleansDurable(
            mapOf(
                fetchMarkerKey(accountId) to true,
                serverAbsentMarkerKey(accountId) to serverAbsent
            )
        )
    }

    /**
     * حوار الإدخال الأول للمدير فقط، وفقط بعد رد خادمي صريح
     * `configured=false` لهذا الحساب. الموظف لا يراه، وفشل الجلب أو
     * عدم توفر سر الخادم لا يفتحه قبل معرفة حالة الخادم.
     */
    override fun shouldPromptOnFirstRun(
        accountId: String,
        canManageTelegram: Boolean
    ): Boolean = !hasPendingDelete() && TelegramPromptPolicy.shouldPrompt(
        canManageTelegram = canManageTelegram,
        fetchedForAccount = hasFetchedConfig(accountId),
        serverAbsent = isServerConfigAbsent(accountId),
        dismissed = preferences.getBoolean(KEY_SETUP_DISMISSED, false),
        configured = isConfigured()
    )

    /** حفظ ما جلبه الخادم مشفرًا وتعليم مرة-واحدة في commit واحد. */
    override fun saveFromServer(
        credentials: TelegramCredentials,
        accountId: String
    ): TelegramSaveResult = saveInternal(
        botToken = credentials.botToken,
        chatId = credentials.chatId,
        booleanValues = mapOf(
            KEY_SETUP_COMPLETED to true,
            KEY_SETUP_DISMISSED to false,
            KEY_PENDING_UPLOAD to false,
            KEY_PENDING_DELETE to false,
            fetchMarkerKey(accountId) to true,
            serverAbsentMarkerKey(accountId) to false
        )
    )

    /**
     * حفظ إدخال المدير محليًا أولًا مع علم رفع معلّق؛ نجاح PUT وحده
     * يمسح العلم. هكذا لا يضيع الإعداد أوفلاين ولا يُدّعى وصوله
     * الخادم قبل تأكيده، ويُعاد الرفع في جلسة مدير لاحقة.
     */
    override fun saveLocal(
        botToken: String,
        chatId: String,
        accountId: String?
    ): TelegramSaveResult {
        // إدخال مدير جديد قصد أحدث من أي حذف معلّق: يلغيه في
        // الـcommit نفسه، والرفع المعلّق يوصل القيمة الجديدة
        // للخادم بدل حذفها بحذف قديم متأخر.
        val flags = mutableMapOf(
            KEY_SETUP_COMPLETED to true,
            KEY_SETUP_DISMISSED to false,
            KEY_PENDING_UPLOAD to true,
            KEY_PENDING_DELETE to false
        )
        if (!accountId.isNullOrBlank()) {
            // وجود إدخال محلي حاسم يمنع GET لاحقًا من طمسه؛ الرفع
            // المعلّق هو ما يوصل هذا الإدخال إلى الخادم.
            flags[fetchMarkerKey(accountId)] = true
            flags[serverAbsentMarkerKey(accountId)] = false
        }
        return saveInternal(botToken, chatId, flags)
    }

    fun save(botToken: String, chatId: String): TelegramSaveResult =
        saveLocal(botToken, chatId, accountId = null)

    override fun hasPendingUpload(): Boolean =
        preferences.getBoolean(KEY_PENDING_UPLOAD, false)

    /**
     * مسح علم الرفع فقط إن بقيت الاعتمادات الحالية هي المرفوعة
     * نفسها؛ تعديل المدير أثناء PUT يبقي العلم لرفع القيمة الأحدث.
     */
    override fun markUploadCompleted(
        accountId: String,
        uploaded: TelegramCredentials
    ): Boolean {
        val current = credentials() ?: return false
        if (current.botToken != uploaded.botToken ||
            current.chatId != uploaded.chatId
        ) {
            return false
        }
        val flags = mutableMapOf(
            KEY_PENDING_UPLOAD to false,
            KEY_PENDING_DELETE to false
        )
        if (accountId.isNotBlank()) {
            flags[fetchMarkerKey(accountId)] = true
            flags[serverAbsentMarkerKey(accountId)] = false
        }
        return preferences.putBooleansDurable(flags)
    }

    private fun saveInternal(
        botToken: String,
        chatId: String,
        booleanValues: Map<String, Boolean>
    ): TelegramSaveResult {
        val token = TelegramCredentialValidator.normalizeToken(botToken)
        val chat = TelegramCredentialValidator.normalizeChatId(chatId)
        if (!TelegramCredentialValidator.isValidToken(token)) {
            return TelegramSaveResult.INVALID_TOKEN
        }
        if (!TelegramCredentialValidator.isValidChatId(chat)) {
            return TelegramSaveResult.INVALID_CHAT_ID
        }
        val saved = preferences.saveSecretStringsStrict(
            values = mapOf(KEY_BOT_TOKEN to token, KEY_CHAT_ID to chat),
            booleanValues = booleanValues
        )
        return if (saved) {
            TelegramSaveResult.SAVED
        } else {
            TelegramSaveResult.SECURE_STORAGE_UNAVAILABLE
        }
    }

    /** تخطٍّ صريح: لا إزعاج تلقائي بعدها، والإعداد يبقى متاحًا للمدير من الإعدادات. */
    fun dismissFirstRunPrompt() {
        preferences.putBooleanDurable(KEY_SETUP_DISMISSED, true)
    }

    override fun hasPendingDelete(): Boolean =
        preferences.getBoolean(KEY_PENDING_DELETE, false)

    /**
     * حذف المدير: مسح الاعتمادات محليًا فورًا وتعليق DELETE
     * الخادمي (`DELETE /api/telegram-config`) في commit واحد،
     * دون إعادة إظهار طلب أول تشغيل. ما دام التعليق قائمًا
     * يمتنع المنسّق عن أي GET، فلا يُحيي جلبٌ لاحق إعدادًا
     * حذفه المدير قبل تأكيد الحذف الخادمي.
     */
    override fun clearForPendingDelete(accountId: String): Boolean {
        val flags = mutableMapOf(
            KEY_SETUP_COMPLETED to false,
            KEY_SETUP_DISMISSED to true,
            KEY_PENDING_UPLOAD to false,
            KEY_PENDING_DELETE to true
        )
        if (accountId.isNotBlank()) {
            flags[fetchMarkerKey(accountId)] = true
            // الخادم لم يؤكد الغياب بعد؛ التعليق وحده يحجب الجلب.
            flags[serverAbsentMarkerKey(accountId)] = false
        }
        return preferences.removeKeysDurable(
            keys = listOf(KEY_BOT_TOKEN, KEY_CHAT_ID),
            booleanValues = flags
        )
    }

    /**
     * تأكيد الحذف الخادمي. إن وُجد إعداد محلي أحدث (حفظ مدير
     * أثناء DELETE) لا يُعلَّم غياب الخادم فوقه ولا يُمسّ؛
     * رفعه المعلّق هو الحاكم عندها.
     */
    override fun markDeleteCompleted(accountId: String): Boolean {
        if (isConfigured()) return false
        val flags = mutableMapOf(
            KEY_SETUP_COMPLETED to false,
            KEY_SETUP_DISMISSED to true,
            KEY_PENDING_UPLOAD to false,
            KEY_PENDING_DELETE to false
        )
        if (accountId.isNotBlank()) {
            flags[fetchMarkerKey(accountId)] = true
            flags[serverAbsentMarkerKey(accountId)] = true
        }
        return preferences.putBooleansDurable(flags)
    }

    companion object {
        private const val KEY_BOT_TOKEN = "telegram_bot_token"
        private const val KEY_CHAT_ID = "telegram_chat_id"
        private const val KEY_SETUP_COMPLETED = "telegram_setup_completed"
        private const val KEY_SETUP_DISMISSED = "telegram_setup_dismissed"
        private const val KEY_PENDING_UPLOAD = "telegram_config_pending_upload"
        private const val KEY_PENDING_DELETE = "telegram_config_pending_delete"

        /** مفتاح علامة لا يحمل هوية الحساب صريحة. */
        internal fun fetchMarkerKey(accountId: String): String =
            "telegram_config_fetched_" + accountDigest(accountId)

        internal fun serverAbsentMarkerKey(accountId: String): String =
            "telegram_config_server_absent_" + accountDigest(accountId)

        private fun accountDigest(accountId: String): String =
            MessageDigest.getInstance("SHA-256")
                .digest(accountId.trim().toByteArray(Charsets.UTF_8))
                .joinToString("") { byte -> "%02x".format(byte) }
    }
}
