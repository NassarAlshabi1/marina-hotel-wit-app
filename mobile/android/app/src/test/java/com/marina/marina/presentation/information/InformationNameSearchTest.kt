package com.marina.marina.presentation.information

import com.marina.marina.domain.model.GuestInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** بحث سجل المعلومية بالاسم — جزئي، عربي مطبَّع، لاتيني بلا حساسية حالة. */
class InformationNameSearchTest {

    private val entries = listOf(
        GuestInfo(id = 1, roomNumber = "103", guestName = "أحمد محمد الشريف"),
        GuestInfo(id = 2, roomNumber = "104", guestName = "فاطمة الزهراء"),
        GuestInfo(id = 3, roomNumber = "105", guestName = "John Smith"),
        GuestInfo(id = 4, roomNumber = "106", guestName = "مُحَمَّد علي")
    )

    private fun ids(query: String): List<Long> =
        InformationViewModel.filterByName(entries, query).map { it.id }

    @Test
    fun emptyQueryReturnsFullList() {
        assertEquals(listOf(1L, 2L, 3L, 4L), ids(""))
        assertEquals(listOf(1L, 2L, 3L, 4L), ids("   "))
    }

    @Test
    fun partialArabicNameMatches() {
        assertEquals(listOf(1L), ids("الشريف"))
        assertEquals(listOf(2L), ids("زهر"))
    }

    @Test
    fun hamzaAndDiacriticsAreNormalized() {
        // «احمد» بلا همزة تجد «أحمد»، و«محمد» تجد المشكَّل وغيره.
        assertEquals(listOf(1L), ids("احمد"))
        assertEquals(listOf(1L, 4L), ids("محمد"))
    }

    @Test
    fun tehMarbutaMatchesHeh() {
        assertEquals(listOf(2L), ids("فاطمه"))
    }

    @Test
    fun latinNameIsCaseInsensitive() {
        assertEquals(listOf(3L), ids("john"))
        assertEquals(listOf(3L), ids("SMITH"))
        assertEquals(listOf(3L), ids("JoHn SmItH"))
    }

    @Test
    fun everyQueryWordMustMatch() {
        assertEquals(listOf(1L), ids("احمد الشريف"))
        assertTrue(ids("احمد علي").isEmpty())
    }

    @Test
    fun noMatchReturnsEmpty() {
        assertTrue(ids("خالد").isEmpty())
        assertTrue(ids("xyz").isEmpty())
    }
}
