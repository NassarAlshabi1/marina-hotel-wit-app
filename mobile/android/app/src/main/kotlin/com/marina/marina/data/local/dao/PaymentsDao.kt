package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.PaymentEntity
import kotlinx.coroutines.flow.Flow

@Dao
interface PaymentsDao {
    @Query("SELECT * FROM payments WHERE deleted_at IS NULL AND is_voided = 0 ORDER BY payment_date DESC")
    fun getAll(): Flow<List<PaymentEntity>>

    @Query("SELECT * FROM payments WHERE deleted_at IS NULL AND is_voided = 0 ORDER BY payment_date DESC")
    suspend fun getAllOnce(): List<PaymentEntity>

    /** Dart `PaymentsDao.watchAll()` parity — includes voided rows. */
    @Query("SELECT * FROM payments WHERE deleted_at IS NULL ORDER BY payment_date DESC")
    suspend fun getAllIncludingVoided(): List<PaymentEntity>

    /** Dart `watchAll()` — live variant including voided rows. */
    @Query("SELECT * FROM payments WHERE deleted_at IS NULL ORDER BY payment_date DESC")
    fun watchAllIncludingVoided(): Flow<List<PaymentEntity>>

    /**
     * Canonical report query, ported 1:1 from the Dart
     * `PaymentsDao.listFilteredByHotelDay` (payments_dao.dart:194-245):
     * hotel-day range on `hotel_day_key`; legacy timestamps use a one-day
     * lower and two-day upper calendar cushion, then the repository resolves
     * their exact hotel-day keys.
     */
    @Query(
        """
        SELECT * FROM payments
        WHERE deleted_at IS NULL
          AND (:excludeVoided = 0 OR is_voided = 0)
          AND (:excludePendingBalance = 0 OR is_pending_balance = 0)
          AND (:fromHotelDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) >= :fromHotelDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = '' AND
                   (payment_date >= date(:fromHotelDay, '-1 day')
                    OR payment_date NOT GLOB '????-??-??*')))
          AND (:toHotelDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <= :toHotelDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = '' AND
                   (:toHotelDayExclusive IS NULL
                    OR payment_date < :toHotelDayExclusive
                    OR payment_date NOT GLOB '????-??-??*')))
          AND (:roomNumber IS NULL OR room_number = :roomNumber)
        ORDER BY payment_date DESC
        """
    )
    suspend fun listFilteredByHotelDay(
        fromHotelDay: String?,
        toHotelDay: String?,
        toHotelDayExclusive: String?,
        roomNumber: String?,
        excludeVoided: Boolean,
        excludePendingBalance: Boolean
    ): List<PaymentEntity>

    @Query("SELECT * FROM payments WHERE id = :id AND deleted_at IS NULL")
    suspend fun getById(id: Long): PaymentEntity?

    /**
     * اتحاد الربطين (booking_local_id | booking_uuid_cache لحجز :bookingId):
     * شاشة الدفع تقرأ بالمعرف المحلي وحده فكانت دفعة عبر جهاز آخر تحمل
     * UUID فقط تختفي عنها. التوقيع كما هو فلا ينكسر مستدعٍ.
     */
    @Query(
        "SELECT * FROM payments WHERE deleted_at IS NULL AND " +
            "(booking_local_id = :bookingId OR booking_uuid_cache = " +
            "(SELECT local_uuid FROM bookings WHERE id = :bookingId " +
            "AND local_uuid IS NOT NULL AND local_uuid <> '')) " +
            "ORDER BY payment_date DESC"
    )
    fun getByBooking(bookingId: Long): Flow<List<PaymentEntity>>

    @Query(
        "SELECT * FROM payments WHERE deleted_at IS NULL AND " +
            "(booking_local_id = :bookingId OR " +
            "(:bookingUuid IS NOT NULL AND :bookingUuid != '' AND booking_uuid_cache = :bookingUuid)) " +
            "ORDER BY payment_date DESC"
    )
    fun getByBookingOrUuid(bookingId: Long, bookingUuid: String?): Flow<List<PaymentEntity>>

    /** نفس [getByBooking] (اتحاد id/UUID) بلا تدفق. */
    @Query(
        "SELECT * FROM payments WHERE deleted_at IS NULL AND " +
            "(booking_local_id = :bookingId OR booking_uuid_cache = " +
            "(SELECT local_uuid FROM bookings WHERE id = :bookingId " +
            "AND local_uuid IS NOT NULL AND local_uuid <> '')) " +
            "ORDER BY payment_date DESC"
    )
    suspend fun getByBookingOnce(bookingId: Long): List<PaymentEntity>

    /**
     * نظير استعلام Dart `totalPaymentsForBooking`: الدفعات المرتبطة بالحجز
     * بـ (booking_local_id | booking_uuid_cache) — دفعة عبر جهاز آخر قد تحمل
     * معرّف UUID فقط قبل حلّ الربط المحلي.
     */
    @Query(
        "SELECT * FROM payments WHERE deleted_at IS NULL AND " +
            "(booking_local_id = :bookingId OR " +
            "(:bookingUuid IS NOT NULL AND :bookingUuid != '' AND booking_uuid_cache = :bookingUuid)) " +
            "ORDER BY payment_date DESC"
    )
    suspend fun getByBookingOrUuidOnce(bookingId: Long, bookingUuid: String?): List<PaymentEntity>

    /** دفعة واحدة لدفعات حجوزات كثيرة (تقارير/Telegram) بدل استعلام لكل حجز. */
    @Query(
        "SELECT * FROM payments WHERE deleted_at IS NULL AND " +
            "(booking_local_id IN (:bookingIds) OR " +
            "booking_uuid_cache IN (:bookingUuids)) " +
            "ORDER BY payment_date DESC"
    )
    suspend fun getByBookingsOrUuidsOnce(
        bookingIds: List<Long>,
        bookingUuids: List<String>
    ): List<PaymentEntity>

    @Query("SELECT * FROM payments WHERE room_number = :roomNumber AND deleted_at IS NULL ORDER BY payment_date DESC")
    fun getByRoom(roomNumber: String): Flow<List<PaymentEntity>>

    /**
     * إدراج صارم (ABORT) لا REPLACE: إعادة إدراج بنفس الهوية (id أو
     * local_uuid الفريد) كانت تمحو الدفعة الأصلية صامتاً. التعارض
     * يرمي الآن فيفشل المسار مغلقاً؛ المستدعون يتحققون من الهوية
     * قبل الإدراج (تكرار بنفس UUID = إعادة آمنة بلا كتابة ثانية).
     */
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(payment: PaymentEntity): Long

    @Update
    suspend fun update(payment: PaymentEntity)

    @Query("UPDATE payments SET is_voided = 1, voided_at = :voidedAt, voided_by = :voidedBy, void_reason = :voidReason, is_immutable = 1, version = version + 1, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun voidPayment(id: Long, voidedAt: Long, voidedBy: String, voidReason: String, updatedAt: Long, lastModified: Long): Int

    @Query("UPDATE payments SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int
    @Query("SELECT * FROM payments WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): PaymentEntity?

    /** Linked local payments missing the portable booking identity. */
    @Query(
        "SELECT p.id AS id, p.local_uuid AS localUuid, b.local_uuid AS bookingUuid " +
            "FROM payments p JOIN bookings b ON b.id = p.booking_local_id " +
            "WHERE (p.booking_uuid_cache IS NULL OR p.booking_uuid_cache = '') " +
            "AND b.local_uuid IS NOT NULL AND b.local_uuid <> ''"
    )
    suspend fun listMissingBookingUuid(): List<UuidBackfillRow>

    /** Patch only the relationship cache; leave payment timestamps untouched. */
    @Query(
        "UPDATE payments SET booking_uuid_cache = :uuid " +
            "WHERE id = :id AND (booking_uuid_cache IS NULL OR booking_uuid_cache = '')"
    )
    suspend fun setBookingUuidCache(id: Long, uuid: String): Int

    // ---------------------------------------------------------------------------
    // Financial aggregates — ported 1:1 from the Flutter app's payments repo.
    // ---------------------------------------------------------------------------

    /**
     * Live total received by the current user within the active payment
     * session (login session — Option A). No hotel-day filter: a shift may
     * cross the 14:01 boundary. Pending-balance records are excluded.
     */
    @Query(
        """
        SELECT COALESCE(SUM(amount), 0.0) FROM payments
        WHERE deleted_at IS NULL AND is_voided = 0
          AND COALESCE(voided_at, 0) = 0
          AND TRIM(COALESCE(void_reason, '')) = ''
          AND is_pending_balance = 0
          AND NOT (
            TRIM(COALESCE(reference_number, '')) LIKE 'CHECKOUT_REFUND%'
            AND EXISTS (
              SELECT 1 FROM bookings b
              WHERE b.deleted_at IS NULL
                AND TRIM(COALESCE(b.actual_checkout, '')) = ''
                AND (
                  (TRIM(COALESCE(payments.booking_uuid_cache, '')) <> ''
                    AND b.local_uuid = payments.booking_uuid_cache)
                  OR (TRIM(COALESCE(payments.booking_uuid_cache, '')) = ''
                    AND b.id = payments.booking_local_id)
                )
            )
          )
          AND received_by_user_id = :userId
          AND received_session_uuid = :sessionUuid
        """
    )
    fun watchTotalByCurrentPaymentSession(userId: Long, sessionUuid: String): Flow<Double>

    /** البحث الشامل — كل الصفوف بما فيها المحذوفة ناعمياً (تدقيق المدير). */
    @Query("SELECT * FROM payments")
    suspend fun listAllIncludingDeleted(): List<PaymentEntity>

    @Query(
        "SELECT * FROM payments WHERE deleted_at IS NULL " +
            "AND LOWER(REPLACE(local_uuid, '-', '')) = :comparable LIMIT 1"
    )
    suspend fun getByLocalUuidComparable(comparable: String): PaymentEntity?

    /**
     * ربط محلي مشتق من UUID فقط (معالجة ليلية ⑥): دفعة تحمل
     * booking_uuid_cache بلا booking_local_id صحيح تُربط بصف الحجز
     * المحلي صاحب ذلك UUID — الرقم المحلي لا يأتي من السلك أبداً.
     */
    @Query(
        "UPDATE payments SET booking_local_id = :bookingLocalId " +
            "WHERE booking_uuid_cache = :bookingUuid " +
            "AND (booking_local_id IS NULL OR booking_local_id != :bookingLocalId)"
    )
    suspend fun relinkBookingLocalId(bookingUuid: String, bookingLocalId: Long): Int

    /**
     * مرشّحو مالية يوم فندقي واحد (تدقيق 2026-12-20 بند 7/16) بدل تحميل
     * جدول المدفوعات كاملاً: مفتاح مخزّن مطابق بعد trim، أو مفتاح فارغ
     * مع تاريخ ضمن وسادة ‎-1/+2 يوم (حدّ 14:01 وفروق المناطق) أو تاريخ
     * غير ISO. مجموعة فوقية مقصودة — المستودع يطبّق
     * resolvePaymentHotelDayKey حرفياً بعدها فلا تتغير الأرقام.
     */
    @Query(
        """
        SELECT * FROM payments
        WHERE deleted_at IS NULL AND is_voided = 0 AND is_pending_balance = 0
          AND COALESCE(voided_at, 0) = 0
          AND TRIM(COALESCE(void_reason, '')) = ''
          AND NOT (
            TRIM(COALESCE(reference_number, '')) LIKE 'CHECKOUT_REFUND%'
            AND EXISTS (
              SELECT 1 FROM bookings b
              WHERE b.deleted_at IS NULL
                AND TRIM(COALESCE(b.actual_checkout, '')) = ''
                AND (
                  (TRIM(COALESCE(payments.booking_uuid_cache, '')) <> ''
                    AND b.local_uuid = payments.booking_uuid_cache)
                  OR (TRIM(COALESCE(payments.booking_uuid_cache, '')) = ''
                    AND b.id = payments.booking_local_id)
                )
            )
          )
          AND (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = :hotelDayKey
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND ((payment_date >= date(:hotelDayKey, '-1 day')
                         AND payment_date < date(:hotelDayKey, '+2 days'))
                        OR payment_date NOT GLOB '????-??-??*')))
        ORDER BY payment_date DESC
        """
    )
    fun watchByHotelDayCandidates(hotelDayKey: String): Flow<List<PaymentEntity>>

    /**
     * صفحة بحث شامل مقيدة (بند 16): حياة/نشاط/نطاق يوم فندقي في SQL
     * بنفس مسندات GlobalSearchService، وLIMIT/OFFSET فلا يُحمَّل الجدول
     * كاملاً في الذاكرة. الترتيب = ترتيب العرض النهائي.
     */
    @Query(
        """
        SELECT * FROM payments
        WHERE (:includeDeleted = 1 OR deleted_at IS NULL)
          AND (:includeInactive = 1 OR (is_voided = 0 AND is_pending_balance = 0))
          AND (:fromDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) >= :fromDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND (payment_date >= date(:fromDay, '-1 day')
                        OR payment_date NOT GLOB '????-??-??*')))
          AND (:toDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) <= :toDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_key, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND (:toDayExclusive IS NULL
                        OR payment_date < date(:toDayExclusive, '+1 day')
                        OR payment_date NOT GLOB '????-??-??*')))
        ORDER BY payment_date DESC, id DESC
        LIMIT :limit OFFSET :offset
        """
    )
    suspend fun searchPage(
        includeDeleted: Boolean,
        includeInactive: Boolean,
        fromDay: String?,
        toDay: String?,
        toDayExclusive: String?,
        limit: Int,
        offset: Int
    ): List<PaymentEntity>
}
