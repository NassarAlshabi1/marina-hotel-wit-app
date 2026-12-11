package com.marina.marina.data.repository

import android.util.Log
import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import java.util.concurrent.atomic.AtomicBoolean
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.CancellationException

/**
 * إعادة بناء ليالي الحجوزات (`booking_nights`) بعد كل دورة سحب مؤثرة —
 * النظير الإنتاجي لـ«إعادة الليالي» في Dart
 * (`EnhancedBookingCalculationService.updateNightlyRecords` /
 * `refreshCompletedStay` عند `enqueueOutbox: false`).
 *
 * **لماذا خدمة مستقلة عن [BookingDerivedRefreshService]:** بوابة الكيانات
 * مختلفة (`payments` لا تغيّر سعر ليلة)، والترتيب إجباري — الليالي تُصحَّح
 * أولاً ثم تُجمع الإجماليات، وإلا حُسبت الإجماليات من صفوف لم تُصحَّح بعد.
 *
 * **بلا مزامنة:** كل كتابة هنا تعيد القيم المحسوبة فقط: لا outbox، ولا
 * `last_modified`، ولا `version`. تفاصيل القرارات في
 * `docs/drafts/nights-rebuild-after-pull.md`.
 */
@Singleton
class BookingNightsRebuildService @Inject constructor(
    private val db: AppDatabase,
    private val bookingsDao: BookingsDao,
    private val enhancedCalculation: EnhancedBookingCalculationService
) {

    /** يمنع دورتين متداخلتين على نفس الصفوف (نفس نمط DerivedRefresh). */
    private val running = AtomicBoolean(false)

    /**
     * إعادة بناء ليالي كل الحجوزات النشطة والمكتملة.
     *
     * @return عدد الصفوف التي كُتبت فعلاً (0 = الدفاتر متوافقة أصلاً).
     */
    suspend fun rebuildAfterPull(nowMillis: Long = System.currentTimeMillis()): Int {
        if (!running.compareAndSet(false, true)) return 0
        try {
            val active = bookingsDao.listDerivedRefreshCandidates()
                .filter { StatusUtils.isBookingActive(it.status) }
                .map { it.toDomain() }
            val frozen = bookingsDao.listFrozenCompletedCandidates()
                .map { it.toDomain() }
                .filter { booking ->
                    val checkout = HotelTimeEngine.parseDate(booking.actualCheckout)
                    checkout != null && checkout <= nowMillis
                }
            var written = 0
            db.withTransaction {
                for (booking in active + frozen) {
                    try {
                        written += enhancedCalculation.rebuildNightsForBooking(booking, nowMillis)
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (error: Exception) {
                        // فشل حجز واحد لا يُسقط الدورة — نفس سلوك DerivedRefresh.
                        Log.w(TAG, "تعذّر إعادة بناء ليالي الحجز ${booking.id}", error)
                    }
                }
            }
            if (written > 0) {
                Log.d(TAG, "أُعيد بناء $written صف ليلة بعد السحب")
            }
            return written
        } finally {
            running.set(false)
        }
    }

    /** إعادة بناء ليالي حجز واحد (بعد تعديل محلي أو في الاختبارات). */
    suspend fun rebuildForBooking(
        bookingId: Long,
        nowMillis: Long = System.currentTimeMillis()
    ): Int {
        val booking = bookingsDao.getById(bookingId)?.toDomain() ?: return 0
        var written = 0
        db.withTransaction {
            written = enhancedCalculation.rebuildNightsForBooking(booking, nowMillis)
        }
        return written
    }

    companion object {
        private const val TAG = "BookingNightsRebuild"

        /**
         * الكيانات التي يغيّر صفها المسحوب سعر ليلة واحدة على الأقل.
         * `payments`/`payment_voids` غائبة عمداً: تؤثر في الإجماليات لا في
         * تسعير الليالي.
         */
        val NIGHTS_REBUILD_ENTITIES: Set<String> = setOf(
            "bookings",
            "booking_nights",
            "price_adjustments",
            "booking_price_adjustments"
        )
    }
}
