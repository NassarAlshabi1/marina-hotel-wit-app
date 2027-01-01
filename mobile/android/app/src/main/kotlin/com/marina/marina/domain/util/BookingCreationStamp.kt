package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking

/**
 * ختم `actual_checkout` عند حد إنشاء/انتقال الحجز — عقد واحد
 * لكل منشئ، لا فرع تعديل شاشة وحده:
 *
 *  • إنشاء مباشر بحالة مكتملة/ملغية بلا ختم يُختم فوراً، وإلا
 *    نمت لياليه بعد الإنشاء كأنه نشط وفُوتر زمن ما بعد الإلغاء.
 *  • قيمة الختم: المغادرة المخططة إن مضت (إقامة تاريخية مكتملة
 *    تنتهي عندها لا عند لحظة إدخالها)، وإلا لحظة الإنشاء/الانتقال
 *    (إلغاء الآن يقفل عند الآن ولو خطط مغادرة مستقبلية).
 *  • ختم قائم لا يُستبدل أبداً: إعادة تفعيل ملغي تبقيه علامة
 *    فجوة معلّقة يحوّلها DerivedRefresh قبوراً موسومة.
 *  • حالة نشطة بلا ختم تبقى بلا ختم.
 */
internal object BookingCreationStamp {

    fun stampDirectCreation(booking: Booking, nowMillis: Long): Booking {
        if (!booking.actualCheckout.isNullOrBlank()) return booking
        if (!StatusUtils.isBookingCompleted(booking.status) &&
            !StatusUtils.isBookingCancelled(booking.status)
        ) {
            return booking
        }
        return booking.copy(
            actualCheckout = HotelTimeEngine.formatIso(
                stampMillis(booking, nowMillis)
            )
        )
    }

    /**
     * انتقال حالة عند تحديث: إلى مكتملة/ملغية من غيرهما بلا ختم
     * يُختم؛ بقاء الحالة نفسها بلا ختم إرثي لا يخترع ختماً الآن
     * يقفل تاريخاً مجهولاً، وإعادة التفعيل لا تمس ختماً قائماً.
     */
    fun stampTransition(
        existingStatus: String?,
        booking: Booking,
        nowMillis: Long
    ): Booking {
        if (!booking.actualCheckout.isNullOrBlank()) return booking
        val toCompleted = StatusUtils.isBookingCompleted(booking.status) &&
            !StatusUtils.isBookingCompleted(existingStatus.orEmpty())
        val toCancelled = StatusUtils.isBookingCancelled(booking.status) &&
            !StatusUtils.isBookingCancelled(existingStatus.orEmpty())
        if (!toCompleted && !toCancelled) return booking
        return booking.copy(
            actualCheckout = HotelTimeEngine.formatIso(
                stampMillis(booking, nowMillis)
            )
        )
    }

    private fun stampMillis(booking: Booking, nowMillis: Long): Long {
        val planned = HotelTimeEngine.parseDate(booking.checkoutDate)
        return if (planned != null && planned <= nowMillis) {
            planned
        } else {
            nowMillis
        }
    }
}
