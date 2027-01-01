package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.BookingEntity
import kotlinx.coroutines.flow.Flow


/** مدخلات سعر غرفة تقرير الديون: أعمدة لازمة فقط بدل كل الحجوزات (بند 16). */
data class BookingRoomPriceRow(
    val id: Long,
    val totalDueCached: Double,
    val totalNightsCached: Int
)

@Dao
interface BookingsDao {
    @Query("SELECT * FROM bookings WHERE deleted_at IS NULL ORDER BY checkin_date DESC")
    fun getAll(): Flow<List<BookingEntity>>

    @Query("SELECT * FROM bookings WHERE deleted_at IS NULL ORDER BY checkin_date DESC")
    suspend fun getAllOnce(): List<BookingEntity>

    @Query("SELECT * FROM bookings WHERE id = :id AND deleted_at IS NULL")
    fun watchById(id: Long): Flow<BookingEntity?>

    @Query("SELECT * FROM bookings WHERE id = :id AND deleted_at IS NULL")
    suspend fun getById(id: Long): BookingEntity?

    @Query("SELECT * FROM bookings WHERE room_number = :roomNumber AND deleted_at IS NULL ORDER BY checkin_date DESC")
    fun getByRoom(roomNumber: String): Flow<List<BookingEntity>>

    @Query(
        "SELECT * FROM bookings WHERE room_number = :roomNumber " +
            "AND deleted_at IS NULL AND (actual_checkout IS NULL OR TRIM(actual_checkout) = '') " +
            "ORDER BY checkin_date DESC"
    )
    suspend fun getActiveCandidatesByRoom(roomNumber: String): List<BookingEntity>

    @Query("SELECT * FROM bookings WHERE status = :status AND deleted_at IS NULL ORDER BY checkin_date DESC")
    fun getByStatus(status: String): Flow<List<BookingEntity>>

    @Query("SELECT * FROM bookings WHERE (guest_name LIKE :search ESCAPE '\' OR guest_phone LIKE :search ESCAPE '\') AND deleted_at IS NULL ORDER BY checkin_date DESC")
    fun search(search: String): Flow<List<BookingEntity>>

    /**
     * إدراج صارم (ABORT) لا REPLACE — نفس عقد الليالي/المدفوعات:
     * تعارض هوية يرمي بدل محو الحجز الأصلي صامتاً.
     */
    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insert(booking: BookingEntity): Long

    @Update
    suspend fun update(booking: BookingEntity)

    /**
     * Local derived values only: do not rewrite sync metadata or enqueue a
     * booking mutation. Nullable parameters are `COALESCE`d — null leaves
     * the stored value untouched (Dart `Value.absent()`), which the frozen
     * completed-stay path relies on for night counts.
     *
     * `last_night_epoch` عمود ثوانٍ: قيمة واردة فوق عتبة المستقبل
     * (SyncEpochs.FUTURE_THRESHOLD) ميلي قديمة فتُردّ لثوانٍ عند الكتابة
     * بدل قصّها 32بت عند القراءة في `Int?`.
     */
    @Query("""
        UPDATE bookings SET
            calculated_nights = COALESCE(:nights, calculated_nights),
            total_due_cached = :due,
            total_paid_cached = :paid, remaining_balance_cached = :remaining,
            total_nights_cached = COALESCE(:nights, total_nights_cached),
            is_fully_paid = :fullyPaid,
            expected_nights = COALESCE(:expectedNights, expected_nights),
            is_overdue = COALESCE(:isOverdue, is_overdue),
            needs_checkout_review = COALESCE(:needsCheckoutReview, needs_checkout_review),
            stay_duration_iso = COALESCE(:stayDurationIso, stay_duration_iso),
            last_night_epoch = COALESCE(
                CASE WHEN :lastNightEpoch > 2000000000
                     THEN :lastNightEpoch / 1000
                     ELSE :lastNightEpoch END,
                CASE WHEN last_night_epoch > 2000000000
                     THEN last_night_epoch / 1000
                     ELSE last_night_epoch END),
            hotel_day_checkin = COALESCE(:hotelDayCheckin, hotel_day_checkin),
            hotel_day_checkout = COALESCE(:hotelDayCheckout, hotel_day_checkout)
        WHERE id = :id AND deleted_at IS NULL
    """)
    suspend fun updateFinancialCache(id: Long, nights: Int?, due: Double, paid: Double,
                                    remaining: Double, fullyPaid: Boolean,
                                    stayDurationIso: String? = null,
                                    lastNightEpoch: Long? = null,
                                    hotelDayCheckin: String? = null,
                                    hotelDayCheckout: String? = null,
                                    expectedNights: Int? = null,
                                    isOverdue: Boolean? = null,
                                    needsCheckoutReview: Boolean? = null)

    /** ترقية حالة فقط (مؤقت → محجوزة) — نظير `_promoteProvisionalBooking` في Dart. */
    @Query("UPDATE bookings SET status = :status WHERE id = :id AND deleted_at IS NULL")
    suspend fun updateBookingStatus(id: Long, status: String)

    /**
     * مرشّحو إعادة بناء الحقول المشتقة — نفس استعلام Dart في
     * `BookingDerivedFieldsService.refreshAllActiveBookings` (غير محذوف
     * ناعمياً وبلا `actual_checkout`)، وتُطبَّق عليه [StatusUtils.isBookingActive]
     * في Kotlin ليطابق تطبيع الحالة الدارتي (trim + lowercase) حرفياً.
     */
    @Query("SELECT * FROM bookings WHERE deleted_at IS NULL AND (actual_checkout IS NULL OR actual_checkout = '')")
    suspend fun listDerivedRefreshCandidates(): List<BookingEntity>

    /**
     * الحجوزات المنتهية فعلاً (لها `actual_checkout`) — تُرشَّح بعدها
     * بـ `isFrozenCompletedStay` (checkout ماضٍ لا مستقبلي). لا نظير لهذا
     * الاستعلام في `refreshAllActiveBookings` الدارتي (مرشّحوه بلا خروج
     * فعلي فقط)؛ إضافته هنا مقصودة لمسار السحب في Kotlin حتى لا تبقى
     * إجماليات إقامة منتهية مسحوبة بلا ليالٍ على صفر.
     */
    @Query(
        "SELECT * FROM bookings WHERE deleted_at IS NULL AND (" +
            "(actual_checkout IS NOT NULL AND actual_checkout != '') OR " +
            "LOWER(TRIM(status)) IN ('مكتمل','مكتملة','completed','checked_out','checked out'))"
    )
    suspend fun listFrozenCompletedCandidates(): List<BookingEntity>

    /**
     * أرقام الغرف المشغولة بحجز نشط — نظير استعلام Dart في
     * `RoomsRepository.refreshAllRoomOccupancy` (rooms_repository.dart l.226-235):
     * `selectOnly(roomNumber) where deletedAt IS NULL AND status IN activeBookingStatuses`.
     *
     * القائمة الخام (بلا تطبيع) **مقصودة ومطابقة لدالتي**: Dart يمرّر
     * `StatusUtils.activeBookingStatuses` كما هي إلى SQL، وكل القيم قياسية
     * عربية/إنجليزية مخزَّنة فعلاً في `bookings.status` (نفس القائمة المستعملة
     * في `getActiveBookingForRoom` فوق).
     */
    @Query(
        """
        SELECT DISTINCT room_number FROM bookings
        WHERE deleted_at IS NULL
          AND status IN ('محجوزة', 'محجوز', 'نشط', 'active', 'confirmed', 'قيد الحجز', 'in_progress', 'مؤقت', 'provisional')
        """
    )
    suspend fun listActivelyOccupiedRoomNumbers(): List<String>

    @Query("UPDATE bookings SET status = :status, actual_checkout = :actualCheckout, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun checkout(id: Long, status: String, actualCheckout: String?, updatedAt: Long, lastModified: Long): Int

    @Query("UPDATE bookings SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")
    suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int

    @Query("DELETE FROM bookings WHERE id = :id")
    suspend fun delete(id: Long)
    @Query("SELECT * FROM bookings WHERE local_uuid = :localUuid LIMIT 1")
    suspend fun getByLocalUuid(localUuid: String): BookingEntity?

    @Query("SELECT * FROM bookings WHERE local_uuid = :localUuid ORDER BY id ASC")
    suspend fun getByLocalUuidCandidates(localUuid: String): List<BookingEntity>

    /**
     * Any active booking for a room — checks every active booking status
     * (ported 1:1 from the Flutter repo: ordered by check-in date desc, limit 1).
     */
    @Query(
        """
        SELECT * FROM bookings
        WHERE room_number = :roomNumber
          AND deleted_at IS NULL
          AND status IN ('محجوزة', 'محجوز', 'نشط', 'active', 'confirmed', 'قيد الحجز', 'in_progress', 'مؤقت', 'provisional')
        ORDER BY checkin_date DESC
        LIMIT 1
        """
    )
    suspend fun getActiveBookingForRoom(roomNumber: String): BookingEntity?

    /**
     * مرشّحو تعارض ازدواج الغرفة: كل الحالات النشطة باتحاد قائمتي
     * الإشغال والإقامة السارية (checked_in/مؤكد/مسجل دخول داخلة)،
     * مع استثناء المغادر فعلياً (actual_checkout مضبوط) — حجز نشط
     * الحالة لكن صاحبه غادر لا يحجب الغرفة. الاستثناء بالـUUID أولاً
     * والرقمي إرثي. يُستدعى داخل معاملة الكتابة نفسها.
     */
    @Query(
        """
        SELECT * FROM bookings
        WHERE room_number = :roomNumber
          AND deleted_at IS NULL
          AND (actual_checkout IS NULL OR actual_checkout = '')
          AND status IN ('محجوزة', 'محجوز', 'نشط', 'active', 'confirmed', 'قيد الحجز',
                         'in_progress', 'مؤقت', 'provisional', 'مؤكد', 'مسجل دخول',
                         'checked_in', 'checked-in')
          AND (:excludeUuid IS NULL OR :excludeUuid = '' OR local_uuid <> :excludeUuid)
          AND (:excludeId IS NULL OR id <> :excludeId)
        ORDER BY checkin_date DESC
        LIMIT 1
        """
    )
    suspend fun getConflictingActiveBookingForRoom(
        roomNumber: String,
        excludeUuid: String?,
        excludeId: Long?
    ): BookingEntity?

    /**
     * ALL in-stay bookings of a room — ported 1:1 from the Dart
     * PriceAdjustmentService._getActiveBookingsForRoom
     * (price_adjustment_service.dart l.204-218): the room price-change
     * preview/apply flow uses a WIDER status list than the occupancy query
     * ('مؤكد','confirmed','نشط','active','مسجل دخول','checked_in') plus
     * actual_checkout IS NULL.
     */
    @Query(
        """
        SELECT * FROM bookings
        WHERE room_number = :roomNumber
          AND deleted_at IS NULL
          AND actual_checkout IS NULL
          AND status IN ('مؤكد', 'confirmed', 'نشط', 'active', 'مسجل دخول', 'checked_in')
        ORDER BY checkin_date DESC
        """
    )
    suspend fun getInStayBookingsForRoom(roomNumber: String): List<BookingEntity>

    /** البحث الشامل — كل الصفوف بما فيها المحذوفة ناعمياً (تدقيق المدير). */
    @Query("SELECT * FROM bookings")
    suspend fun listAllIncludingDeleted(): List<BookingEntity>

    /**
     * ✅ (2026-09-25) ظلّ هوية الخادم — ترجمة FK عند السحب (تكافؤ
     * IdResolver.resolveBooking رجل serverId في Dart): مؤشرات الأبناء
     * (booking_local_id القادمة من جهاز المصدر) قد تحمل id خادمياً؛
     * البحث يشمل المحذوفة ناعمياً — ظل الأب المحذوف يبقى صالحاً للترجمة.
     */
    @Query("SELECT * FROM bookings WHERE server_id = :serverId LIMIT 1")
    suspend fun getByServerIdIncludingDeleted(serverId: Long): BookingEntity?

    /** ✅ الرجل الإرثية (فضاء Appwrite القديم) — booking_id/server_booking_id على السلك. */
    @Query("SELECT * FROM bookings WHERE server_booking_id = :serverBookingId LIMIT 1")
    suspend fun getByServerBookingIdIncludingDeleted(serverBookingId: Long): BookingEntity?

    @Query("SELECT * FROM bookings WHERE server_booking_id = :serverBookingId ORDER BY id ASC")
    suspend fun getByServerBookingIdCandidates(serverBookingId: Long): List<BookingEntity>

    /**
     * النزلاء الحاليون لمسح Blacklist (فحصا #11 و#16): كل الحالات
     * الحية باتحاد قائمتي الإشغال والإقامة (لا 'checked_in' وحدها —
     * حالات التطبيق عربية أصلًا فكان المسح أعمى)، مع UUID الحجز
     * وهويته وهاتفه للفحص الكامل، وبلا مغادرة فعلية.
     */
    @Query(
        """
        SELECT local_uuid, guest_name, room_number, guest_id_number,
               guest_phone, status FROM bookings
        WHERE deleted_at IS NULL
          AND (actual_checkout IS NULL OR actual_checkout = '')
          AND status IN ('محجوزة', 'محجوز', 'نشط', 'active', 'confirmed',
                         'قيد الحجز', 'in_progress', 'مؤقت', 'provisional',
                         'مؤكد', 'مسجل دخول', 'checked_in', 'checked-in')
        """
    )
    suspend fun getCheckedInGuests(): List<CheckedInGuest>

    // أسماء الحقول تحاكي أعمدة استعلام الإسقاط حرفياً (Room يطابق بالاسم).
    @Suppress("ConstructorParameterNaming")
    data class CheckedInGuest(
        val local_uuid: String,
        val guest_name: String,
        val room_number: String,
        val guest_id_number: String,
        val guest_phone: String,
        val status: String
    )

    /**
     * مرشّحو الحجوزات النشطة لشاشة المالية (بند 7/16) بدل كل الحجوزات:
     * LIKE حول حالات StatusUtils.isBookingActive مجموعة فوقية لأي
     * تبطين/حالة أحرف، والمستودع يعيد تطبيق isBookingActive حرفياً.
     */
    @Query(
        """
        SELECT * FROM bookings
        WHERE deleted_at IS NULL
          AND (status LIKE '%محجوز%' OR status LIKE '%نشط%'
               OR status LIKE '%active%' OR status LIKE '%confirmed%'
               OR status LIKE '%قيد الحجز%' OR status LIKE '%in_progress%'
               OR status LIKE '%مؤقت%' OR status LIKE '%provisional%')
        ORDER BY checkin_date DESC
        """
    )
    fun watchActiveCandidates(): Flow<List<BookingEntity>>

    /** أرقام غرف مميزة لقائمة تقرير المدفوعات بدل كل الحجوزات (بند 16). */
    @Query(
        "SELECT DISTINCT room_number FROM bookings " +
            "WHERE deleted_at IS NULL AND TRIM(room_number) <> '' ORDER BY room_number"
    )
    suspend fun listDistinctRoomNumbers(): List<String>

    /** مدخلات سعر الغرفة لتقرير الديون (totalNightsCached > 0 فقط، بند 16). */
    @Query(
        """
        SELECT id AS id, total_due_cached AS totalDueCached,
               total_nights_cached AS totalNightsCached
        FROM bookings
        WHERE deleted_at IS NULL AND total_nights_cached > 0
        """
    )
    suspend fun listRoomPriceInputs(): List<BookingRoomPriceRow>

    /** صفحة بحث شامل: مرشّحو يوم دخول فندقي بوسادة ‎-1/+2 في SQL + LIMIT؛ الخدمة تحسم المفتاح حرفياً. */
    @Query(
        """
        SELECT * FROM bookings
        WHERE (:includeDeleted = 1 OR deleted_at IS NULL)
          AND (:fromDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_checkin, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_checkin, ''), CHAR(9), ' '), CHAR(10), ' ')) >= :fromDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_checkin, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND (checkin_date >= date(:fromDay, '-1 day')
                        OR checkin_date NOT GLOB '????-??-??*')))
          AND (:toDay IS NULL
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_checkin, ''), CHAR(9), ' '), CHAR(10), ' ')) <> ''
                   AND TRIM(REPLACE(REPLACE(COALESCE(hotel_day_checkin, ''), CHAR(9), ' '), CHAR(10), ' ')) <= :toDay)
               OR (TRIM(REPLACE(REPLACE(COALESCE(hotel_day_checkin, ''), CHAR(9), ' '), CHAR(10), ' ')) = ''
                   AND (checkin_date < date(:toDay, '+2 days')
                        OR checkin_date NOT GLOB '????-??-??*')))
        ORDER BY checkin_date DESC, id DESC
        LIMIT :limit OFFSET :offset
        """
    )
    suspend fun searchPage(
        includeDeleted: Boolean,
        fromDay: String?,
        toDay: String?,
        limit: Int,
        offset: Int
    ): List<BookingEntity>
}
