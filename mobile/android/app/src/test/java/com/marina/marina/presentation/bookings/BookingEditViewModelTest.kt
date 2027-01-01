package com.marina.marina.presentation.bookings

import com.marina.marina.domain.util.HotelTimeEngine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * انحدار انتقالات حالة الحجز في شاشة التعديل: إعادة تفعيل مكتمل
 * تمسح actual_checkout صراحة، والإلغاء يختم ويقفل، وإعادة تفعيل
 * ملغي تُبقي الختم علامة فجوة تُحوَّل في إعادة بناء المشتقات.
 */
class BookingEditViewModelTest {

    private val checkin = HotelTimeEngine.atHotelTime(2026, 1, 1, 14, 1, 0)
    private val commit = HotelTimeEngine.atHotelTime(2026, 1, 6, 15, 0, 0)

    @Test
    fun reactivatingCompletedClearsActualCheckoutExplicitly() {
        val result = BookingStatusTransitions.resolve(
            existingStatus = "مكتمل",
            existingActualCheckout = "2026-01-03T15:00:00",
            formStatus = "محجوزة",
            commitMoment = commit,
            checkinMillis = checkin
        )
        // المسح الصريح هو ما يفتح توليد ليالٍ جديدة والمغادرة الثانية.
        assertNull(result.actualCheckout)
        assertFalse(result.newlyStamped)
    }

    @Test
    fun reactivatingStampedActiveClearsActualCheckout() {
        val result = BookingStatusTransitions.resolve(
            existingStatus = "محجوزة",
            existingActualCheckout = "2026-01-03T15:00:00",
            formStatus = "نشط",
            commitMoment = commit,
            checkinMillis = checkin
        )
        assertNull(result.actualCheckout)
    }

    @Test
    fun cancellingActiveStampsActualCheckoutAndLocksNights() {
        val result = BookingStatusTransitions.resolve(
            existingStatus = "محجوزة",
            existingActualCheckout = null,
            formStatus = "ملغي",
            commitMoment = commit,
            checkinMillis = checkin
        )
        assertEquals(HotelTimeEngine.formatIso(commit), result.actualCheckout)
        assertTrue(result.newlyStamped)
        assertEquals(
            HotelTimeEngine.nightsWithCutoff(checkin, commit),
            result.calculatedNightsOverride
        )
    }

    @Test
    fun reactivatingCancelledKeepsStampAsPendingGapMarker() {
        val result = BookingStatusTransitions.resolve(
            existingStatus = "ملغى",
            existingActualCheckout = "2026-01-03T15:00:00",
            formStatus = "محجوزة",
            commitMoment = commit,
            checkinMillis = checkin
        )
        // الختم يبقى ليحوّله BookingDerivedRefreshService قبور
        // فجوة موسومة ثم يمسحه داخل معاملة الحفظ نفسها.
        assertEquals("2026-01-03T15:00:00", result.actualCheckout)
        assertFalse(result.newlyStamped)
    }

    @Test
    fun completingCancelledKeepsOriginalCancellationStamp() {
        val result = BookingStatusTransitions.resolve(
            existingStatus = "ملغي",
            existingActualCheckout = "2026-01-03T15:00:00",
            formStatus = "مكتمل",
            commitMoment = commit,
            checkinMillis = checkin
        )
        // لا ختم جديد بلحظة التحويل يفك قفل فترة الإلغاء.
        assertEquals("2026-01-03T15:00:00", result.actualCheckout)
        assertFalse(result.newlyStamped)
    }

    @Test
    fun cancellingCompletedKeepsCheckoutStamp() {
        val result = BookingStatusTransitions.resolve(
            existingStatus = "مكتمل",
            existingActualCheckout = "2026-01-03T15:00:00",
            formStatus = "ملغي",
            commitMoment = commit,
            checkinMillis = checkin
        )
        assertEquals("2026-01-03T15:00:00", result.actualCheckout)
        assertFalse(result.newlyStamped)
    }
}
