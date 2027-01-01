package com.marina.marina.domain.model

import android.os.Parcelable
import kotlinx.parcelize.Parcelize

@Parcelize
data class BookingNight(
    val id: Long = 0,
    val bookingLocalId: Long = 0,
    val hotelDayKey: String = "",
    val nightStart: String = "",
    val nightEnd: String = "",
    val nightlyRate: Double = 0.0,
    val sequence: Int = 0,
    val baseRate: Double = 0.0,
    val adjustment: Double = 0.0,
    val finalRate: Double = 0.0,
    val isProcessedByAutoFix: Boolean = false,
    val appliedAdjustmentUuid: String? = null,
    val appliedAdjustmentsJson: String? = null,
    val bookingUuidCache: String? = null,
    val serverBookingId: Int? = null,
    val localUuid: String = "",
    /**
     * أصل الصف كما في الكيان (`origin`): «cancelled-gap» قبر يوم
     * كان الحجز فيه ملغياً ثم أُعيد تفعيله — يوم مستبعد من كل
     * حساب، لا ليلة مفوترة ولا تُحيا بإعادة بناء. حمله في نموذج
     * المجال هو عقد الحساب الواحد: كل محرك يقرأ الأيام المستبعدة
     * من الليالي نفسها بدل ترقيع مستدعٍ يصفّي breakdown بعده.
     */
    val origin: String = "local",
    /** طابع حذف الصف (ثوانٍ) — قبر الفجوة يصل المحركات بهذا و[origin]. */
    val deletedAt: Long? = null
) : Parcelable {

    /** يوم فجوة إلغاء مستبعد من الفوترة ولو وصل حياً شاذاً بمزامنة. */
    val isCancelledGap: Boolean get() = origin == CANCELLED_GAP_ORIGIN

    /** ليلة حية مفوترة: غير محذوفة وليست يوم فجوة إلغاء. */
    val isBillable: Boolean get() = deletedAt == null && !isCancelledGap

    companion object {
        /** وسم origin لقبور أيام فجوة الإلغاء — يسافر في outbox ويحترمه المستقبِل. */
        const val CANCELLED_GAP_ORIGIN = "cancelled-gap"
    }
}

/** مفتاح يوم فندقي بأرقام إنجليزية دائماً (مخزّن إرثي عربي الأرقام يُطبَّع). */
fun normalizedHotelDayKey(raw: String): String = buildString(raw.length) {
    for (ch in raw.trim()) {
        append(
            when (ch) {
                in '٠'..'٩' -> '0' + (ch - '٠')
                in '۰'..'۹' -> '0' + (ch - '۰')
                else -> ch
            }
        )
    }
}

/**
 * أيام فجوة الإلغاء المستبعدة من دفتر ليالٍ — العقد الواحد الذي
 * يستهلكه BookingFinancials ومحرك الحساب التفصيلي والتسوية وشاشة
 * الدفع: دخول 2026-01-01 بسعر 100 وإلغاء 2026-01-03 وإعادة تفعيل
 * 2026-01-06 يعطي مستحق 400 (Jan1..Jan3 + Jan6) لا 600.
 */
fun List<BookingNight>.cancelledGapDays(): Set<String> =
    filter { it.isCancelledGap }
        .map { normalizedHotelDayKey(it.hotelDayKey) }
        .filter { it.isNotEmpty() }
        .toSet()

/** الليالي الحية المفوترة وحدها من دفتر قد يحمل قبور فجوة. */
fun List<BookingNight>.billableNights(): List<BookingNight> =
    filter { it.isBillable }

@Parcelize
data class BookingPriceAdjustment(
    val id: Long = 0,
    val bookingLocalUuid: String = "",
    val bookingLocalId: Long? = null,
    /** UUID الحجز الأب العالمي (D1 booking_price_adjustments.booking_uuid من هجرة 0005). */
    val bookingUuid: String? = null,
    val roomNumber: String? = null,
    val amount: Double = 0.0,
    val effectiveHotelDay: String = "",
    val endHotelDay: String? = null,
    val isActive: Boolean = true,
    val reason: String? = null,
    /**
     * نظير Dart `AdjustmentType` (0=discount, 1=surcharge) —
     * كانت مفقودة من النموذج النقي فتُصفَّر عند كل حفظ (انظر تقرير
     * التدقيق: fully-matched عند DB، ضائعة عند mapper). أُضيفت هنا
     * لأن مسار «التفاوض على سعر الغرفة» يحتاجها لفحص السقف المجمّع.
     */
    val adjustmentType: Int? = null,
    /** نظير Dart `AdjustmentMode` ("per_night" / "total"). */
    val adjustmentMode: String? = null,
    val appliedBy: String? = null,
    val appliedAt: Long? = null,
    val localUuid: String = ""
) : Parcelable

@Parcelize
data class HotelDayLedger(
    val id: Long = 0,
    val hotelDayKey: String = "",
    val totalIncome: Double = 0.0,
    val totalExpenses: Double = 0.0,
    val pendingBalances: Double = 0.0,
    val occupancyRate: Double = 0.0,
    val status: String = "draft",
    val localUuid: String = ""
) : Parcelable

/**
 * Per-night rate breakdown with adjustments applied.
 * Mirrors Flutter `NightlyBreakdown` (lib/services/enhanced_booking_calculation_service.dart).
 */
@Parcelize
data class NightlyBreakdown(
    val hotelDayKey: String = "",
    val nightStart: String = "",
    val nightEnd: String = "",
    val baseRate: Double = 0.0,
    val adjustmentAmount: Double = 0.0,
    val finalRate: Double = 0.0,
    val appliedAdjustments: List<AppliedAdjustment> = emptyList(),
    /** false = ليلة ماضية بلا أساس مخزن؛ سعرها الحالي تقدير معلّم. */
    val baseKnown: Boolean = true
) : Parcelable

@Parcelize
data class AppliedAdjustment(
    val uuid: String = "",
    val type: String = "",
    val amount: Double = 0.0,
    val reason: String? = null,
    val appliedBy: String? = null
) : Parcelable

