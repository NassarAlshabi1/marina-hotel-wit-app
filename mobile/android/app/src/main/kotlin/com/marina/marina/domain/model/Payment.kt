package com.marina.marina.domain.model

import android.os.Parcelable
import kotlinx.parcelize.Parcelize

enum class PaymentMethod(val displayName: String, val displayNameAr: String) {
    CASH("Cash", "نقدي"),
    CARD("Card", "بطاقة ائتمانية"),
    TRANSFER("Transfer", "تحويل بنكي"),
    CHECK("Check", "شيك"),
    INSTALLMENT("Installment", "تقسيط");

    companion object {
        fun fromString(name: String): PaymentMethod =
            values().find { it.name == name } ?: CASH
    }
}

enum class PaymentStatus(val displayName: String, val displayNameAr: String) {
    PENDING("Pending", "في الانتظار"),
    COMPLETED("Completed", "مكتمل"),
    FAILED("Failed", "فشل"),
    REFUNDED("Refunded", "مسترد");

    companion object {
        fun fromString(name: String): PaymentStatus =
            values().find { it.name == name } ?: PENDING
    }
}

/** Pure business model for a payment — no Room/Gson/Android persistence concerns. */
@Parcelize
data class Payment(
    val id: Long = 0,
    val bookingLocalId: Long? = null,
    /** رابط الحجز العابر للأجهزة (booking_uuid_cache) — حلّ الدفعة لحجزها
     *  عند غياب الربط المحلي (نظير Dart l.182-216 في payments_report). */
    val bookingUuidCache: String? = null,
    val roomNumber: String? = null,
    val amount: Double = 0.0,
    val paymentDate: String = "",
    val paymentMethod: String = "",
    val revenueType: String = "",
    val notes: String? = null,
    val referenceNumber: String? = null,
    val hotelDayKey: String? = null,
    val isPendingBalance: Boolean = false,
    val isVoided: Boolean = false,
    val voidedAt: Long? = null,
    val voidedBy: String? = null,
    val voidReason: String? = null,
    val receivedByName: String? = null,
    val receivedByUserId: Long? = null,
    val receivedByUserUuid: String? = null,
    val receivedSessionUuid: String? = null,
    val receivedByCloudId: String? = null,
    val localUuid: String = "",
    val serverId: Int? = null,
    val createdAt: Long = 0,
    val updatedAt: Long = 0,
    val deletedAt: Long? = null,
    val version: Int = 1,
    val linkedDebtUuid: String? = null
) : Parcelable

/**
 * إلغاء صريح أو علامة إلغاء وصلت قبل علم `is_voided` (تصحيح D1/سحب جزئي):
 * لا تدخل مدفوعات اليوم ولا العجز ولا استلامات اليوم.
 */
val Payment.isVoidedOrMarked: Boolean
    get() = isVoided || (voidedAt ?: 0L) > 0L || !voidReason.isNullOrBlank()

/** رد رصيد دائن عند مغادرة؛ الصحيح منه يبقى محسوبًا ما دام الحجز مغادرًا. */
val Payment.isCheckoutRefund: Boolean
    get() = referenceNumber?.trim()?.startsWith("CHECKOUT_REFUND") == true
