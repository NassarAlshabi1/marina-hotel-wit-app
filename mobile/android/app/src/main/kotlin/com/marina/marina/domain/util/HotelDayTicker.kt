package com.marina.marina.domain.util

import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow

/**
 * نبضة عبور حدّ اليوم الفندقي (14:01 بتوقيت `Asia/Aden`).
 *
 * @param boundaryMillis لحظة الحدّ نفسه (14:01:00.000) التي تخصّها النبضة.
 * @param hotelDayKey مفتاح اليوم الفندقي الذي بدأ عند هذا الحدّ.
 * @param missed true إذا سُلّمت النبضة تعويضاً لمستمع وصل بعد الحدّ
 *   (خلال ساعة واحدة) بدل لحظته.
 */
data class HotelDayTick(
    val boundaryMillis: Long,
    val hotelDayKey: String,
    val missed: Boolean
)

/**
 * نبضة عند كل حدّ 14:01 بتوقيت الفندق (`Asia/Aden` — لا منطقة
 * الجهاز) لعمل الخلفية (محرك المزامنة/توليد الليالي). الأسطح
 * والحوارات تستهلك [HotelDayClock] التفاعلي الواحد؛ هذا البثّ
 * يبقى لإشارة «اعبر الآن» الخلفية فقط، بلا Alarm/WorkManager —
 * الجدولة `delay` داخل الـFlow وتنتهي بإلغاء المستمع.
 *
 * كل مستمع يأخذ نبضته: من بدأ الاستماع خلال ساعة بعد الحدّ يأخذ
 * نبضة فائتة تعويضية ولو سبقه مستمع آخر (لا «أول مستمع فقط»
 * كان يحرم الشاشة الثانية من تحديثها)، والحيّة لحظة الحدّ تصل
 * كل حاضر. الاستطلاع بسقف نصف دقيقة يكشف قفزة ساعة الجهاز،
 * وحارس رتابة لكل جامع يمنع إعادة بثّ حدّ سابق إن تراجعت الساعة.
 */
@Singleton
class HotelDayTicker internal constructor(
    private val clock: () -> Long
) {

    @Inject
    constructor() : this(System::currentTimeMillis)

    /**
     * بثّ النبضات لهذا المستمع: تعويض فائت محتمل فور الاشتراك
     * (خلال ساعة بعد الحدّ)، ثم نبضة عند كل حدّ 14:01 تالٍ ما دام
     * الاشتراك حياً. لا حالة مشتركة بين المستمعين.
     */
    fun ticks(): Flow<HotelDayTick> = flow {
        var lastEmittedBoundary = Long.MIN_VALUE
        missedTick(clock())?.let { tick ->
            lastEmittedBoundary = tick.boundaryMillis
            emit(tick)
        }
        while (true) {
            val boundary = nextBoundary(clock())
            // إعادة فحص الساعة بعد كل استيقاظ وبسقف استطلاع:
            // قفزة ساعة الجهاز أو نوم العملية قد يجعلان `delay`
            // يستيقظ قبل الحدّ أو بعده؛ لا نبضة قبل لحظة الحدّ
            // فعلياً، والمتأخرة تُبثّ فوراً عند الاستيقاظ، وقفزة
            // تتجاوز يوماً كاملاً تُبثّ بيومها الفعلي لا بيوم فائت.
            var remaining = boundary - clock()
            while (remaining > 0) {
                delay(remaining.coerceAtMost(MAX_POLL_MS))
                remaining = boundary - clock()
            }
            val now = clock()
            val actualBoundary = HotelTimeEngine.hotelDayStart(now)
            if (actualBoundary > lastEmittedBoundary) {
                lastEmittedBoundary = actualBoundary
                emit(
                    HotelDayTick(
                        boundaryMillis = actualBoundary,
                        hotelDayKey = HotelTimeEngine.hotelDayKey(now),
                        missed = false
                    )
                )
            }
        }
    }

    /**
     * نبضة تعويضية إن كان [now] خلال ساعة واحدة بعد الحدّ — لكل
     * مستمع يبدأ في النافذة، بلا تسجيل مشترك يحرم من بعده.
     */
    internal fun missedTick(now: Long): HotelDayTick? {
        val boundary = HotelTimeEngine.hotelDayStart(now)
        val sinceBoundary = now - boundary
        if (sinceBoundary <= 0 || sinceBoundary > MISSED_WINDOW_MS) return null
        return HotelDayTick(
            boundaryMillis = boundary,
            hotelDayKey = HotelTimeEngine.hotelDayKey(boundary),
            missed = true
        )
    }

    companion object {
        /** نافذة تعويض النبضة الفائتة بعد الحدّ: ساعة واحدة. */
        const val MISSED_WINDOW_MS: Long = 60L * 60L * 1000L

        /** سقف الاستطلاع: يكشف قفزة ساعة الجهاز خلال نصف دقيقة. */
        const val MAX_POLL_MS: Long = 30_000L

        /** الحدّ التالي (14:01 القادم بتوقيت الفندق) بعد [now] حصراً. */
        fun nextBoundary(now: Long): Long = HotelTimeEngine.hotelDayEnd(now)
    }
}
