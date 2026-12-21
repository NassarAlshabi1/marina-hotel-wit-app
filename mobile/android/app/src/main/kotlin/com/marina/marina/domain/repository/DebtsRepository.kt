package com.marina.marina.domain.repository

import com.marina.marina.domain.model.Debt
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

interface DebtsRepository {
    fun getUnsettled(): Flow<List<Debt>>
    fun getAll(): Flow<List<Debt>>
    fun getByBooking(bookingId: Long): Flow<List<Debt>> =
        getAll().map { rows -> rows.filter { it.bookingLocalId == bookingId } }
    /** ديون حجز باتحاد الربطين متدفقة — لا مراقبة للجدول كله. */
    fun watchByBooking(bookingId: Long): Flow<List<Debt>> = getByBooking(bookingId)
    suspend fun getById(id: Long): Debt?
    suspend fun insert(debt: Debt): Long

    /** ديون حجز باتحاد الربطين، الأقدم أولاً (لمنع التكرار وتوزيع السداد). */
    suspend fun getByBookingOnce(bookingId: Long, bookingUuid: String?): List<Debt>

    /**
     * إنشاء دين من متبقي حجز بلا تكرار: إن غطّى دين تلقائي غير مسدد
     * المتبقي كله لا يُنشأ جديد، وإن غطّى جزءاً يُنشأ بالفرق فقط —
     * داخل معاملة واحدة فلا سباق بين الفحص والإدراج.
     */
    suspend fun insertFromRemaining(template: Debt, bookingRemaining: Double): DebtFromRemainingResult
    suspend fun update(debt: Debt)
    suspend fun markSettled(id: Long, paidAmount: Double)
    suspend fun softDelete(id: Long)
}

/** نتيجة إنشاء دين من متبقٍّ: المنشأ الآن وما كان مغطى بدين قائم. */
data class DebtFromRemainingResult(
    val createdAmount: Double,
    val alreadyCoveredAmount: Double
) {
    val created: Boolean get() = createdAmount > 0
}
