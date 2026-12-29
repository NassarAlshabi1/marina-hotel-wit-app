package com.marina.marina.di

import android.content.Context
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.preferencesDataStore
import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.WorkerAuthInterceptor
import com.marina.marina.data.remote.WorkerEndpoints
import com.marina.marina.data.remote.workerWireGson
import com.marina.marina.data.remote.WorkerFailoverInterceptor
import dagger.Module
import dagger.Provides
import dagger.hilt.InstallIn
import dagger.hilt.android.qualifiers.ApplicationContext
import dagger.hilt.components.SingletonComponent
import java.util.concurrent.TimeUnit
import javax.inject.Inject
import javax.inject.Singleton
import okhttp3.OkHttpClient
import retrofit2.Retrofit
import retrofit2.converter.gson.GsonConverterFactory

// معالج فساد: ملف فاسد يُستبدل بتفضيلات فارغة مسجّلة بدل انهيار
// الإقلاع، دون مساس بـRoom/outbox (انظر DataStoreCorruption.kt).
val Context.dataStore: DataStore<Preferences> by preferencesDataStore(
    name = "marina_sync_prefs",
    corruptionHandler = safePreferencesCorruptionHandler("marina_sync_prefs")
)

@Module
@InstallIn(SingletonComponent::class)
object AppModule {

    /**
     * ✅ (2026-09-24) عميل HTTP بطبقتين فوق Retrofit:
     *  • [WorkerAuthInterceptor] — Authorization: Bearer <JWT> لكل مسارات
     *    المزامنة (التوكن من SyncPreferences؛ التوكن المحلي لا يُرسل) +
     *    X-Device-Id للتشخيص الخادمي.
     *  • [WorkerFailoverInterceptor] — تبديل تلقائي بين النطاق المخصّص
     *    وworkers.dev عند فشل الشبكة (حجب SNI اليمني) مع تثبيت الناجح.
     *
     * مهلة القراءة 60 ثانية (نفس ترقية Flutter 2026-09-17: المسار
     * الاحتياطي قد ينفق حتى 36 ثانية على الشبكات المتدهورة) والاتصال
     * 30 ثانية (عتبة الدخول الكسول على شبكات ضعيفة).
     */
    @Provides
    @Singleton
    fun provideOkHttpClient(
        endpoints: WorkerEndpoints,
        preferences: com.marina.marina.data.remote.SyncPreferences
    ): OkHttpClient {
        return OkHttpClient.Builder()
            .connectTimeout(30, TimeUnit.SECONDS)
            .readTimeout(60, TimeUnit.SECONDS)
            .writeTimeout(60, TimeUnit.SECONDS)
            .addInterceptor(
                WorkerAuthInterceptor(
                    tokenProvider = { preferences.getAuthToken() },
                    deviceIdProvider = { preferences.getDeviceId() }
                )
            )
            .addInterceptor(WorkerFailoverInterceptor(endpoints))
            .build()
    }

    /**
     * Retrofit مبني على النقطة المدمجة — [WorkerFailoverInterceptor] يُعيد
     * كتابة كل طلب worker إلى النقطة الفعّالة (نطاق مخصّص إن وُضع) قبل
     * الإرسال، فالتبديل شفاف تماماً لكل بُناة الروابط.
     */
    @Provides
    @Singleton
    fun provideRetrofit(client: OkHttpClient): Retrofit {
        return Retrofit.Builder()
            .baseUrl(CloudflareConfig.BUILTIN_WORKER_URL + "/")
            .client(client)
            // ✅ فجوة #10: serializeNulls حتى يخرج مسح الحقل الصريح
            // (JsonNull) على السلك — Gson الافتراضي يحذفه فيعود
            // الخادم بالقيمة القديمة عند السحب التالي.
            .addConverterFactory(GsonConverterFactory.create(workerWireGson()))
            .build()
    }

    @Provides
    @Singleton
    fun provideWorkerApi(retrofit: Retrofit): CloudflareWorkerApi =
        retrofit.create(CloudflareWorkerApi::class.java)
}

/**
 * Wrapper around [android.content.SharedPreferences] used to persist
 * auth tokens / device ids. [com.marina.marina.data.remote.CloudflareSyncService]
 * and [com.marina.marina.data.remote.SyncPreferences] declare their own
 * `@Inject constructor`, so they are NOT provided here — doing so would
 * create a duplicate Hilt binding.
 *
 * ✅ أسرار مشفرة فعلاً (مراجعة 2026-12-18 أمن 5): مفاتيح
 * [SECRET_KEYS] تُخزَّن مشفرة AES-GCM بمفتاح AndroidKeystore
 * ([SecretValueCodec]) بدل النص الصريح السابق. قيمة قديمة صريحة
 * تُقرأ كما هي وتُرحَّل مشفرة عند أول قراءة/كتابة، فلا تنكسر
 * جلسات قائمة. إن تعذر Keystore (بيئة اختبار/عطل نادر) يعود
 * التخزين صريحاً كما كان مع تحذير سجل — توفر الدخول أولى من
 * قفل التطبيق، والقيمة المشفرة بمفتاح آخر تُعامل غائبة لا تُسلَّم
 * كنص. بقية المفاتيح (مؤشرات/أعلام مزامنة) صريحة كما هي.
 */
@Singleton
class EncryptedSharedPreferencesManager @Inject constructor(
    @ApplicationContext private val context: Context
) {
    companion object {
        private const val PREFS_NAME = "marina_secure_prefs"
        private const val KEYSTORE_ALIAS = "marina_secure_prefs_key"

        /** مفاتيح قيمها أسرار جهاز: توكنات/جلسة/اعتمادات/مفاتيح API. */
        internal val SECRET_KEYS = setOf(
            "auth_token",
            "current_user_json",
            "session_issued_at_ms",
            "fcm_token",
            "cf_password_override_secure",
            "cf_d1_api_token",
            "telegram_bot_token",
            "telegram_chat_id"
        )

        @Volatile private var cachedKey: javax.crypto.SecretKey? = null
        @Volatile private var keystoreUnavailable = false

        /** مفتاح علم الصحة: أول تراجع لتخزين سرّ صريحًا (غير سرّي نفسه). */
        internal const val KEY_PLAINTEXT_FALLBACK_AT_MS =
            "keystore_plaintext_fallback_at_ms"
    }

    /**
     * علم صحة Keystore (تدقيق 2026-12-20 بند 24): التراجع الصريح عند
     * عطل Keystore كان سجلًا فقط لا يراه أحد. الآن يُختم أول حدوث في
     * التفضيلات نفسها ويُقرأ من هنا لعرضه في أي شاشة صحة/تشخيص.
     * الختم لاصق لا يُمسح تلقائيًا عند عودة Keystore، لأن نسخًا صريحة
     * قد تبقى في مفاتيح أخرى حتى تُقرأ وتُرحَّل؛ [isKeystoreAvailable]
     * يبين الحالة الحالية منفصلًا عن تاريخ التراجع.
     */
    val plaintextFallbackAtMs: Long
        get() = prefs().getLong(KEY_PLAINTEXT_FALLBACK_AT_MS, 0L)

    val keystoreDegraded: Boolean
        get() = keystoreUnavailable || plaintextFallbackAtMs > 0L

    fun isKeystoreAvailable(): Boolean = secretKey() != null

    private fun recordPlaintextFallback() {
        if (plaintextFallbackAtMs == 0L) {
            prefs().edit()
                .putLong(KEY_PLAINTEXT_FALLBACK_AT_MS, System.currentTimeMillis())
                .apply()
        }
        android.util.Log.w(
            "EncryptedPrefs",
            "Secret stored as plaintext (Keystore unavailable); health flag set"
        )
    }

    private fun prefs() = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    private fun secretKey(): javax.crypto.SecretKey? {
        cachedKey?.let { return it }
        if (keystoreUnavailable) return null
        return try {
            val keyStore = java.security.KeyStore.getInstance("AndroidKeyStore")
            keyStore.load(null)
            val existing = keyStore.getKey(KEYSTORE_ALIAS, null) as? javax.crypto.SecretKey
            val key = existing ?: run {
                val generator = javax.crypto.KeyGenerator.getInstance(
                    android.security.keystore.KeyProperties.KEY_ALGORITHM_AES,
                    "AndroidKeyStore"
                )
                generator.init(
                    android.security.keystore.KeyGenParameterSpec.Builder(
                        KEYSTORE_ALIAS,
                        android.security.keystore.KeyProperties.PURPOSE_ENCRYPT or
                            android.security.keystore.KeyProperties.PURPOSE_DECRYPT
                    )
                        .setBlockModes(android.security.keystore.KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(
                            android.security.keystore.KeyProperties.ENCRYPTION_PADDING_NONE
                        )
                        .setKeySize(256)
                        .setRandomizedEncryptionRequired(true)
                        .build()
                )
                generator.generateKey()
            }
            cachedKey = key
            key
        } catch (error: Exception) {
            keystoreUnavailable = true
            android.util.Log.w(
                "EncryptedPrefs",
                "AndroidKeystore unavailable; secrets fall back to plain storage",
                error
            )
            null
        }
    }

    /** Durably commit restore barriers before any destructive SQLite change. */
    fun commitValues(values: Map<String, Any>) {
        val editor = prefs().edit()
        values.forEach { (key, value) ->
            when (value) {
                is Long -> editor.putLong(key, value)
                is Boolean -> editor.putBoolean(key, value)
                is String -> editor.putString(key, value)
                else -> error("Unsupported durable preference type")
            }
        }
        check(editor.commit()) { "تعذر حفظ حالة المزامنة بأمان؛ لم تبدأ الاستعادة" }
    }

    /**
     * ✅ (W7) كتابة زوج (رقم، نص) في تعديل واحد: المكوّنان المرتبطان
     * لمؤشر السحب المركّب لا ينفصلان بانتهاء عملية بين كتابتين.
     */
    fun saveLongAndString(longKey: String, longValue: Long, stringKey: String, stringValue: String) {
        prefs().edit()
            .putLong(longKey, longValue)
            .putString(stringKey, stringValue)
            .apply()
    }

    private fun encodeForStorage(key: String, value: String): String {
        if (key !in SECRET_KEYS || value.isEmpty()) return value
        // encryptOrNull: عطل تشفير لا يقتل الإقلاع/الدخول أبدًا، لكن
        // التراجع للصريح لم يعد صامتًا: يُختم علم الصحة أول مرة.
        val encrypted = secretKey()?.let { SecretValueCodec.encryptOrNull(it, value) }
        if (encrypted == null) recordPlaintextFallback()
        return encrypted ?: value
    }

    fun saveString(key: String, value: String) {
        prefs().edit().putString(key, encodeForStorage(key, value)).apply()
    }

    /**
     * حفظ متين على القرص فوراً (commit) لقيم الجلسة: apply()
     * غير المتزامن قد يضيع إن قُتلت العملية فور الدخول/الخروج
     * فيُطلب دخول جديد رغم الاحتفاظ.
     */
    fun saveStringDurable(key: String, value: String) {
        prefs().edit().putString(key, encodeForStorage(key, value)).commit()
    }

    fun saveLongDurable(key: String, value: Long) {
        if (key in SECRET_KEYS) {
            saveStringDurable(key, value.toString())
        } else {
            prefs().edit().putLong(key, value).commit()
        }
    }

    fun putBooleanDurable(key: String, value: Boolean) {
        prefs().edit().putBoolean(key, value).commit()
    }

    /** كتابة أعلام مترابطة في commit واحد مع إرجاع نجاح القرص فعليًا. */
    fun putBooleansDurable(values: Map<String, Boolean>): Boolean {
        if (values.isEmpty()) return true
        val editor = prefs().edit()
        values.forEach { (key, value) -> editor.putBoolean(key, value) }
        return editor.commit()
    }

    fun getString(key: String): String? {
        val raw = prefs().getString(key, null) ?: return null
        if (key !in SECRET_KEYS) return raw
        if (SecretValueCodec.isEncrypted(raw)) {
            val keyMaterial = secretKey() ?: return null
            return SecretValueCodec.decrypt(keyMaterial, raw)
        }
        // قيمة صريحة إرثية: تُقرأ (لا كسر جلسة) وتُرحَّل مشفرة الآن.
        // فشل الترحيل يتركها صريحة ولا يرمي في مسار الفتح.
        if (raw.isNotEmpty()) {
            val migrated = secretKey()
                ?.let { material -> SecretValueCodec.encryptOrNull(material, raw) }
            if (migrated != null) {
                prefs().edit().putString(key, migrated).apply()
            } else {
                // بقيت صريحة لتعذر التشفير: علم الصحة لا صمت.
                recordPlaintextFallback()
            }
        }
        return raw
    }

    /**
     * حفظ أسرار fail-closed لاعتمادات اختيارية (Telegram): لا كتابة
     * إطلاقًا إن تعذر التشفير بـKeystore، ولا تراجع لنص صريح. تُكتب
     * القيم المشفرة والأعلام المرافقة في commit واحد، فلا يظهر إعداد
     * مكتمل بنصف اعتماد.
     */
    fun saveSecretStringsStrict(
        values: Map<String, String>,
        booleanValues: Map<String, Boolean> = emptyMap()
    ): Boolean {
        if (values.isEmpty() || values.keys.any { it !in SECRET_KEYS }) return false
        val key = secretKey() ?: return false
        val encrypted = mutableMapOf<String, String>()
        for ((name, value) in values) {
            if (value.isEmpty()) return false
            encrypted[name] = SecretValueCodec.encryptOrNull(key, value) ?: return false
        }
        val editor = prefs().edit()
        encrypted.forEach { (name, value) -> editor.putString(name, value) }
        booleanValues.forEach { (name, value) -> editor.putBoolean(name, value) }
        return editor.commit()
    }

    /**
     * قراءة سرّ fail-closed: القيمة الصريحة لا تُسلَّم ولا تُرحَّل هنا؛
     * اعتمادات Telegram لا تُقبل إلا مشفرة بـKeystore كما كُتبت.
     */
    fun getSecretStringStrict(key: String): String? {
        if (key !in SECRET_KEYS) return null
        val raw = prefs().getString(key, null) ?: return null
        if (!SecretValueCodec.isEncrypted(raw)) return null
        val keyMaterial = secretKey() ?: return null
        return SecretValueCodec.decrypt(keyMaterial, raw)?.takeIf { it.isNotEmpty() }
    }

    /** حذف متين لمجموعة مفاتيح وأعلامها في commit واحد. */
    fun removeKeysDurable(
        keys: Collection<String>,
        booleanValues: Map<String, Boolean> = emptyMap()
    ): Boolean {
        val editor = prefs().edit()
        keys.forEach { editor.remove(it) }
        booleanValues.forEach { (name, value) -> editor.putBoolean(name, value) }
        return editor.commit()
    }

    fun removeString(key: String) {
        prefs().edit().remove(key).apply()
    }

    /** إزالة متينة على القرص فوراً — لاعتمادات دخول الخادم. */
    fun removeStringDurable(key: String) {
        prefs().edit().remove(key).commit()
    }

    fun contains(key: String): Boolean = prefs().contains(key)

    fun saveLong(key: String, value: Long) {
        if (key in SECRET_KEYS) {
            saveString(key, value.toString())
        } else {
            prefs().edit().putLong(key, value).apply()
        }
    }

    fun getLong(key: String, default: Long): Long {
        if (key !in SECRET_KEYS) return prefs().getLong(key, default)
        // سرّي: مشفر نصياً الآن؛ قيمة Long إرثية تُقرأ وتُرحَّل.
        return when (val raw = prefs().all[key]) {
            is Long -> {
                saveLong(key, raw)
                raw
            }
            is String -> getString(key)?.toLongOrNull() ?: default
            else -> default
        }
    }

    fun getBoolean(key: String, default: Boolean): Boolean {
        return prefs().getBoolean(key, default)
    }

    fun putBoolean(key: String, value: Boolean) {
        prefs().edit().putBoolean(key, value).apply()
    }

    /**
     * ترحيل مفتاح boolean لمرة واحدة: ينسخ القيمة القديمة إلى الاسم الجديد
     * (ما لم يكن الجديد موجوداً أصلاً) ثم يحذف القديم. نظير ترحيل
     * `appwrite_sync_enabled → sync_enabled` في main.dart على الفرع المرجعي.
     */
    fun migrateBooleanKey(oldKey: String, newKey: String) {
        val p = prefs()
        if (!p.contains(oldKey)) return
        val oldValue = p.getBoolean(oldKey, true)
        p.edit().apply {
            if (!p.contains(newKey)) putBoolean(newKey, oldValue)
            remove(oldKey)
        }.apply()
    }
}
