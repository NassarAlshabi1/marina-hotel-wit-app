package com.marina.marina.domain.model

/**
 * النماذج المالية لحساب الحجز التفصيلي — نظير `financial_models.dart` في
 * الفرع المرجعي (P0-2 من PLAN_SYNC_FIELDS_CALCULATIONS.md §2.2).
 *
 * [NightlyBreakdown]/[AppliedAdjustment] موجودان أصلاً في BookingNight.kt
 * (مطابقان لمظهر Dart) فيُعاد استخدامهما هنا — ما هو جديد هو ملخص القراءة
 * ونتيجة الحساب الكاملة.
 */

/** ملخص مالي مجمّع — نظير `FinancialSummary`. */
data class FinancialSummary(
    /** مجموع أسعار الليالي قبل التعديلات. */
    val subtotal: Double = 0.0,
    /** مجموع التعديلات (خصومات/زيادات) المطبقة على الليالي. */
    val totalAdjustments: Double = 0.0,
    /** المستحق النهائي = مجموع السعر النهائي لكل ليلة. */
    val totalDue: Double = 0.0,
    /** المدفوع الفعلي (بلا دفعات ملغاة أو أرصدة معلقة). */
    val totalPaid: Double = 0.0,
    /** المتبقي = المستحق − المدفوع — يُحفظ السالب (رصيد دائن للنزيل). */
    val remainingBalance: Double = 0.0,
    /** عدد الليالي في التفكيك. */
    val totalNights: Int = 0,
    /** مسدد بالكامل (المتبقي ≤ 0 — الدفع الزائد يعد مسدداً). */
    val isFullyPaid: Boolean = false,
    /** فائض خصم قائم مرئي محفوظ، لا مقصوص صامتاً ولا نقدي بلا مدفوع. */
    val excessDiscount: Double = 0.0
)

/** نتيجة الحساب الموحدة — نظير `BookingCalculationResult` في المرجع. */
data class BookingCalculationResult(
    val breakdown: List<NightlyBreakdown> = emptyList(),
    val financialSummary: FinancialSummary = FinancialSummary(),
    /** لحظة الدخول (ميلي ثانية) كما حللتها الخطة. */
    val checkin: Long = 0,
    /** لحظة الخروج الفعلية أو لحظة الحساب إن كانت الإقامة جارية. */
    val checkout: Long? = null,
    val bookingActive: Boolean = false,
    /** «checkinISO/checkoutISO» — نفس صيغة Dart l.62-63. */
    val stayDurationIso: String = "",
    /** نهاية الليلة الأخيرة epoch **بالثواني** — null عند غياب التفكيك. */
    val lastNightEpoch: Long? = null,
    val hotelDayCheckin: String = "",
    val hotelDayCheckout: String = "",
    /**
     * تصنيف عدّ الليالي: فوق السقف تجميد معلن على الدفتر
     * المخزن (breakdown منه) لا صفر، ومستقبلي/معكوس صفر صريح.
     */
    val nightCountResult:
        com.marina.marina.domain.util.HotelTimeEngine.NightCountResult =
        com.marina.marina.domain.util.HotelTimeEngine
            .NightCountResult.Valid(financialSummary.totalNights),
    /** أيام فجوة إلغاء مستبعدة من التفكيك والملخص معاً. */
    val excludedHotelDays: Set<String> = emptySet()
)
