 package com.marina.marina.data.local.dao

import androidx.room.Dao
import androidx.room.Insert
import androidx.room.Query
import androidx.room.Update
import com.marina.marina.data.local.entity.BookingNightEntity
import kotlinx.coroutines.flow.Flow

/**

صف تعبئة UUID الحجز — نظير استعلامي backfillNights/repushNotesOnce

في booking_child_uuid_backfill_service.dart على الفرع المرجعي.
*/
data class UuidBackfillRow(
val id: Long,
val localUuid: String,
val bookingUuid: String
)


@Dao
interface BookingNightsDao {
@Query("SELECT * FROM booking_nights WHERE deleted_at IS NULL ORDER BY id DESC")
fun getAll(): Flow<List<BookingNightEntity>>

@Query("SELECT * FROM booking_nights WHERE deleted_at IS NULL ORDER BY id DESC")  
suspend fun getAllOnce(): List<BookingNightEntity>  

@Query("SELECT * FROM booking_nights WHERE id = :id")  
suspend fun getById(id: Long): BookingNightEntity?  

@Query("SELECT * FROM booking_nights WHERE local_uuid = :localUuid LIMIT 1")  
suspend fun getByLocalUuid(localUuid: String): BookingNightEntity?  

@Query("SELECT * FROM booking_nights WHERE booking_local_id = :bookingId AND deleted_at IS NULL ORDER BY sequence ASC")  
suspend fun getByBooking(bookingId: Long): List<BookingNightEntity>  

/**
 * اتحاد الربطين (booking_local_id | booking_uuid_cache): ليلة مسحوبة
 * قد تحمل UUID الحجز فقط وbooking_local_id يشير لحجز آخر/صفر قبل حل
 * الربط المحلي — القراءة بالرقمي وحده كانت تُسقطها فينكسر تجميد
 * الإقامة المكتملة ويُعاد تسعيرها بسعر الغرفة الحالي.
 */
@Query(
    "SELECT * FROM booking_nights WHERE deleted_at IS NULL AND " +
        "(booking_local_id = :bookingId OR " +
        "(:bookingUuid IS NOT NULL AND :bookingUuid <> '' AND booking_uuid_cache = :bookingUuid)) " +
        "ORDER BY sequence ASC"
)
suspend fun getByBookingOrUuid(bookingId: Long, bookingUuid: String?): List<BookingNightEntity>

/** دفعة واحدة لليالي حجوزات كثيرة (تقارير/Telegram) بدل استعلام لكل حجز. */
@Query(
    "SELECT * FROM booking_nights WHERE deleted_at IS NULL AND " +
        "(booking_local_id IN (:bookingIds) OR " +
        "booking_uuid_cache IN (:bookingUuids)) ORDER BY sequence ASC"
)
suspend fun getByBookingsOrUuids(
    bookingIds: List<Long>,
    bookingUuids: List<String>
): List<BookingNightEntity>

/**
 * نفس الدفعة شاملة قبور فجوة الإلغاء: محرك التقارير يستبعد
 * أيامها من العقد نفسه، وقراءتها حية فقط كانت تعيد فوترتها.
 */
@Query(
    "SELECT * FROM booking_nights WHERE " +
        "(booking_local_id IN (:bookingIds) OR " +
        "booking_uuid_cache IN (:bookingUuids)) ORDER BY sequence ASC"
)
suspend fun getByBookingsOrUuidsIncludingDeleted(
    bookingIds: List<Long>,
    bookingUuids: List<String>
): List<BookingNightEntity>

/** نفس الاتحاد شاملاً المدفونة — لتفادي إدراج نسخة ثانية ليوم محذوف. */
@Query(
    "SELECT * FROM booking_nights WHERE " +
        "(booking_local_id = :bookingId OR " +
        "(:bookingUuid IS NOT NULL AND :bookingUuid <> '' AND booking_uuid_cache = :bookingUuid)) " +
        "ORDER BY sequence ASC"
)
suspend fun getAllByBookingOrUuidIncludingDeleted(
    bookingId: Long,
    bookingUuid: String?
): List<BookingNightEntity>

/**  
 * Nights of a booking from a hotel day onward — ported 1:1 from the Dart  
 * PriceAdjustmentService queries (price_adjustment_service.dart l.143-152  
 * and l.250-259): `hotel_day_key >= effectiveHotelDay AND deleted_at IS NULL`.  
 * Used by the room price-change preview/apply flow.  
 */  
@Query(  
    """  
    SELECT * FROM booking_nights  
    WHERE booking_local_id = :bookingId  
      AND deleted_at IS NULL  
      AND hotel_day_key >= :hotelDayKey  
    ORDER BY sequence ASC  
    """  
)  
suspend fun getByBookingFromDay(bookingId: Long, hotelDayKey: String): List<BookingNightEntity>  

@Query("DELETE FROM booking_nights WHERE booking_local_id = :bookingId")  
suspend fun deleteByBooking(bookingId: Long)  

/**
 * إدراج صارم (ABORT) لا REPLACE: مع القيد الفريد الجزئي
 * (booking_uuid_cache, hotel_day_key) كان REPLACE يحذف الصف الحي
 * المتعارض صامتاً عند أي إدراج مكرر — فقد بيانات بلا أثر. الآن
 * التعارض يرمي SQLiteConstraintException فيفشل المسار مغلقاً أو
 * يُحجر، والمستدعون يحدّثون الصف القائم في مكانه (update) بدل
 * الإدراج فوقه. كل مستدعي insert الحاليين يدرجون صفاً جديداً فعلاً
 * بعد بحث بالمفتاح الطبيعي/UUID.
 */
@Insert
suspend fun insert(entity: BookingNightEntity): Long  

@Update  
suspend fun update(entity: BookingNightEntity)  

@Query("UPDATE booking_nights SET deleted_at = :deletedAt, updated_at = :updatedAt, last_modified = :lastModified WHERE id = :id")  
suspend fun softDelete(id: Long, deletedAt: Long, updatedAt: Long, lastModified: Long): Int  

@Query("DELETE FROM booking_nights WHERE id = :id")  
suspend fun delete(id: Long)  

/**
 * ✅ (2026-09-25) المفتاح الطبيعي الفريد لليلة — (booking_local_id,
 * hotel_day_key) نفس عقد _naturalUniqueKeys في Dart (إصلاح تجميد
 * 398 ليلة): صف خادمي يصل بـ local_uuid جديد لكن بنفس المفتاح
 * الطبيعي = نسخة مكررة منطقياً تُدمج LWW بدل إدراج صف ثانٍ.
 *
 * الترتيب حتمي ويفضّل الحي: بلا ORDER BY كان LIMIT 1 قد يعيد قبراً
 * رغم وجود نسخة حية، فيُحيا القبر فوق الحي ويصطدم بالقيد الفريد
 * الجزئي (أو يحذفه REPLACE سابقاً صامتاً). كسر التعادل بقاعدة
 * dedupe نفسها (updated_at ثم version ثم local_uuid) بلا id.
 */
@Query(
    """
    SELECT * FROM booking_nights
    WHERE booking_local_id = :bookingLocalId AND hotel_day_key = :hotelDayKey
    ORDER BY (deleted_at IS NOT NULL) ASC, updated_at DESC, version DESC, local_uuid ASC
    LIMIT 1
    """
)
suspend fun getByNaturalKey(bookingLocalId: Long, hotelDayKey: String): BookingNightEntity?

/**
 * المفتاح الطبيعي بالـUUID — نفس مفتاح القيد الفريد الجزئي
 * (idx_booking_nights_booking_uuid_day) ونظير D1 0019. يُستعمل قبل
 * أي إدراج/إحياء حتى يُحدَّث الصف الحي القائم في مكانه ولو كان
 * booking_local_id المحلي يشير لحجز آخر (رابط قديم/مكرر): البحث
 * بالرقمي وحده كان يفوّت ذلك الصف فيصطدم الإدراج بالقيد.
 * شرطا عدم الفراغ يطابقان predicate الفهرس الجزئي حرفياً (بلا دوال —
 * SQLite يمنعها في WHERE الفهرس الجزئي) فيستعمله المخطط؛ القيم البيضاء
 * الصرفة داخلة في القيد كما في D1.
 */
@Query(
    """
    SELECT * FROM booking_nights
    WHERE booking_uuid_cache = :bookingUuid AND hotel_day_key = :hotelDayKey
      AND booking_uuid_cache <> '' AND hotel_day_key <> ''
    ORDER BY (deleted_at IS NOT NULL) ASC, updated_at DESC, version DESC, local_uuid ASC
    LIMIT 1
    """
)
suspend fun getByBookingUuidDay(bookingUuid: String, hotelDayKey: String): BookingNightEntity?

/** كل ليالي حجز بذاكرة UUID — بما فيها المدفونة، ولو اختلف الرقمي المحلي. */
@Query(
    """
    SELECT * FROM booking_nights
    WHERE booking_uuid_cache = :bookingUuid AND booking_uuid_cache <> ''
    ORDER BY sequence ASC
    """
)
suspend fun getAllByBookingUuidCacheIncludingDeleted(
    bookingUuid: String
): List<BookingNightEntity>

/** إعادة ربط الظل الرقمي المحلي فقط — لا طوابع مزامنة ولا outbox. */
@Query("UPDATE booking_nights SET booking_local_id = :bookingId WHERE id = :id")
suspend fun relinkBookingLocalId(id: Long, bookingId: Long): Int

/** الليالي الناقصة UUID حجزها — نفس استعلام Dart حرفياً (JOIN على bookings). */  
@Query(  
    "SELECT n.id AS id, n.local_uuid AS localUuid, b.local_uuid AS bookingUuid " +  
        "FROM booking_nights n JOIN bookings b ON b.id = n.booking_local_id " +  
        "WHERE (n.booking_uuid_cache IS NULL OR n.booking_uuid_cache = '') " +  
        "AND n.deleted_at IS NULL AND b.local_uuid IS NOT NULL AND b.local_uuid <> ''"  
)  
suspend fun listMissingBookingUuid(): List<UuidBackfillRow>  

/** كتابة العمود فقط — بلا لمس last_modified ولا بيانات المزامنة. */  
@Query("UPDATE booking_nights SET booking_uuid_cache = :uuid WHERE id = :id")  
suspend fun setBookingUuidCache(id: Long, uuid: String): Int  

// ─── إعادة بناء القيم المحسوبة بعد السحب (بلا مزامنة) ────────────────  
// كل الاستعلامات التالية تُغيّر القيم المحسوبة/الطوابع المحلية فقط:  
// لا `last_modified`، لا `version`، ولا إدراج في الـoutbox. هذا ما يمنع  
// حلقة سحب/رفع ويُبقي قرار LWW على الخادم كما هو.  

/** كل صفوف الحجز — بما فيها المحذوفة ناعماً، لتفادي إدراج نسخة ثانية ليوم محذوف. */  
@Query("SELECT * FROM booking_nights WHERE booking_local_id = :bookingId ORDER BY sequence ASC")  
suspend fun getAllByBookingIncludingDeleted(bookingId: Long): List<BookingNightEntity>  

/**  
 * تحديث القيم المحسوبة لصف قائم في مكانه — `local_uuid` والهوية وتواريخ  
 * الإنشاء و`server_id` لا تُمس.  
 */  
@Query(  
    """  
    UPDATE booking_nights SET  
        base_rate = :baseRate,  
        adjustment = :adjustment,  
        final_rate = :finalRate,  
        nightly_rate = :finalRate,  
        applied_adjustment_uuid = :appliedUuid,  
        applied_adjustments_json = :appliedJson,  
        sequence = :sequence,  
        booking_uuid_cache = :bookingUuid,  
        updated_at = :updatedAt,  
        updated_at_iso = :updatedAtIso  
    WHERE id = :id AND deleted_at IS NULL  
    """  
)  
suspend fun updateComputedRates(  
    id: Long,  
    baseRate: Double,  
    adjustment: Double,  
    finalRate: Double,  
    appliedUuid: String?,  
    appliedJson: String?,  
    sequence: Int,  
    bookingUuid: String?,  
    updatedAt: Long,  
    updatedAtIso: String?,  
): Int  

/** حذف ناعم مشتق لليلة لم تعد ضمن نطاق الحساب — بلا `last_modified` وبلا outbox. */  
@Query(  
    """  
    UPDATE booking_nights SET  
        deleted_at = :deletedAt,  
        deleted_at_iso = :deletedAtIso,  
        updated_at = :deletedAt,  
        updated_at_iso = :deletedAtIso  
    WHERE id = :id AND deleted_at IS NULL  
    """  
)  
suspend fun softDeleteDerived(id: Long, deletedAt: Long, deletedAtIso: String?): Int

}
