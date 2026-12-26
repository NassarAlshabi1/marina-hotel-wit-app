package com.marina.marina.data.sync

import android.database.sqlite.SQLiteConstraintException
import android.util.Log
import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingNotesDao
import com.marina.marina.data.local.dao.DebtsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.di.EncryptedSharedPreferencesManager
import java.util.concurrent.atomic.AtomicBoolean
import javax.inject.Inject
import javax.inject.Singleton

/**
 * نظير `BookingChildUuidBackfillService` في الفرع المرجعي
 * (`mobile/lib/services/booking_child_uuid_backfill_service.dart` على
 * `feat/cloudflare-sync-execution`).
 *
 * الأجهزة الأخرى تحلّ الصفوف التابعة عبر UUID الحجز، لا عبر رقم Room
 * المحلي. الدفعات الأقدم رُفعت بلا `booking_uuid_cache`، لذلك لا يمكن نقل
 * رابطها بين الأجهزة. هذه الخدمة تستعيد UUID من FK المحلي الموثوق وتعيد رفعه.
 *
 * Kotlin يملك عمود `booking_uuid_cache` على الجداول التابعة، لذلك تُصلح
 * الدفعات محلياً ثم تُرسل قيمة UUID نفسها إلى الخادم.
 */
@Singleton
class BookingChildUuidBackfillService @Inject constructor(
    private val db: AppDatabase,
    private val nightsDao: BookingNightsDao,
    private val notesDao: BookingNotesDao,
    private val paymentsDao: PaymentsDao,
    private val debtsDao: DebtsDao,
    private val outboxRepository: OutboxRepository,
    private val preferences: EncryptedSharedPreferencesManager
) {

    /** يعمل مرة واحدة لكل جلسة؛ كل خطوة idempotent (نظير `_applied`). */
    private val applied = AtomicBoolean(false)

    suspend fun runIfNeeded() {
        if (!applied.compareAndSet(false, true)) return
        try {
            val nights = backfillNights()
            val payments = backfillPayments()
            val notes = repushNotesOnce()
            val debts = backfillDebts()
            if (nights > 0 || payments > 0 || notes > 0 || debts > 0) {
                Log.d(
                    TAG,
                    "BookingChildUuidBackfill: ليالي=$nights، دفعات=$payments، ملاحظات=$notes، ديون=$debts " +
                        "أُضيفت إلى طابور الرفع"
                )
            }
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            // إلغاء لا فشل: أعد العلم ليُستأنف عند المحفّز التالي
            // (كل خطوة idempotent) وأعد الرمي (بند 19).
            applied.set(false)
            throw cancelled
        } catch (e: Exception) {
            // فشل جزئي محتمل (خطوات سابقة أُدرجت): يُسجَّل ويُعاد
            // العلم فلا يبقى backfill معطّلاً بقية الجلسة صامتاً.
            applied.set(false)
            Log.w(TAG, "BookingChildUuidBackfill تعذّر وسيُعاد لاحقاً: $e", e)
        }
    }

    /**
     * يملأ `booking_uuid_cache` على الليالي الناقصة ويدرجها للرفع —
     * `last_modified` لا يُمس (المحتوى لم يتغير ولا يجوز أن تبدو النسخة
     * البعيدة أقدم من المحلية). نظير `backfillNights` حرفياً.
     */
    suspend fun backfillNights(): Int {
        val rows = nightsDao.listMissingBookingUuid()
        if (rows.isEmpty()) return 0
        var queued = 0
        db.withTransaction {
            for (row in rows) {
                val before = nightsDao.getById(row.id) ?: continue
                // تعبئة الذاكرة قد تصطدم بالقيد الفريد الجزئي إن وُجدت
                // ليلة حية أخرى بنفس (ذاكرة، يوم) — مكرر قديم لم
                // يُدمج بعد. تُتخطى هذه الليلة وحدها (تبقى بلا ذاكرة
                // خارج القيد، تُراجع/تُدمج بمسار إعادة البناء) بدل أن
                // يُسقط الاستثناء الدفعة كلها ويمنع بقية الخدمة.
                if (before.hotelDayKey.isNotBlank()) {
                    val conflict = nightsDao.getByBookingUuidDay(
                        row.bookingUuid, before.hotelDayKey
                    )
                    if (conflict != null && conflict.id != row.id &&
                        conflict.deletedAt == null
                    ) {
                        Log.w(
                            TAG,
                            "تخطي تعبئة ذاكرة ليلة ${row.localUuid}: ليلة حية " +
                                "${conflict.localUuid} بنفس الحجز واليوم ${before.hotelDayKey}"
                        )
                        continue
                    }
                }
                try {
                    nightsDao.setBookingUuidCache(row.id, row.bookingUuid)
                } catch (conflict: SQLiteConstraintException) {
                    // سباق/تعارض لم يره الفحص المسبق: تخطٍّ موثق لا رمي.
                    Log.w(TAG, "تخطي تعبئة ذاكرة ليلة ${row.localUuid} لتعارض قيد", conflict)
                    continue
                }
                // ✅ (فجوة #26) حمولة كاملة: كانت localUuid فقط فلا تصل
                // قيمة booking_uuid_cache — وهي علة وجود الـbackfill —
                // إلى D1 أبداً من هذا المسار. الكيان الكامل بعد الترقيع.
                val night = nightsDao.getById(row.id) ?: continue
                // بوابة outbox ترفض الليالي العادية (مشتقة محلياً):
                // الذاكرة تُصلح محلياً ولا يُحسب رفع لم يحدث.
                val queuedId = outboxRepository.enqueueObject(
                    entity = "booking_nights",
                    op = "update",
                    localUuid = row.localUuid,
                    payloadObject = night
                )
                if (queuedId != -1L) queued++
            }
        }
        return queued
    }

    /** Repair legacy payments from their still-valid local Room booking FK. */
    suspend fun backfillPayments(): Int {
        val rows = paymentsDao.listMissingBookingUuid()
        if (rows.isEmpty()) return 0
        var queued = 0
        db.withTransaction {
            for (row in rows) {
                if (paymentsDao.setBookingUuidCache(row.id, row.bookingUuid) == 0) continue
                outboxRepository.enqueue(
                    entity = "payments",
                    op = "update",
                    localUuid = row.localUuid,
                    payload = mapOf(
                        "local_uuid" to row.localUuid,
                        "booking_uuid_cache" to row.bookingUuid
                    )
                )
                queued++
            }
        }
        return queued
    }

    /**
     * ديون قديمة رُفعت بلا `booking_uuid_cache` (هجرة 0005) — تُستعاد هوية
     * الحجز الأب من FK المحلي الموثوق وتُرفع قيمة UUID نفسها للخادم. الديون
     * كانت الكيان الوحيد المربوط بالحجوزات الذي لا تغطيه الخدمة إطلاقاً.
     */
    suspend fun backfillDebts(): Int {
        val rows = debtsDao.listMissingBookingUuid()
        if (rows.isEmpty()) return 0
        var queued = 0
        db.withTransaction {
            for (row in rows) {
                if (debtsDao.setBookingUuidCache(row.id, row.bookingUuid) == 0) continue
                outboxRepository.enqueue(
                    entity = "debts",
                    op = "update",
                    localUuid = row.localUuid,
                    payload = mapOf(
                        "local_uuid" to row.localUuid,
                        "booking_uuid_cache" to row.bookingUuid
                    )
                )
                queued++
            }
        }
        return queued
    }

    /**
     * نظير `repushNotesOnce` خلف علم التفضيلات `booking_notes_uuid_repush_v1`:
     * كل ملاحظة حية تُعبّأ بـ UUID حجزها وتُدرج لإعادة الرفع مرة واحدة
     * لتحل محل النسخ البعيدة التي بلا UUID.
     */
    suspend fun repushNotesOnce(): Int {
        if (preferences.getBoolean(NOTES_REPUSH_PREF_KEY, false)) return 0

        val rows = notesDao.listMissingBookingUuid()
        db.withTransaction {
            for (row in rows) {
                notesDao.setBookingUuidCache(row.id, row.bookingUuid)
                outboxRepository.enqueue(
                    entity = "booking_notes",
                    op = "update",
                    localUuid = row.localUuid,
                    payload = mapOf(
                        "localUuid" to row.localUuid,
                        "booking_uuid_cache" to row.bookingUuid
                    )
                )
            }
        }
        preferences.putBoolean(NOTES_REPUSH_PREF_KEY, true)
        return rows.size
    }

    companion object {
        private const val TAG = "BookingChildUuidBackfill"

        /** نفس مفتاح Dart حرفياً. */
        const val NOTES_REPUSH_PREF_KEY = "booking_notes_uuid_repush_v1"
    }
}
