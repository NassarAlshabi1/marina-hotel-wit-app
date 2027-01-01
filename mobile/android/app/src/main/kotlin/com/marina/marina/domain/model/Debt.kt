package com.marina.marina.domain.model

import android.os.Parcelable
import kotlinx.parcelize.Parcelize

/** Pure business model for a debt — no Room/Gson/Android persistence concerns. */
@Parcelize
data class Debt(
    val id: Long = 0,
    val bookingLocalId: Long? = null,
    val guestName: String = "",
    val guestPhone: String? = null,
    val checkinDate: String = "",
    val checkoutDate: String = "",
    val dateRecorded: String = "",
    val debtReason: String = "",
    val totalAmount: Double = 0.0,
    val paidAmount: Double = 0.0,
    val remainingAmount: Double = 0.0,
    val paymentDate: String = "",
    val isSettled: Boolean = false,
    val note: String? = null,
    /** رهن (pledge) — Dart debts_list l.522-549 renders the pledge box. */
    val pledge: String? = null,
    val pledgeType: String? = null,
    val hotelDayOpened: String? = null,
    val hotelDayClosed: String? = null,
    val isFromAutoFix: Boolean = false,
    val settlementConfirmed: Boolean = false,
    /** معرّف الدين العالمي (D1 debt_uuid) — يُحمل من السحابة ولا يُشتق محلياً. */
    val debtUuid: String? = null,
    /** ذاكرة UUID الحجز الأب (D1 booking_uuid_cache) — مفتاح الربط العابر للأجهزة. */
    val bookingUuidCache: String? = null,
    val localUuid: String = "",
    val serverId: Int? = null,
    val createdAt: Long = 0,
    val updatedAt: Long = 0,
    val deletedAt: Long? = null,
    val version: Int = 1
) : Parcelable

/** بادئة سبب الدين التلقائي من متبقي إقامة — علامة تمييزه عن الدين اليدوي. */
const val AUTO_REMAINING_DEBT_REASON_PREFIX = "مبلغ متبقي من إقامة"

/** دين أنشئ تلقائياً من متبقي حجز (قابل لمنع التكرار وربط السداد بالدفعات). */
val Debt.isAutoRemainingDebt: Boolean
    get() = debtReason.startsWith(AUTO_REMAINING_DEBT_REASON_PREFIX)

/** بادئة سبب الدين اليدوي المنشأ من متبقي حجز (شاشة إنشاء دين من حجز). */
const val MANUAL_BOOKING_DEBT_REASON_PREFIX = "دين من حجز"

/**
 * دين متبقي حجز تلقائياً كان أو يدوياً من الحجز: دفعة الحجز
 * تسدده FIFO، ووجوده يمنع إنشاء دين متبقٍّ مكرر فوقه.
 */
val Debt.isBookingRemainingDebt: Boolean
    get() = isAutoRemainingDebt ||
        debtReason.startsWith(MANUAL_BOOKING_DEBT_REASON_PREFIX)
