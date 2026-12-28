package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.AuditLogsDao
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.PriceAdjustmentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.local.entity.AuditLogEntity
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.PriceAdjustmentEntity
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton

/** معاينة أثر تغيير سعر غرفة على الحجوزات النشطة (نظير Dart). */
data class RoomPriceChangePreview(
    val roomNumber: String,
    val effectiveHotelDay: String,
    val bookingsAffected: Int,
    val totalNightsAffected: Int,
    val totalOldAmount: Long,
    val totalNewAmount: Long
) {
    val totalDifference: Long get() = totalNewAmount - totalOldAmount
}

data class RoomPriceAdjustmentResult(
    val success: Boolean,
    val error: String? = null,
    val adjustmentUuid: String? = null,
    val bookingsAffected: Int = 0,
    val nightsUpdated: Int = 0,
    val auditEntries: List<String> = emptyList()
)

/**
 * تغيير سعر غرفة مع سجل `price_adjustments` متزامن — نظير
 * `PriceAdjustmentService` في Dart، كان غائباً في Kotlin فلا
 * يُنشأ السجل ولا يُرفع ولا يُقرأ عند الحساب.
 *
 * ذرّية: السجل + سعر الغرفة + outbox الطرفين + إعادة حساب
 * الحجوزات النشطة (لياليها وإجمالياتها تُرفع بعلامة تعديل
 * السعر) + التدقيق، كلها في معاملة واحدة.
 */
@Singleton
class RoomPriceAdjustmentService @Inject constructor(
    private val db: AppDatabase,
    private val roomsDao: RoomsDao,
    private val bookingsDao: BookingsDao,
    private val nightsDao: BookingNightsDao,
    private val priceAdjustmentsDao: PriceAdjustmentsDao,
    private val auditLogsDao: AuditLogsDao,
    private val derivedRefresh: BookingDerivedRefreshService,
    private val outboxRepository: OutboxRepository
) {

    suspend fun previewPriceChange(
        roomNumber: String,
        newPrice: Double,
        effectiveFromMillis: Long = System.currentTimeMillis()
    ): RoomPriceChangePreview {
        val effectiveHotelDay = HotelTimeEngine.hotelDayKey(effectiveFromMillis)
        val wholeNew = CurrencyFormatter.truncate(newPrice)
        var bookingsAffected = 0
        var totalNights = 0
        var totalOld = 0L
        var totalNew = 0L
        for (booking in activeBookingsForRoom(roomNumber)) {
            val nights = nightsDao
                .getByBookingOrUuid(booking.id, booking.localUuid.ifBlank { null })
                .filter { it.deletedAt == null && it.hotelDayKey >= effectiveHotelDay }
            if (nights.isEmpty()) continue
            bookingsAffected++
            totalNights += nights.size
            totalOld += nights.sumOf { CurrencyFormatter.truncate(it.nightlyRate).toLong() }
            val adjusted = if (booking.discount > 0 && booking.discountType != "total") {
                (wholeNew - CurrencyFormatter.truncate(booking.discount))
                    .coerceIn(0.0, wholeNew)
            } else {
                wholeNew
            }
            totalNew += adjusted.toLong() * nights.size
        }
        return RoomPriceChangePreview(
            roomNumber = roomNumber,
            effectiveHotelDay = effectiveHotelDay,
            bookingsAffected = bookingsAffected,
            totalNightsAffected = totalNights,
            totalOldAmount = totalOld,
            totalNewAmount = totalNew
        )
    }

    suspend fun applyRoomPriceChange(
        roomNumber: String,
        oldPrice: Double,
        newPrice: Double,
        appliedBy: String,
        reason: String? = null,
        effectiveFromMillis: Long = System.currentTimeMillis()
    ): RoomPriceAdjustmentResult = db.withTransaction {
        val room = roomsDao.getByNumber(roomNumber)
            ?: return@withTransaction RoomPriceAdjustmentResult(
                success = false,
                error = "الغرفة غير موجودة: $roomNumber"
            )
        val now = SyncEpochs.nowSeconds()
        val nowIso = HotelTimeEngine.formatIso(System.currentTimeMillis())
        val effectiveHotelDay = HotelTimeEngine.hotelDayKey(effectiveFromMillis)
        val wholeOld = CurrencyFormatter.truncate(oldPrice)
        val wholeNew = CurrencyFormatter.truncate(newPrice)

        check(room.localUuid.isNotBlank()) { "الغرفة بلا معرّف UUID: $roomNumber" }
        val adjustmentUuid = UUID.randomUUID().toString()
        val adjustment = PriceAdjustmentEntity(
            targetType = "room",
            targetUuid = room.localUuid,
            adjustmentType = "price_change",
            previousValue = wholeOld,
            newValue = wholeNew,
            reason = reason,
            effectiveDate = HotelTimeEngine.formatIso(effectiveFromMillis),
            appliedBy = appliedBy,
            hotelDayKey = effectiveHotelDay,
            isReversed = false,
            localUuid = adjustmentUuid,
            createdAt = now,
            updatedAt = now,
            lastModified = now,
            createdAtIso = nowIso,
            updatedAtIso = nowIso,
            createdAtEpoch = now,
            lastModifiedEpoch = now,
            version = 1,
            origin = "local"
        )
        val adjustmentId = priceAdjustmentsDao.insert(adjustment)
        outboxRepository.enqueueObject(
            "price_adjustments", "insert", adjustmentUuid,
            adjustment.copy(id = adjustmentId)
        )

        val savedRoom = room.copy(
            price = wholeNew,
            updatedAt = now,
            lastModified = now,
            lastModifiedEpoch = now,
            version = room.version + 1
        )
        roomsDao.update(savedRoom)
        outboxRepository.enqueueObject(
            "rooms", "update", savedRoom.localUuid, savedRoom, baseObject = room
        )

        var bookingsAffected = 0
        var nightsUpdated = 0
        val auditEntries = mutableListOf<String>()
        for (booking in activeBookingsForRoom(roomNumber)) {
            val nightsBefore = nightsDao
                .getByBookingOrUuid(booking.id, booking.localUuid.ifBlank { null })
                .filter { it.deletedAt == null && it.hotelDayKey >= effectiveHotelDay }
            val oldTotal = nightsBefore.sumOf {
                CurrencyFormatter.truncate(it.nightlyRate).toLong()
            }
            derivedRefresh.refreshForBookingId(
                booking.id,
                forceRebuild = true,
                enqueueOutbox = true,
                uploadBookingTotals = true
            )
            val nightsAfter = nightsDao
                .getByBookingOrUuid(booking.id, booking.localUuid.ifBlank { null })
                .filter { it.deletedAt == null && it.hotelDayKey >= effectiveHotelDay }
            val newTotal = nightsAfter.sumOf {
                CurrencyFormatter.truncate(it.nightlyRate).toLong()
            }
            if (nightsBefore.isNotEmpty() && oldTotal != newTotal) {
                bookingsAffected++
                nightsUpdated += nightsBefore.size
                auditEntries +=
                    "حجز ${booking.guestName}: $oldTotal → $newTotal (${nightsBefore.size} ليلة)"
            }
        }

        for (entry in auditEntries) {
            createAuditLog(adjustmentUuid, entry, appliedBy, now, nowIso)
        }

        RoomPriceAdjustmentResult(
            success = true,
            adjustmentUuid = adjustmentUuid,
            bookingsAffected = bookingsAffected,
            nightsUpdated = nightsUpdated,
            auditEntries = auditEntries
        )
    }

    /** سجلات غرفة واحدة، الأحدث أولاً (نظير Dart). */
    suspend fun getAdjustmentsForRoom(roomUuid: String): List<PriceAdjustmentEntity> =
        priceAdjustmentsDao.getByTarget("room", roomUuid)

    /** سجلات نطاق أيام فندقية شامل الطرفين (نظير Dart). */
    suspend fun getAdjustmentsInDateRange(
        startHotelDay: String,
        endHotelDay: String
    ): List<PriceAdjustmentEntity> =
        priceAdjustmentsDao.getByHotelDayRange(startHotelDay, endHotelDay)

    private suspend fun activeBookingsForRoom(roomNumber: String): List<BookingEntity> =
        bookingsDao.getAllOnce().filter { booking ->
            booking.roomNumber == roomNumber &&
                booking.deletedAt == null &&
                booking.actualCheckout.isNullOrBlank() &&
                StatusUtils.isBookingActive(booking.status)
        }

    private suspend fun createAuditLog(
        entityUuid: String,
        details: String,
        performedBy: String,
        now: Long,
        nowIso: String
    ) {
        val auditUuid = UUID.randomUUID().toString()
        val entity = AuditLogEntity(
            operationType = "price_adjustment_applied",
            action = "price_adjustment_applied",
            entityType = "booking_nights",
            entityUuid = entityUuid,
            newState = details,
            performedBy = performedBy,
            hotelDayKey = HotelTimeEngine.hotelDayKey(System.currentTimeMillis()),
            timestamp = now,
            timestampIso = nowIso,
            isFinancial = true,
            localUuid = auditUuid,
            createdAt = now,
            updatedAt = now,
            lastModified = now,
            createdAtIso = nowIso,
            updatedAtIso = nowIso,
            createdAtEpoch = now,
            lastModifiedEpoch = now,
            version = 1,
            origin = "local"
        )
        val id = auditLogsDao.insert(entity)
        outboxRepository.enqueueObject(
            "audit_logs", "insert", auditUuid, entity.copy(id = id)
        )
    }
}
