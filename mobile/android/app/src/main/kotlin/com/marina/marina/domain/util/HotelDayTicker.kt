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
 * نظير `hotelDayTickerProvider` في Flutter: بثّ نبضة عند كل حدّ 14:01
 * بتوقيت الفندق (`Asia/Aden` — لا منطقة الجهاز)، مع جدولة الحدّ التالي
 * بعد كل نبضة، ونبضة فائتة تعويضية عند **أول مستمع فقط** إذا بدأ
 * الاستماع خلال ساعة واحدة بعد الحدّ.
 *
 * النطاق مقصود وضيّق: المستمعان الحاليان فقط هما شاشة المدفوعات
 * (`BookingPaymentViewModel`) وشاشة المغادرة (`BookingCheckoutViewModel`)
 * لإعادة عرض/حساب الحجز المفتوح. ليس خدمة عامة، ولا مسحاً شاملاً
 * للحجوزات، ولا Alarm/WorkManager — الجدولة `delay` داخل الـFlow فقط
 * وتنتهي بإلغاء آخر مستمع.
 *
 * دلالات «أول مستمع فقط»: نبضة كل حدّ تُسلَّم مرة واحدة كتعويض فائت؛
 * فإذا كان مستمع حاضراً لحظة الحدّ أخذها حيّة وسُجّل الحدّ مُسلَّماً،
 * ومن وصل بعده (ولو خلال الساعة) لا يأخذ تعويضاً وينتظر الحدّ التالي —
 * نظير مزوّد Flutter المشترك الذي لا يعيد بثّ ما فات لمشترك لاحق.
 * أما النبضة الحيّة لحظة الحدّ فيأخذها كل مستمع حاضر حينها.
 */
@Singleton
class HotelDayTicker internal constructor(
    private val clock: () -> Long
) {

    @Inject
    constructor() : this(System::currentTimeMillis)

    private val lock = Any()

    /** آخر حدّ سُلّمت نبضته (حيّة أو تعويضاً) — حارس «أول مستمع فقط». */
    private var lastDeliveredBoundary: Long = Long.MIN_VALUE

    /**
     * بثّ النبضات: تعويض فائت محتمل فور الاشتراك (أول مستمع، خلال ساعة
     * بعد الحدّ)، ثم نبضة عند كل حدّ 14:01 تالٍ ما دام الاشتراك حياً.
     */
    fun ticks(): Flow<HotelDayTick> = flow {
        missedTick(clock())?.let { emit(it) }
        while (true) {
            val boundary = nextBoundary(clock())
            // إعادة فحص الساعة بعد الاستيقاظ: تغيّر ساعة الجهاز أو نوم
            // العملية قد يجعل `delay` يستيقظ قبل الحدّ أو بعده؛ لا نبضة
            // قبل لحظة الحدّ فعلياً، والمتأخرة تُبثّ فوراً عند الاستيقاظ.
            var remaining = boundary - clock()
            while (remaining > 0) {
                delay(remaining)
                remaining = boundary - clock()
            }
            markDelivered(boundary)
            emit(
                HotelDayTick(
                    boundaryMillis = boundary,
                    hotelDayKey = HotelTimeEngine.hotelDayKey(boundary),
                    missed = false
                )
            )
        }
    }

    /**
     * نبضة تعويضية إن كان [now] خلال ساعة واحدة بعد حدّ لم تُسلَّم
     * نبضته بعد؛ تُسجّل الحدّ مُسلَّماً ذرّياً فلا يأخذها مستمع ثانٍ.
     */
    internal fun missedTick(now: Long): HotelDayTick? {
        val boundary = HotelTimeEngine.hotelDayStart(now)
        val sinceBoundary = now - boundary
        if (sinceBoundary <= 0 || sinceBoundary > MISSED_WINDOW_MS) return null
        synchronized(lock) {
            if (lastDeliveredBoundary >= boundary) return null
            lastDeliveredBoundary = boundary
        }
        return HotelDayTick(
            boundaryMillis = boundary,
            hotelDayKey = HotelTimeEngine.hotelDayKey(boundary),
            missed = true
        )
    }

    private fun markDelivered(boundary: Long) {
        synchronized(lock) {
            if (boundary > lastDeliveredBoundary) lastDeliveredBoundary = boundary
        }
    }

    companion object {
        /** نافذة تعويض النبضة الفائتة بعد الحدّ: ساعة واحدة. */
        const val MISSED_WINDOW_MS: Long = 60L * 60L * 1000L

        /** الحدّ التالي (14:01 القادم بتوقيت الفندق) بعد [now] حصراً. */
        fun nextBoundary(now: Long): Long = HotelTimeEngine.hotelDayEnd(now)
    }
}
