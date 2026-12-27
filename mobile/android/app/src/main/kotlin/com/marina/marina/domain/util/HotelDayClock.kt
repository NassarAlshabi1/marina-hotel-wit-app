package com.marina.marina.domain.util

import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * المصدر التفاعلي الوحيد لليوم الفندقي الحالي (حدّ 14:01 `Asia/Aden`
 * حصراً — لا منطقة الجهاز): كل سطح ذي يوم افتراضي (لوحة/مالية/
 * مصروفات/تقارير/بحث/رواتب/حجوزات/حوارات) يستهلك [hotelDayKey]
 * بدل لقطة `remember { currentHotelDayKey() }` أو حلقة استطلاع خاصة،
 * فيصل اليوم الجديد لكل مستمع حاضر عند العبور، ولكل مستمع لاحق
 * فور اشتراكه (StateFlow يعيد آخر قيمة) — لا «أول مستمع فقط».
 *
 * تحديثات المصدر:
 *  • حلقة جدولة داخلية تستيقظ عند حدّ 14:01 التالي، وبسقف
 *    [MAX_POLL_MS] بين الاستيقاظات حتى تُكتشف قفزة ساعة الجهاز
 *    (تقديم/تأخير يدوي أو تصحيح NTP) خلال نصف دقيقة لا بعد يوم.
 *  • [refresh] صريحة عند إقلاع التطبيق وكل عودة إلى `RESUMED`
 *    (العملية قد تنام في الخلفية عبر الحدّ فلا تستيقظ الحلقة).
 *
 * حارس الرتابة: المفتاح المنشور لا يتراجع أبداً داخل عمر العملية.
 * إن قفزت ساعة الجهاز إلى الأمام ثم صُحّحت إلى الخلف، يبقى اليوم
 * المنشور كما هو حتى إعادة تشغيل التطبيق بدل أن تعود الأسطح
 * والحوارات إلى يوم سابق صامتاً وتُكتب عمليات رجعية. إعادة
 * التشغيل تقرأ الساعة المصححة من جديد.
 *
 * انحراف ساعة الجهاز مقابل وقت الخادم: [noteServerTimeSeconds]
 * تستقبل `server_time` من ردود المزامنة القائمة (ثوانٍ) وتنشر
 * الفرق في [clockDriftMillis] للتنبيه فقط — لا تُبدّل اليوم
 * المحلي ولا تكسر المزامنة ولا أي عقد سلكي.
 */
@Singleton
class HotelDayClock internal constructor(
    private val clock: () -> Long,
    scope: CoroutineScope
) {

    @Inject
    constructor() : this(
        System::currentTimeMillis,
        CoroutineScope(SupervisorJob() + Dispatchers.Default)
    )

    private val lock = Any()

    /** أعلى مفتاح نُشر في عمر العملية — أساس حارس الرتابة. */
    private var highestPublishedKey: String =
        HotelTimeEngine.hotelDayKey(clock())

    private val _hotelDayKey = MutableStateFlow(highestPublishedKey)

    /** مفتاح اليوم الفندقي الحالي `yyyy-MM-dd` — تفاعلي لكل مستمع. */
    val hotelDayKey: StateFlow<String> = _hotelDayKey.asStateFlow()

    private val _clockDriftMillis = MutableStateFlow<Long?>(null)

    /**
     * فرق ساعة الجهاز عن وقت الخادم بالميلي ثانية (جهاز − خادم)،
     * null قبل أول رد مزامنة يحمل `server_time`. تنبيه فقط.
     */
    val clockDriftMillis: StateFlow<Long?> = _clockDriftMillis.asStateFlow()

    init {
        scope.launch {
            while (true) {
                val now = clock()
                refresh()
                val untilBoundary =
                    HotelTimeEngine.millisUntilNextHotelDayBoundary(now)
                // سقف الاستطلاع يكشف قفزات الساعة والاستيقاظ من نوم
                // العملية؛ الحدّ نفسه يوقظنا في لحظته إن كان أقرب.
                delay(untilBoundary.coerceIn(1L, MAX_POLL_MS))
            }
        }
    }

    /**
     * إعادة قراءة اليوم من الساعة الآن ونشره إن تقدّم — تُستدعى عند
     * الإقلاع و`RESUMED` وقبل كل التزام مالي. تعيد المفتاح المنشور
     * (لا يتراجع أبداً بفعل حارس الرتابة).
     */
    fun refresh(): String {
        val candidate = HotelTimeEngine.hotelDayKey(clock())
        synchronized(lock) {
            if (candidate > highestPublishedKey) {
                highestPublishedKey = candidate
                _hotelDayKey.value = candidate
            }
            return highestPublishedKey
        }
    }

    /** لحظة الحساب الواحدة لعملية ما: الآن، مع تحديث اليوم المنشور. */
    fun nowMillis(): Long {
        val now = clock()
        refresh()
        return now
    }

    /**
     * تسجيل وقت خادم من رد مزامنة قائم (`server_time` بالثواني).
     * قيم غير معقولة (صفر/سالبة/مستقبل بعيد) تُتجاهل فلا تنبيه
     * كاذب من Worker قديم أو رد مشوّه.
     */
    fun noteServerTimeSeconds(serverTimeSeconds: Long?) {
        val serverMillis = serverTimeSeconds
            ?.takeIf { it > 0L }
            ?.times(1000L) ?: return
        val drift = clock() - serverMillis
        if (drift in -MAX_PLAUSIBLE_DRIFT_MS..MAX_PLAUSIBLE_DRIFT_MS) {
            _clockDriftMillis.value = drift
        }
    }

    companion object {
        /** أقصى فاصل استطلاع: يكشف قفزة الساعة خلال نصف دقيقة. */
        const val MAX_POLL_MS: Long = 30_000L

        /** انحراف يستحق تنبيه المستخدم: خمس دقائق فأكثر. */
        const val DRIFT_WARNING_MS: Long = 5L * 60L * 1000L

        /** فوق هذا الفرق يُعامل وقت الخادم كمشوّه لا انحراف جهاز. */
        const val MAX_PLAUSIBLE_DRIFT_MS: Long =
            366L * 24L * 60L * 60L * 1000L
    }
}

/**
 * حارس التزام اليوم الفندقي — منطق نقي قابل للاختبار بساعة محقونة:
 * معاينة حُسبت في يوم فندقي لا تُنفّذ في يوم آخر صامتاً. التنفيذ
 * إما بمعاينة اليوم نفسه، أو بإقرار صريح بعد إعادة المعاينة/
 * التحذير الرجعي (المدير وحده يستطيع إقرار أثر رجعي فعلي،
 * وتفرضه خدمة الالتزام نفسها — هذا الحارس يمنع الصمت فقط).
 */
object HotelDayCommitGuard {

    /** هل تغيّر اليوم الفندقي بين المعاينة والالتزام؟ */
    fun isStale(previewHotelDayKey: String?, commitHotelDayKey: String): Boolean {
        val preview = previewHotelDayKey?.trim().orEmpty()
        return preview.isNotEmpty() && preview != commitHotelDayKey
    }

    /**
     * رفض التنفيذ إن اختلف يوم المعاينة عن يوم الالتزام ولم يُقرّ
     * المستخدم صراحة بعد إعادة المعاينة. غياب يوم معاينة (مسار
     * قديم لا يمرّره) لا يمرّ صامتاً في العمليات المالية الجديدة:
     * على المستدعي تمريره دائماً؛ هنا يُقبل فقط إن كان فارغاً
     * توافقاً مع مسارات قائمة لا حوار معاينة لها.
     */
    fun requireFreshOrAcknowledged(
        previewHotelDayKey: String?,
        commitHotelDayKey: String,
        crossingAcknowledged: Boolean
    ) {
        check(!isStale(previewHotelDayKey, commitHotelDayKey) ||
            crossingAcknowledged) {
            "تغيّر اليوم الفندقي أثناء فتح الحوار " +
                "(${previewHotelDayKey?.trim()} ← $commitHotelDayKey) — " +
                "راجع المعاينة الجديدة وأقرّها قبل التنفيذ"
        }
    }

    /**
     * هل يصبح تاريخ مختار أثراً رجعياً في يوم الالتزام؟ التواريخ
     * `yyyy-MM-dd` تُقارن معجمياً بأمان. غير الصالح لا يُحكم عليه
     * هنا — تحقق الصيغة مسؤولية الحوار/الخدمة.
     */
    fun isRetroactive(chosenHotelDayKey: String?, commitHotelDayKey: String): Boolean {
        val chosen = chosenHotelDayKey?.trim().orEmpty()
        return chosen.isNotEmpty() && chosen < commitHotelDayKey
    }
}
