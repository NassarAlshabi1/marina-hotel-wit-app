package com.marina.marina.domain.repository

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.util.StatusUtils
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

interface BookingsRepository {
    fun getAll(): Flow<List<Booking>>

    /**
     * الحجوزات النشطة فقط لشاشة المالية (بند 7/16) بمسند
     * StatusUtils.isBookingActive. الافتراضي يصفّي getAll حرفياً؛
     * التنفيذ الحقيقي مرشّحو DAO ثم نفس المسند.
     */
    fun watchActive(): Flow<List<Booking>> =
        getAll().map { bookings -> bookings.filter { StatusUtils.isBookingActive(it.status) } }
    fun watchById(id: Long): Flow<Booking?> = getAll().map { rows -> rows.firstOrNull { it.id == id } }
    suspend fun getById(id: Long): Booking?
    suspend fun insert(booking: Booking): Long
    suspend fun update(booking: Booking)

    /**
     * Dart derived-fields refresh with `enqueueOutbox:false` — updates the
     * booking row (cached financials) WITHOUT enqueueing an outbox change.
     * Used by the payment screen's display-only refresh.
     */
    suspend fun updateComputedFields(booking: Booking)
    suspend fun checkout(id: Long, status: String, actualCheckout: String? = null)
    suspend fun softDelete(id: Long)

    /** Any active booking bound to a room (latest check-in wins), or null. */
    suspend fun getActiveBookingForRoom(roomNumber: String): Booking?
}
