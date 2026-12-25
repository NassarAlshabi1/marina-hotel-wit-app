package com.marina.marina.util

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ثوابت تخطيط PDF المطابق لـDart: أول عمود يساراً دائماً (pw.Table
 * لا يقلب)، عرض intrinsic متناسب بسقف النصف، مبلغ بالحروف، وتنقية
 * اسم الملف من محارف المسار.
 */
class PdfLayoutMathTest {

    @Test
    fun firstColumnStartsAtLeftMarginAndEdgesAdvanceRight() {
        val edges = PdfExporter.columnLeftEdges(listOf(100f, 50f, 80f), left = 32f)
        assertEquals(listOf(32f, 132f, 182f), edges)
    }

    @Test
    fun intrinsicWidthsSumToTotalAndCapDominantColumnAtHalf() {
        val widths = PdfExporter.intrinsicColumnWidths(listOf(900f, 10f, 10f), 500f)
        assertEquals(500f, widths.sum(), 0.01f)
        assertTrue(widths[0] <= 250.01f)
        assertTrue(widths[1] > 0f && widths[2] > 0f)
    }

    @Test
    fun intrinsicWidthsGiveWiderContentMoreRoom() {
        val widths = PdfExporter.intrinsicColumnWidths(listOf(200f, 100f), 300f)
        assertTrue(widths[0] > widths[1])
        assertEquals(300f, widths.sum(), 0.01f)
    }

    @Test
    fun yemeniAmountWordsCoverZeroThousandsAndMillions() {
        assertTrue(PdfExporter.formatYemeniAmount(0.0).contains("صفر"))
        assertTrue(PdfExporter.formatYemeniAmount(2000.0).contains("ألف"))
        assertTrue(PdfExporter.formatYemeniAmount(3_000_000.0).contains("ملايين"))
        assertTrue(PdfExporter.formatYemeniAmount(1500.0).endsWith("ريال يمني فقط"))
    }

    @Test
    fun yemeniAmountWordsTruncateFractionLikeNumericAmount() {
        // قاعدة المالك: لا كسور — المبلغ بالحروف يقتطع الكسر نحو الصفر
        // كما المبلغ الرقمي، فلا يختلفان في الإيصال نفسه.
        assertEquals(
            PdfExporter.formatYemeniAmount(1000.0),
            PdfExporter.formatYemeniAmount(1000.99)
        )
        assertEquals(
            PdfExporter.formatYemeniAmount(0.0),
            PdfExporter.formatYemeniAmount(0.9)
        )
    }

    @Test
    fun pdfFileNameCannotEscapeCacheDirectory() {
        val dir = java.nio.file.Files.createTempDirectory("pdf-safe").toFile()
        try {
            val unix = PdfExporter.resolveWithinDirectory(dir, "../../evil.pdf")
            val windows = PdfExporter.resolveWithinDirectory(dir, "..\\..\\evil.pdf")
            assertEquals(dir.canonicalFile, unix.canonicalFile.parentFile)
            assertEquals("evil.pdf", unix.name)
            assertEquals(dir.canonicalFile, windows.canonicalFile.parentFile)
            assertEquals("evil.pdf", windows.name)
            assertEquals(
                "report.pdf",
                PdfExporter.resolveWithinDirectory(dir, "../..").name
            )
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun fileNameSanitizationRemovesPathCharacters() {
        val name = PdfExporter.generateFileName("كشف/حساب: نزيل*؟")
        assertFalse(name.contains("/"))
        assertFalse(name.contains(":"))
        assertFalse(name.contains("*"))
        assertTrue(name.endsWith(".pdf"))
    }
}
