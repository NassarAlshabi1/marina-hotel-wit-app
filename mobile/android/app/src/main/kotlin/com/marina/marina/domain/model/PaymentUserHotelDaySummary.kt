package com.marina.marina.domain.model

import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine

/**
 * One row of the Dashboard "استلامات المستخدمين" card: everything one
 * receiver took during the current hotel day (14:01 Asia/Aden boundary).
 */
data class PaymentUserHotelDaySummary(
    val userId: Long?,
    val userName: String,
    val totalAmount: Double,
    val paymentCount: Int
)

/**
 * Aggregates counted receipts per receiver for [hotelDayKey].
 *
 * Identity is UUID-first per the owner's sync principle:
 * `received_by_user_uuid`, then the cloud id (the same app_users UUID on
 * locally created rows), then the legacy numeric id, then the recorded
 * name. A synced payment whose receiver is known only by UUID/name (no
 * local numeric id on this device) is therefore still shown, and the same
 * synced user never splits into two rows across devices. Voided and
 * pending-balance payments never count; legacy rows without a stored
 * hotel-day key resolve through the exact 14:01 boundary, not the
 * calendar date. Amounts are whole riyals.
 */
fun paymentUserHotelDaySummaries(
    payments: List<Payment>,
    hotelDayKey: String,
    excludedUserId: Long? = null,
    excludedUserName: String? = null,
    excludedUserCloudId: String? = null
): List<PaymentUserHotelDaySummary> {
    val counted = payments.filter { payment ->
        !payment.isVoidedOrMarked && !payment.isPendingBalance && payment.deletedAt == null &&
            HotelTimeEngine.resolvePaymentHotelDayKey(payment.hotelDayKey, payment.paymentDate) ==
            hotelDayKey
    }
    return counted
        .groupBy { payment ->
            val uuid = payment.receivedByUserUuid?.trim()?.takeIf { it.isNotEmpty() }
            val cloudId = payment.receivedByCloudId?.trim()?.takeIf { it.isNotEmpty() }
            when {
                uuid != null -> "uuid:$uuid"
                cloudId != null -> "uuid:$cloudId"
                payment.receivedByUserId != null -> "legacy:${payment.receivedByUserId}"
                else -> "name:${payment.receivedByName?.trim().orEmpty()}"
            }
        }
        .values
        .filter { rows ->
            val stableId = rows.firstNotNullOfOrNull {
                it.receivedByUserUuid?.trim()?.takeIf { v -> v.isNotEmpty() }
                    ?: it.receivedByCloudId?.trim()?.takeIf { v -> v.isNotEmpty() }
            }
            when {
                excludedUserCloudId != null && stableId == excludedUserCloudId -> false
                stableId != null -> true
                excludedUserId != null &&
                    rows.any { it.receivedByUserId == excludedUserId } -> false
                excludedUserName != null &&
                    rows.any { it.receivedByName?.trim() == excludedUserName } -> false
                else -> true
            }
        }
        .map { rows ->
            PaymentUserHotelDaySummary(
                userId = rows.firstNotNullOfOrNull { it.receivedByUserId },
                userName = rows
                    .sortedByDescending { it.paymentDate }
                    .firstNotNullOfOrNull { it.receivedByName?.trim()?.takeIf { n -> n.isNotEmpty() } }
                    ?: "مستخدم غير معروف",
                totalAmount = CurrencyFormatter.truncate(rows.sumOf { it.amount }),
                paymentCount = rows.size
            )
        }
        .sortedWith(
            compareByDescending<PaymentUserHotelDaySummary> { it.totalAmount }
                .thenBy { it.userName }
        )
}
