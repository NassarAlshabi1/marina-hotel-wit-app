package com.marina.marina.data.repository

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.PaymentVoidEntity
import com.marina.marina.di.DatabaseModule
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * تطابق جمع متأثري إعادة الحساب بعد السحب مع مسارات Dart
 * (`appwrite_sync_manager.dart` على فرع `refactor/performance-fixes-v2`):
 * حجوزات نشطة/مجمّدة فقط، ليالٍ مكتملة فقط، وإلغاء دفعات يعلّم
 * الدفعة الأصلية ملغاة حتى عند تخطّي LWW.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AffectedRecalcParityTest {

    private lateinit var db: AppDatabase
    private lateinit var registry: SyncIngestorRegistry

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries()
            .build()
        registry = SyncIngestorRegistry(
            db = db,
            roomsDao = db.roomsDao(),
            bookingsDao = db.bookingsDao(),
            paymentsDao = db.paymentsDao(),
            expensesDao = db.expensesDao(),
            employeesDao = db.employeesDao(),
            debtsDao = db.debtsDao(),
            bookingNotesDao = db.bookingNotesDao(),
            bookingNightsDao = db.bookingNightsDao(),
            bookingPriceAdjustmentsDao = db.bookingPriceAdjustmentsDao(),
            guestInfosDao = db.guestInfosDao(),
            shiftNotesDao = db.shiftNotesDao(),
            salaryCyclesDao = db.salaryCyclesDao(),
            salaryPaymentsDao = db.salaryPaymentsDao(),
            salaryWithdrawalsDao = db.salaryWithdrawalsDao(),
            salaryCarryOverLogsDao = db.salaryCarryOverLogsDao(),
            appUsersDao = db.appUsersDao(),
            devicesDao = db.devicesDao(),
            cashTransactionsDao = db.cashTransactionsDao(),
            auditLogsDao = db.auditLogsDao(),
            paymentVoidsDao = db.paymentVoidsDao(),
            priceAdjustmentsDao = db.priceAdjustmentsDao(),
            inventoryDao = db.inventoryDao(),
            blacklistEntriesDao = db.blacklistEntriesDao(),
            hotelDayLedgerDao = db.hotelDayLedgerDao(),
            outboxDao = db.outboxDao(),
            syncConflictsDao = db.syncConflictsDao()
        )
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private suspend fun seedBooking(
        uuid: String,
        status: String,
        actualCheckout: String? = null
    ): Long = db.bookingsDao().insert(
        BookingEntity(
            roomNumber = "101",
            guestName = "ضيف",
            guestPhone = "",
            guestNationality = "يمني",
            checkinDate = "2026-01-01",
            actualCheckout = actualCheckout,
            status = status,
            localUuid = uuid
        )
    )

    private fun nightRecord(uuid: String, bookingUuid: String): Map<String, Any> = mapOf(
        "_entity" to "booking_nights",
        "local_uuid" to uuid,
        "booking_uuid_cache" to bookingUuid,
        "hotel_day_key" to "2026-01-01",
        "night_start" to "2026-01-01 14:00",
        "night_end" to "2026-01-02 12:00",
        "nightly_rate" to 100.0,
        "last_modified" to 1_000L
    )

    @Test
    fun pulledNightRecalcsOnlyCompletedStay() = runBlocking {
        seedBooking("active-booking", status = "محجوزة")
        seedBooking(
            "completed-booking", status = "مكتمل",
            actualCheckout = "2026-01-03T10:00:00"
        )

        val activeReport = registry.ingestPage(
            listOf(nightRecord("night-active", "active-booking"))
        )
        assertEquals(1, activeReport.applied)
        // Dart `_refreshCompletedStaysForNights`: نشط بلا خروج لا يدخل.
        assertTrue(activeReport.affectedBookingUuids.isEmpty())

        val completedReport = registry.ingestPage(
            listOf(nightRecord("night-completed", "completed-booking"))
        )
        assertEquals(1, completedReport.applied)
        assertEquals(setOf("completed-booking"), completedReport.affectedBookingUuids)
    }

    @Test
    fun pulledBookingRecalcsOnlyActiveOrFrozen() = runBlocking {
        fun bookingRecord(uuid: String, status: String): Map<String, Any> = mapOf(
            "_entity" to "bookings",
            "local_uuid" to uuid,
            "room_number" to "102",
            "guest_name" to "ضيف",
            "guest_phone" to "",
            "guest_nationality" to "يمني",
            "checkin_date" to "2026-01-01",
            "status" to status,
            "last_modified" to 1_000L
        )

        val cancelled = registry.ingestPage(
            listOf(bookingRecord("cancelled-booking", "ملغى"))
        )
        assertEquals(1, cancelled.applied)
        // Dart l.2715-2728: غير نشط بلا خروج فعلي يُتخطّى.
        assertTrue(cancelled.affectedBookingUuids.isEmpty())

        val active = registry.ingestPage(
            listOf(bookingRecord("pulled-active", "محجوزة"))
        )
        assertEquals(1, active.applied)
        assertEquals(setOf("pulled-active"), active.affectedBookingUuids)
    }

    private suspend fun seedPayment(bookingId: Long, bookingUuid: String): Long =
        db.paymentsDao().insert(
            PaymentEntity(
                bookingLocalId = bookingId,
                bookingUuidCache = bookingUuid,
                amount = 100.0,
                paymentDate = "2026-01-01",
                paymentMethod = "cash",
                revenueType = "room",
                localUuid = "payment-1",
                lastModified = 500L
            )
        )

    private fun voidRecord(lastModified: Long): Map<String, Any> = mapOf(
        "_entity" to "payment_voids",
        "local_uuid" to "void-1",
        "original_payment_uuid" to "payment-1",
        "payment_uuid" to "payment-1",
        "booking_uuid" to "void-booking",
        "voided_amount" to 100L,
        "void_reason" to "خطأ",
        "voided_by" to "admin",
        "voided_at" to 900L,
        "voided_at_iso" to "2026-01-02T00:00:00",
        "hotel_day_key" to "2026-01-01",
        "last_modified" to lastModified
    )

    @Test
    fun pulledVoidMarksPaymentVoidedAndRecalcsBooking() = runBlocking {
        val bookingId = seedBooking("void-booking", status = "محجوزة")
        seedPayment(bookingId, "void-booking")

        val report = registry.ingestPage(listOf(voidRecord(1_000L)))
        assertEquals(1, report.applied)
        assertTrue("void-booking" in report.affectedBookingUuids)
        val payment = db.paymentsDao().getByLocalUuid("payment-1")!!
        assertTrue(payment.isVoided)
        assertTrue(payment.isImmutable)
        assertEquals(900L, payment.voidedAt)
        // تعليم اشتقاقي فقط: لا رفع طابع المزامنة المحلي.
        assertEquals(500L, payment.lastModified)

        // Dart l.12030-12032: حتى لو تخطّى LWW صف الإلغاء (نسخة أقدم)،
        // التسوية تعيد التعليم وتدخل الحجز في إعادة الحساب.
        db.paymentsDao().update(payment.copy(isVoided = false, isImmutable = false))
        val skipped = registry.ingestPage(listOf(voidRecord(900L)))
        assertEquals(1, skipped.skipped)
        assertTrue("void-booking" in skipped.affectedBookingUuids)
        assertTrue(db.paymentsDao().getByLocalUuid("payment-1")!!.isVoided)
    }

    @Test
    fun pulledPaymentDoesNotReviveLocallyVoidedPayment() = runBlocking {
        val bookingId = seedBooking("void-booking", status = "محجوزة")
        db.paymentVoidsDao().insert(
            PaymentVoidEntity(
                originalPaymentUuid = "payment-1",
                originalPaymentId = 0L,
                bookingUuid = "void-booking",
                voidedAmount = 100L,
                voidReason = "خطأ",
                voidedBy = "admin",
                voidedAt = 900L,
                voidedAtIso = "2026-01-02T00:00:00",
                hotelDayKey = "2026-01-01",
                paymentUuid = "payment-1",
                localUuid = "void-1",
                lastModified = 900L
            )
        )
        assertTrue(bookingId > 0)

        // نسخة دفعة أحدث بلا علم إلغاء لا تُحيي دفعة إلغاؤها معروف
        // (Dart `_reconcilePaymentWithLocalVoids` l.11969).
        val report = registry.ingestPage(
            listOf(
                mapOf(
                    "_entity" to "payments",
                    "local_uuid" to "payment-1",
                    "booking_uuid_cache" to "void-booking",
                    "amount" to 100.0,
                    "payment_date" to "2026-01-01",
                    "payment_method" to "cash",
                    "revenue_type" to "room",
                    "is_voided" to 0,
                    "last_modified" to 1_000L
                )
            )
        )
        assertEquals(1, report.applied)
        val payment = db.paymentsDao().getByLocalUuid("payment-1")!!
        assertTrue(payment.isVoided)
        assertFalse(payment.deletedAt != null)
    }
}
