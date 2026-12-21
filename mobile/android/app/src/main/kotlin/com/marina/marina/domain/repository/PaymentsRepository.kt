package com.marina.marina.domain.repository

import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.PaymentUserHotelDaySummary
import com.marina.marina.domain.util.HotelTimeEngine
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

interface PaymentsRepository {
    fun getAll(): Flow<List<Payment>>

    /**
     * مدفوعات يوم فندقي واحد لشاشة المالية (بند 7/16): غير ملغاة
     * وغير معلّقة ومفتاح يومها المحسوم = [hotelDayKey]. الافتراضي
     * يصفّي getAll حرفياً (فيكس الاختبارات)؛ التنفيذ الحقيقي DAO مقيد.
     */
    fun watchByHotelDay(hotelDayKey: String): Flow<List<Payment>> =
        getAll().map { payments ->
            payments.filter {
                !it.isPendingBalance &&
                    HotelTimeEngine.resolvePaymentHotelDayKey(it.hotelDayKey, it.paymentDate) == hotelDayKey
            }
        }
    fun getByBooking(bookingId: Long): Flow<List<Payment>>
    fun getByBookingOrUuid(bookingId: Long, bookingUuid: String?): Flow<List<Payment>>
    suspend fun insert(payment: Payment): Long
    suspend fun update(payment: Payment)

    /** إلغاء دفعة محتسبة من اليوم الفندقي الحالي فقط (حدّ 14:01). */
    suspend fun void(id: Long, voidedBy: String, voidReason: String)

    /** Dart `PaymentsRepository.paymentsByBooking` — one-shot, excludes soft-deleted. */
    suspend fun getByBookingOnce(bookingId: Long): List<Payment>

    /** Dart `watchAll().first()` parity — includes voided rows. */
    suspend fun getAllIncludingVoidedOnce(): List<Payment>

    /** Dart `watchAll()` — live stream including voided rows (Payments main hub). */
    fun getAllIncludingVoided(): Flow<List<Payment>>

    /**
     * Canonical report query (Dart `listFilteredByHotelDay`). [fromHotelDay] /
     * [toHotelDay] are `yyyy-MM-dd` hotel-day keys computed with the Dart
     * "+1 second" rule by callers.
     */
    suspend fun listFilteredByHotelDay(
        fromHotelDay: String?,
        toHotelDay: String?,
        roomNumber: String? = null,
        excludeVoided: Boolean = true,
        excludePendingBalance: Boolean = true
    ): List<Payment>

    /**
     * Dart `paymentsRepo.delete(id, voidReason)` — لا حذف للمدفوعات:
     * يؤدي void (isVoided + voidedBy/voidReason) بدل tombstone، ومقيّد
     * بالدور (admin/manager/supervisor) — يرمي [IllegalStateException]
     * لغير المخوّلين.
     */
    suspend fun softDelete(
        id: Long,
        voidReason: String = "إلغاء من واجهة التطبيق",
        // true فقط لحسم المعلّقة الإرثية يدوياً؛ الإلغاء العادي
        // لليوم الفندقي الحالي فقط ويرفض المعلّقة حتى تُحسم، بينما
        // حسم المعلّقة الصريح قرار مستقل لا يخضع لقيد اليوم.
        allowPendingResolution: Boolean = false,
        // استثناء مسمّى نظير Dart
        // `allowOutsideCurrentHotelDayForBookingDeletion`: حذف
        // حجز/ضيف كاملاً يلغي دفعاته مهما كان يومها الفندقي
        // (ومعلّقتها معه، إذ لا حجز يبقى لحسمها عليه). لا يُمرَّر
        // من أي مسار إلغاء عادي، وبوابة canVoidPayments تبقى.
        allowOutsideCurrentHotelDayForBookingDeletion: Boolean = false
    )

    /**
     * حسم يدوي لدفعة معلّقة (`is_pending_balance`) بتأكيدها مدفوعة:
     * قرار المالك أن المعلّقة الإرثية تبقى مستبعدة من المدفوع
     * والرصيد والصندوق والتقارير حتى تُحسم يدوياً — فلا احتساب
     * تلقائي أبداً. ببوابة [com.marina.marina.domain.model.AuthUser.canVoidPayments]
     * نفسها (حسم مالي حساس)، ويرمي [IllegalStateException] لغير
     * المخوّل. لا-عمل إن لم تكن الدفعة معلّقة/كانت ملغاة.
     */
    suspend fun confirmPendingBalance(id: Long)

    /**
     * Live total of non-voided payments for the given hotel day
     * (`yyyy-MM-dd` key). Feeds the Dashboard "مدفوعات اليوم" card.
     */
    fun watchTotalByHotelDayKey(hotelDayKey: String): Flow<Double>

    /**
     * Live total received by the current user within the active payment
     * session. Feeds the Dashboard "إجمالي استلاماتي خلال النوبة" card.
     * Emits 0 when no session is active.
     */
    fun watchTotalByCurrentPaymentSession(): Flow<Double>

    /**
     * Per-user receipt summaries for the given hotel day: every receiver
     * (exclusions are null for the Dashboard card), counted payments only.
     * Feeds the Dashboard "استلامات المستخدمين" card.
     */
    fun watchPaymentUserHotelDaySummaries(
        hotelDayKey: String,
        excludedUserId: Long?,
        excludedUserName: String?,
        excludedUserCloudId: String?
    ): Flow<List<PaymentUserHotelDaySummary>>
}
