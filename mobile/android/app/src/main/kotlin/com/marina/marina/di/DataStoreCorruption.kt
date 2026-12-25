package com.marina.marina.di

import android.util.Log
import androidx.datastore.core.CorruptionException
import androidx.datastore.core.DataStore
import androidx.datastore.core.handlers.ReplaceFileCorruptionHandler
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.emptyPreferences
import java.io.IOException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow

private const val TAG = "DataStoreCorruption"

/**
 * معالج فساد موحّد لكل مخازن DataStore في التطبيق
 * (marina_sync_prefs / backup_settings / cf_d1_backup_settings /
 * blacklist_alerts).
 *
 * عند فساد ملف `.preferences_pb` (انقطاع كتابة، تلف تخزين) يستبدله
 * DataStore بتفضيلات فارغة بدل رمي CorruptionException في مسار
 * الإقلاع/القراءة فينهار التطبيق أو يعلق. الاستبدال يمس ملف
 * DataStore وحده: قاعدة Room وoutbox لا تُلمس أبدًا، فلا تضيع
 * حجوزات ولا مدفوعات ولا تغييرات معلّقة بسبب ملف تفضيلات فاسد.
 *
 * الفارغ هو الافتراضي الآمن الوحيد هنا: هذه المخازن لا تحمل جلسة
 * ولا صلاحيات ولا مؤشر مزامنة (تلك في marina_secure_prefs عبر
 * EncryptedSharedPreferencesManager، واستعادتها مغلقة آمنًا —
 * الفاسد/الغائب = تسجيل خروج لا مدير). ما يعود فارغًا يتصرف كأول
 * تشغيل: لا وقت نسخ أخير، لا تنبيهات Blacklist محفوظة (تُعاد
 * اشتقاقها بمسح النزلاء من Room عند الإقلاع)، وإعدادات D1 تعود
 * لافتراضيات الحساب المعروفة بلا توكن (التوكن في التخزين المشفّر
 * منفصلًا، وبدونه الاتصال غير مكتمل فلا رفع).
 *
 * الفشل يُسجَّل دائمًا (اسم المخزن + الاستثناء) فلا يمر الاستبدال
 * صامتًا. [onCorruption] قابل للحقن للاختبار فقط.
 */
internal fun safePreferencesCorruptionHandler(
    storeName: String,
    onCorruption: (String, CorruptionException) -> Unit = { name, error ->
        Log.e(
            TAG,
            "Corrupt DataStore '$name' replaced with empty preferences; " +
                "Room/outbox untouched",
            error
        )
    }
): ReplaceFileCorruptionHandler<Preferences> =
    ReplaceFileCorruptionHandler { error ->
        onCorruption(storeName, error)
        emptyPreferences()
    }

/**
 * قراءة آمنة لبيانات DataStore: معالج الفساد أعلاه يغطي
 * CorruptionException، لكن أعطال قراءة أخرى (IOException من
 * التخزين) كانت سترمي في أول collect عند الإقلاع. هنا تتحول إلى
 * تفضيلات فارغة مسجّلة — نفس افتراضيات أول تشغيل الآمنة — بينما
 * تمر الأخطاء غير المتعلقة بالإدخال/الإخراج كما هي فلا تُخفى
 * عيوب برمجية. الكتابة (edit) لا تحتاج غلافًا: تقرأ أولًا داخليًا
 * فيعمل معالج الفساد ويُستبدل الملف ثم تنجح الكتابة.
 *
 * بعد خطأ IO لا ينتهي التدفق: `catch` وحده كان يُصدر الفارغ ثم
 * يُكمل، فالمجمّع الطويل (مراقب إعدادات النسخ/تنبيهات Blacklist)
 * لا يرى أي تحديث لاحق بعد عطل عابر واحد. هنا يُعاد الاشتراك في
 * [data] بعد تراجع متصاعد بسقف، ويُصفَّر التراجع عند أول إصدار
 * ناجح؛ عطل دائم يعيد المحاولة ببطء مسجّلًا كل مرة بدل حلقة ساخنة
 * أو صمت أبدي. [retryDelayMillis] قابل للحقن للاختبار فقط.
 */
internal fun DataStore<Preferences>.safePreferencesData(
    storeName: String,
    retryDelayMillis: Long = 1_000L,
    onReadFailure: (String, IOException) -> Unit = { name, error ->
        Log.e(
            TAG,
            "DataStore '$name' read failed; using empty preferences",
            error
        )
    }
): Flow<Preferences> = flow {
    var backoffMillis = retryDelayMillis.coerceAtLeast(0L)
    while (true) {
        try {
            data.collect { preferences ->
                backoffMillis = retryDelayMillis.coerceAtLeast(0L)
                emit(preferences)
            }
            break
        } catch (error: IOException) {
            onReadFailure(storeName, error)
            emit(emptyPreferences())
            if (backoffMillis > 0L) delay(backoffMillis)
            backoffMillis = (backoffMillis * 2).coerceIn(
                retryDelayMillis.coerceAtLeast(0L), MAX_RETRY_DELAY_MILLIS
            )
        }
    }
}

private const val MAX_RETRY_DELAY_MILLIS = 30_000L
