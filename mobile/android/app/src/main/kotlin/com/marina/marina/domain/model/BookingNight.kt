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
    val localUuid: String = ""
) : Parcelable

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

