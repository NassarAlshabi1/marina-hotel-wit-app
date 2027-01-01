package com.marina.marina.domain.repository

import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.HotelDayLedger
import kotlinx.coroutines.flow.Flow

interface BookingNightsRepository {
    /**
     * دفتر حساب الحجز: ليالٍ حية مفوترة + قبور أيام فجوة إلغاء
     * موسومة (origin=cancelled-gap) تحمل عقد الاستبعاد لكل محرك
     * وشاشة دفع. قبور الحذف العادي لا تصل.
     */
    suspend fun getByBooking(bookingId: Long): List<BookingNight>
    suspend fun replaceNights(bookingId: Long, nights: List<BookingNight>)
    suspend fun getActiveAdjustments(bookingUuid: String): List<BookingPriceAdjustment>
    suspend fun upsertAdjustment(adjustment: BookingPriceAdjustment): Long
    suspend fun deactivateAdjustment(id: Long)
    /** تعديل مبلغ تعديل نشط بهويته UUID؛ يعيد معرّف الحجز لإعادة الحساب. */
    suspend fun updateAdjustmentAmount(localUuid: String, amount: Double): Long
    /** إلغاء تعديل نشط بتعطيله بهويته UUID؛ يعيد معرّف الحجز. */
    suspend fun deactivateAdjustmentByUuid(localUuid: String, cancelledBy: String?): Long
    /** تعديل كامل لتعديل سعر نشط: مبلغ/نطاق/نوع/نمط/سبب؛ يعيد معرّف الحجز. */
    suspend fun updateAdjustment(
        localUuid: String,
        amount: Double,
        effectiveHotelDay: String,
        endHotelDay: String?,
        adjustmentType: Int,
        adjustmentMode: String,
        reason: String?
    ): Long
    /**
     * حذف ناعم شامل لتعديلات سعر وليالي حجز محذوف، مع tombstone
     * outbox لكل صف حي — لا بيانات يتيمة نشطة بعد حذف الحجز.
     */
    suspend fun softDeleteAdjustmentsAndNightsForBooking(
        bookingId: Long,
        bookingUuid: String?
    )
    fun watchLedger(): Flow<List<HotelDayLedger>>
    suspend fun upsertLedger(entry: HotelDayLedger)
}
