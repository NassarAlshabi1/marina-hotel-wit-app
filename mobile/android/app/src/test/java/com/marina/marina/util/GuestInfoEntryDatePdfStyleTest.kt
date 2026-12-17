package com.marina.marina.util

import com.marina.marina.data.local.entity.GuestInfoEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.GuestInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** تاريخ الدخول guest info + ثوابت تصميم PDF في Dart حرفيًا. */
class GuestInfoEntryDatePdfStyleTest {

    @Test
    fun entryDateSurvivesEntityDomainRoundTrip() {
        val entity = GuestInfoEntity(
            roomNumber = "101", guestName = "ضيف", nationality = "يمني",
            idNumber = "1", entryDate = "2026-12-17"
        )
        assertEquals("2026-12-17", entity.toDomain().entryDate)
        assertEquals("2026-12-17", entity.toDomain().toEntity().entryDate)
        assertNull(GuestInfo(roomNumber = "1", guestName = "x").entryDate)
    }

    @Test
    fun guestInfoPdfMatchesDartBlue800HeaderAndFonts() {
        // information_screen.dart _handleExport: blue800/blue900/grey800/
        // grey400، رأس 10 عريض، خلايا 9.
        assertEquals(0xFF1565C0.toInt(), PdfExporter.GUEST_HEADER_BG)
        assertEquals(0xFF0D47A1.toInt(), PdfExporter.GUEST_HOTEL_COLOR)
        assertEquals(0xFF424242.toInt(), PdfExporter.GUEST_GREY_800)
        assertEquals(0xFFBDBDBD.toInt(), PdfExporter.GUEST_GREY_400)
        assertEquals(10f, PdfExporter.GUEST_HEADER_FONT)
        assertEquals(9f, PdfExporter.GUEST_CELL_FONT)
    }

    @Test
    fun reportPdfPaletteMatchesDartPdfColors() {
        // enhanced_pdf_utils.dart PdfColors.
        assertEquals(0xFFB46B00.toInt(), PdfExporter.PRIMARY)
        assertEquals(0xFF00B34D.toInt(), PdfExporter.SUCCESS)
        assertEquals(0xFFE63333.toInt(), PdfExporter.DANGER)
        assertEquals(0xFFFF9900.toInt(), PdfExporter.WARNING)
        assertEquals(0xFF1A99E6.toInt(), PdfExporter.INFO)
        assertEquals(0xFFD9A621.toInt(), PdfExporter.SECONDARY)
    }
}
