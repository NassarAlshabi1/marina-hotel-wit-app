package com.marina.marina.util

import android.content.Context
import android.content.Intent
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.pdf.PdfDocument
import android.net.Uri
import android.text.Layout
import android.text.StaticLayout
import android.text.TextDirectionHeuristics
import android.text.TextPaint
import android.text.TextUtils
import androidx.core.content.FileProvider
import androidx.core.content.res.ResourcesCompat
import com.a.a.R
import java.io.File
import java.text.SimpleDateFormat
import java.util.Locale

/** Native, vector A4/RTL counterpart of the reference ReportPdfBuilder. */
object PdfExporter {
    private const val PAGE_WIDTH = 595
    private const val PAGE_HEIGHT = 842
    private const val MARGIN = 32f
    private const val TOP = 42f
    // Footer stays inside the reference 48pt bottom margin, not below it.
    private const val BOTTOM = PAGE_HEIGHT - 48f - 28f
    internal const val PRIMARY = 0xFFB46B00.toInt()
    // PdfColors في enhanced_pdf_utils.dart حرفيًا.
    internal const val SUCCESS = 0xFF00B34D.toInt()
    internal const val DANGER = 0xFFE63333.toInt()
    internal const val WARNING = 0xFFFF9900.toInt()
    internal const val INFO = 0xFF1A99E6.toInt()
    internal const val SECONDARY = 0xFFD9A621.toInt()
    private const val TEXT_DARK = 0xFF262626.toInt()
    private const val MUTED = 0xFF6B6B73.toInt()
    private const val STRIPE = 0xFFF4F4F6.toInt()
    private const val CARD = 0xFFFAFAFB.toInt()
    private const val BORDER = 0xFFD1D1D9.toInt()
    private const val WIDTH = PAGE_WIDTH - 2 * MARGIN

    data class PdfTable(
        val title: String,
        /** Logical order: first column is on the right. */
        val headers: List<String>,
        val rows: List<List<String>>,
        val totalRow: List<String>? = null,
        val columnWeights: List<Float>? = null
    )

    private class Fonts(context: Context) {
        val regular: Typeface = requireNotNull(ResourcesCompat.getFont(context, R.font.noto_naskh_arabic_regular))
        val bold: Typeface = requireNotNull(ResourcesCompat.getFont(context, R.font.noto_naskh_arabic_bold))
        fun paint(size: Float, bold: Boolean = false, color: Int = TEXT_DARK) = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            textSize = size
            this.color = color
            typeface = if (bold) this@Fonts.bold else regular
        }
    }

    // Measurement and drawing use the same layout. No bitmap or retained per-page
    // layouts; the first pass only counts pages for the reference "X of Y" footer.
    private class PageCursor(
        val doc: PdfDocument?, val fonts: Fonts, val stamp: String, val totalPages: Int = 0
    ) {
        var page: PdfDocument.Page? = null
        var y = TOP
        var pageNo = 0
        val canvas: Canvas? get() = page?.canvas
        fun newPage() {
            finishPage()
            pageNo++
            page = doc?.startPage(PdfDocument.PageInfo.Builder(PAGE_WIDTH, PAGE_HEIGHT, pageNo).create())
            y = TOP
        }
        fun finishPage() {
            page?.let { current ->
                canvas?.drawLine(MARGIN, BOTTOM + 8, PAGE_WIDTH - MARGIN, BOTTOM + 8, stroke())
                val labels = listOf("تاريخ الإنشاء: $stamp", "وثيقة داخلية", "صفحة $pageNo من $totalPages")
                labels.forEachIndexed { index, text ->
                    drawLayout(canvas, layout(text, fonts.paint(8f, color = MUTED), WIDTH / 3,
                        Layout.Alignment.ALIGN_CENTER), MARGIN + index * WIDTH / 3, BOTTOM + 12)
                }
                doc!!.finishPage(current)
            }
            page = null
        }
        fun ensureSpace(height: Float) {
            require(height <= BOTTOM - TOP) { "محتوى PDF أكبر من مساحة الصفحة" }
            if (y + height > BOTTOM) newPage()
        }
    }

    internal fun layout(
        text: String, paint: TextPaint, width: Float,
        alignment: Layout.Alignment = Layout.Alignment.ALIGN_NORMAL, maxLines: Int = Int.MAX_VALUE
    ): StaticLayout = StaticLayout.Builder.obtain(text, 0, text.length, paint, width.toInt().coerceAtLeast(1))
        .setTextDirection(TextDirectionHeuristics.RTL)
        .setAlignment(alignment)
        .setIncludePad(false)
        .setMaxLines(maxLines)
        // StaticLayout does not stop line generation at maxLines without ellipsizing.
        // Use an explicit truncation marker rather than silently overflowing a cell.
        .setEllipsize(if (maxLines == Int.MAX_VALUE) null else TextUtils.TruncateAt.END)
        .build()

    private fun drawLayout(canvas: Canvas?, text: StaticLayout, left: Float, top: Float) {
        if (canvas == null) return
        val saved = canvas.save()
        try {
            canvas.translate(left, top)
            canvas.clipRect(0, 0, text.width, text.height)
            text.draw(canvas)
        } finally {
            canvas.restoreToCount(saved)
        }
    }

    fun buildReport(
        context: Context,
        reportTitle: String,
        periodText: String?,
        infoRows: List<Pair<String, String>>,
        stats: List<Triple<String, String, Int>>,
        tables: List<PdfTable>,
        fileName: String,
        compactHeader: Boolean = false,
        statsAfterTables: Boolean = false
    ): File {
        val fonts = Fonts(context)
        val stamp = SimpleDateFormat("yyyy-MM-dd HH:mm", Locale.US).format(System.currentTimeMillis())
        fun render(cur: PageCursor) {
            cur.newPage()
            drawHeader(cur, reportTitle, periodText, compactHeader)
            if (infoRows.isNotEmpty()) drawInfoCard(cur, infoRows)
            cur.y += 12
            if (!statsAfterTables) drawStats(cur, stats)
            tables.forEach { drawTable(cur, it) }
            if (statsAfterTables) drawStats(cur, stats)
            cur.finishPage()
        }
        val measurement = PageCursor(null, fonts, stamp)
        render(measurement)
        val file = File(context.cacheDir, fileName)
        val doc = PdfDocument()
        val cursor = PageCursor(doc, fonts, stamp, measurement.pageNo)
        try {
            render(cursor)
            file.outputStream().use { doc.writeTo(it) }
        } finally {
            cursor.finishPage()
            doc.close()
        }
        return file
    }

    private fun drawHeader(cur: PageCursor, title: String, period: String?, compact: Boolean) {
        val fonts = cur.fonts
        if (compact) {
            val half = (WIDTH - 36) / 2
            val rightTitle = layout(title, fonts.paint(11f, true, Color.WHITE), half)
            val rightPeriod = layout(period.orEmpty(), fonts.paint(7.5f, color = Color.WHITE), half)
            val leftTitle = layout("فندق مارينا بلازا", fonts.paint(11f, true, Color.WHITE), half)
            val leftStamp = layout("تاريخ الإنشاء: ${cur.stamp}", fonts.paint(7.5f, color = Color.WHITE), half)
            val height = maxOf(rightTitle.height + rightPeriod.height, leftTitle.height + leftStamp.height) + 14f
            cur.canvas?.drawRect(RectF(MARGIN, cur.y, PAGE_WIDTH - MARGIN, cur.y + height), fill(PRIMARY))
            drawLayout(cur.canvas, rightTitle, PAGE_WIDTH - MARGIN - 12 - half, cur.y + 6)
            drawLayout(cur.canvas, rightPeriod, PAGE_WIDTH - MARGIN - 12 - half, cur.y + 8 + rightTitle.height)
            drawLayout(cur.canvas, leftTitle, MARGIN + 12, cur.y + 6)
            drawLayout(cur.canvas, leftStamp, MARGIN + 12, cur.y + 8 + leftTitle.height)
            cur.y += height + 16
        } else {
            val lines = listOf(
                layout("فندق مارينا بلازا", fonts.paint(22f, true, Color.WHITE), WIDTH - 48, Layout.Alignment.ALIGN_CENTER),
                layout(title, fonts.paint(20f, true, Color.WHITE), WIDTH - 48, Layout.Alignment.ALIGN_CENTER),
                layout(period.orEmpty(), fonts.paint(12f, color = Color.WHITE), WIDTH - 48, Layout.Alignment.ALIGN_CENTER)
            )
            val height = lines.sumOf { it.height } + 64f
            cur.ensureSpace(height)
            cur.canvas?.drawRect(RectF(MARGIN, cur.y, PAGE_WIDTH - MARGIN, cur.y + height), fill(PRIMARY))
            var y = cur.y + 24
            lines.forEach { drawLayout(cur.canvas, it, MARGIN + 24, y); y += it.height + 8 }
            cur.y += height + 16
        }
    }

    /** نظير buildInfoCard + buildKeyValueRow: بطاقة بخلفية cardBackground
     * وحد border وشريط جانبي 4pt باللون الرئيسي، مفتاح عريض 9.5 بعرض 88
     * وقيمة body ‏10. */
    private fun drawInfoCard(cur: PageCursor, infoRows: List<Pair<String, String>>) {
        val fonts = cur.fonts
        val rows = infoRows.map { (label, value) ->
            layout("$label:", fonts.paint(9.5f, true), 88f) to
                layout(value, fonts.paint(10f), WIDTH - 4 - 20 - 88)
        }
        val height = rows.sumOf { maxOf(it.first.height, it.second.height) + 3 } + 8 + 9
        cur.ensureSpace(height.toFloat())
        val bounds = RectF(MARGIN, cur.y, PAGE_WIDTH - MARGIN, cur.y + height)
        cur.canvas?.drawRoundRect(bounds, 4f, 4f, fill(CARD))
        cur.canvas?.drawRoundRect(bounds, 4f, 4f, stroke(BORDER, 0.5f))
        // الشريط الجانبي أول عمود في RTL = أقصى اليمين.
        cur.canvas?.drawRect(RectF(PAGE_WIDTH - MARGIN - 4, cur.y, PAGE_WIDTH - MARGIN, cur.y + height), fill(PRIMARY))
        var y = cur.y + 8
        rows.forEach { (label, value) ->
            drawLayout(cur.canvas, label, PAGE_WIDTH - MARGIN - 4 - 10 - 88, y)
            drawLayout(cur.canvas, value, MARGIN + 10, y)
            y += maxOf(label.height, value.height) + 3
        }
        cur.y += height + 8
    }

    /** نظير buildStatisticsBox/Grid: بطاقة 120×64 متدرجة من اللون إلى
     * مزجه بالأبيض 12%، عنوان 8 أبيض وقيمة 15 عريضة بيضاء، تباعد 6. */
    private fun drawStats(cur: PageCursor, stats: List<Triple<String, String, Int>>) {
        stats.chunked(4).forEach { group ->
            cur.ensureSpace(64f)
            group.forEachIndexed { i, stat ->
                val left = PAGE_WIDTH - MARGIN - 120 - i * (120 + 6)
                val bounds = RectF(left, cur.y, left + 120, cur.y + 64)
                val lighter = mixWithWhite(stat.third, 0.12f)
                val gradient = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    shader = android.graphics.LinearGradient(
                        bounds.right, bounds.top, bounds.left, bounds.bottom,
                        stat.third, lighter, android.graphics.Shader.TileMode.CLAMP
                    )
                }
                cur.canvas?.drawRoundRect(bounds, 4f, 4f, gradient)
                val label = layout(stat.first, cur.fonts.paint(8f, color = Color.WHITE), 106f, Layout.Alignment.ALIGN_CENTER, maxLines = 1)
                val value = layout(stat.second, cur.fonts.paint(15f, true, Color.WHITE), 106f, Layout.Alignment.ALIGN_CENTER, maxLines = 1)
                val top = cur.y + (64 - label.height - 2 - value.height) / 2
                drawLayout(cur.canvas, label, left + 7f, top)
                drawLayout(cur.canvas, value, left + 7f, top + label.height + 2)
            }
            cur.y += 64 + 6
        }
        if (stats.isNotEmpty()) cur.y += 6
    }

    private fun mixWithWhite(color: Int, whiteRatio: Float): Int {
        fun mix(channel: Int) = (channel + (255 - channel) * whiteRatio).toInt().coerceIn(0, 255)
        return Color.rgb(mix(Color.red(color)), mix(Color.green(color)), mix(Color.blue(color)))
    }

    private fun drawTable(cur: PageCursor, table: PdfTable) {
        require(table.headers.isNotEmpty())
        val weights = table.columnWeights ?: List(table.headers.size) { 1f }
        require(weights.size == table.headers.size && weights.all { it.isFinite() && it > 0 })
        require(weights.sum().isFinite())
        require(table.rows.all { it.size == table.headers.size } &&
            (table.totalRow == null || table.totalRow.size == table.headers.size))
        val widths = weights.map { it / weights.sum() * WIDTH }
        fun cells(values: List<String>, header: Boolean) = values.mapIndexed { i, value ->
            // Reference buildProfessionalTable: 11pt header, 12pt bold cells, two lines.
            layout(value, cur.fonts.paint(if (header) 11f else 12f, true,
                if (header) Color.WHITE else TEXT_DARK), widths[i] - 8, maxLines = 2)
        }
        val headers = cells(table.headers, true)
        fun height(cells: List<StaticLayout>, padding: Float) = cells.maxOf { it.height } + padding * 2
        val headerHeight = height(headers, 6f)
        fun row(cells: List<StaticLayout>, rowHeight: Float, color: Int, padding: Float) {
            cur.canvas?.drawRect(RectF(MARGIN, cur.y, PAGE_WIDTH - MARGIN, cur.y + rowHeight), fill(color))
            var right = PAGE_WIDTH - MARGIN
            cells.forEachIndexed { i, cell ->
                drawLayout(cur.canvas, cell, right - widths[i] + 4, cur.y + padding)
                cur.canvas?.drawRect(RectF(right - widths[i], cur.y, right, cur.y + rowHeight), stroke())
                right -= widths[i]
            }
            cur.y += rowHeight
        }
        val title = layout(table.title, cur.fonts.paint(13f, true, PRIMARY), WIDTH)
        val first = table.rows.firstOrNull() ?: table.totalRow
        val firstHeight = first?.let { height(cells(it, false), 5f) } ?: 0f
        cur.ensureSpace(title.height + 8 + headerHeight + firstHeight)
        drawLayout(cur.canvas, title, MARGIN, cur.y)
        cur.y += title.height + 8
        var segmentTop = cur.y
        fun finishSegment() {
            cur.canvas?.drawRect(RectF(MARGIN, segmentTop, PAGE_WIDTH - MARGIN, cur.y), stroke(PRIMARY, 0.75f))
        }
        row(headers, headerHeight, PRIMARY, 6f)
        val count = table.rows.size + if (table.totalRow != null) 1 else 0
        for (index in 0 until count) {
            val values = if (index < table.rows.size) table.rows[index] else table.totalRow!!
            val text = cells(values, false)
            val rowHeight = height(text, 5f)
            require(rowHeight + headerHeight <= BOTTOM - TOP)
            if (cur.y + rowHeight > BOTTOM) {
                finishSegment()
                cur.newPage()
                segmentTop = cur.y
                row(headers, headerHeight, PRIMARY, 6f)
            }
            row(text, rowHeight, if (index % 2 == 0) STRIPE else CARD, 5f)
        }
        finishSegment()
        cur.y += 12
    }

    private fun fill(color: Int) = Paint().apply { this.color = color; style = Paint.Style.FILL }
    private fun stroke(color: Int = BORDER, width: Float = 0.55f) = Paint().apply {
        this.color = color; style = Paint.Style.STROKE; strokeWidth = width
    }

    // ─── سجل المعلومية: نظير _handleExport في information_screen.dart ───
    // A4 أفقي، هوامش top10/sides20/bottom20، رأس جدول blue800 بخط 10
    // عريض أبيض، خلايا 9 عادية موسّطة، حدود grey400 بعرض 0.5.
    internal const val GUEST_HEADER_BG = 0xFF1565C0.toInt() // PdfColors.blue800
    internal const val GUEST_HOTEL_COLOR = 0xFF0D47A1.toInt() // PdfColors.blue900
    internal const val GUEST_GREY_800 = 0xFF424242.toInt()
    internal const val GUEST_GREY_400 = 0xFFBDBDBD.toInt()
    internal const val GUEST_HEADER_FONT = 10f
    internal const val GUEST_CELL_FONT = 9f

    /**
     * PDF سجل المعلومية بنفس تصميم Dart: ترويسة (اسم الفندق 18 عريض
     * blue900 يمينًا، العنوان 12 grey800، «سجل المعلومية» 16 عريض وسطًا،
     * تاريخ التقرير 12 عريض يسارًا)، جدول 11 عمودًا متساوي العرض،
     * وتذييل «تاريخ الطباعة» و«صفحة X من Y» بخط 10.
     * [rows] بترتيب منطقي أوله أقصى اليمين: #، رقم الغرفة، اسم النزيل،
     * الجنسية، نوع الهوية، رقم الهوية، تاريخ الإصدار، مكان الإصدار،
     * المحافظة، الملاحظات، تاريخ الدخول.
     */
    fun buildGuestInfoReport(context: Context, rows: List<List<String>>, fileName: String): File {
        val headers = listOf(
            "#", "رقم الغرفة", "اسم النزيل", "الجنسية", "نوع الهوية", "رقم الهوية",
            "تاريخ الإصدار", "مكان الإصدار", "المحافظة", "الملاحظات", "تاريخ الدخول"
        )
        require(rows.all { it.size == headers.size })
        val fonts = Fonts(context)
        val printDate = SimpleDateFormat("yyyy/MM/dd HH:mm", Locale.US)
            .format(System.currentTimeMillis())
        val pageW = 842f
        val pageH = 595f
        val marginX = 20f
        val contentW = pageW - 2 * marginX
        val colW = contentW / headers.size
        val tableBottom = pageH - 20f - 24f // هامش سفلي 20 + تذييل

        fun cellLayout(value: String, header: Boolean) = layout(
            value,
            fonts.paint(
                if (header) GUEST_HEADER_FONT else GUEST_CELL_FONT,
                bold = header,
                color = if (header) Color.WHITE else Color.BLACK
            ),
            colW - 8,
            Layout.Alignment.ALIGN_CENTER
        )

        fun render(doc: PdfDocument?, totalPages: Int): Int {
            var pageNo = 0
            var page: PdfDocument.Page? = null
            var y = 0f
            fun finishPage() {
                page?.let { current ->
                    val canvas = current.canvas
                    canvas.drawLine(marginX, pageH - 20f - 18f, pageW - marginX, pageH - 20f - 18f, stroke(GUEST_GREY_400, 0.5f))
                    drawLayout(canvas, layout("تاريخ الطباعة: $printDate", fonts.paint(10f), contentW / 2), marginX, pageH - 20f - 14f)
                    drawLayout(
                        canvas,
                        layout("صفحة $pageNo من $totalPages", fonts.paint(10f), contentW / 2, Layout.Alignment.ALIGN_OPPOSITE),
                        marginX + contentW / 2, pageH - 20f - 14f
                    )
                    doc!!.finishPage(current)
                }
                page = null
            }
            fun newPage() {
                finishPage()
                pageNo++
                page = doc?.startPage(
                    PdfDocument.PageInfo.Builder(pageW.toInt(), pageH.toInt(), pageNo).create()
                )
                val canvas = page?.canvas
                y = 10f
                val third = contentW / 3
                // يمين: اسم الفندق والعنوان؛ وسط: عنوان التقرير؛ يسار: تاريخ التقرير.
                drawLayout(canvas, layout("فندق مارينا بلازا", fonts.paint(18f, true, GUEST_HOTEL_COLOR), third, Layout.Alignment.ALIGN_OPPOSITE), pageW - marginX - third, y)
                drawLayout(canvas, layout("سجل المعلومية", fonts.paint(16f, true, GUEST_GREY_800), third, Layout.Alignment.ALIGN_CENTER), marginX + third, y)
                drawLayout(canvas, layout("تاريخ التقرير: $printDate", fonts.paint(12f, true, GUEST_GREY_800), third), marginX, y)
                y += 24f
                drawLayout(canvas, layout("القاهرة - شارع أحمد قاسم", fonts.paint(12f, color = GUEST_GREY_800), third, Layout.Alignment.ALIGN_OPPOSITE), pageW - marginX - third, y)
                y += 18f + 10f
                canvas?.drawLine(marginX, y, pageW - marginX, y, stroke(GUEST_GREY_400, 0.5f))
                y += 10f
            }
            fun drawRow(values: List<String>, header: Boolean) {
                val cells = values.map { cellLayout(it, header) }
                val rowH = cells.maxOf { it.height } + 10f
                if (y + rowH > tableBottom) {
                    newPage()
                    if (!header) drawRow(headers, true)
                }
                val canvas = page?.canvas
                if (header) {
                    canvas?.drawRect(RectF(marginX, y, pageW - marginX, y + rowH), fill(GUEST_HEADER_BG))
                }
                var right = pageW - marginX
                cells.forEach { cell ->
                    drawLayout(canvas, cell, right - colW + 4, y + 5f)
                    canvas?.drawRect(RectF(right - colW, y, right, y + rowH), stroke(GUEST_GREY_400, 0.5f))
                    right -= colW
                }
                y += rowH
            }
            newPage()
            drawRow(headers, true)
            rows.forEach { drawRow(it, false) }
            finishPage()
            return pageNo
        }

        val totalPages = render(null, 0)
        val file = File(context.cacheDir, fileName)
        val doc = PdfDocument()
        try {
            render(doc, totalPages)
            file.outputStream().use { doc.writeTo(it) }
        } finally {
            doc.close()
        }
        return file
    }

    /** Shares a PDF file through the OS share sheet (Dart `Printing.sharePdf`). */
    fun sharePdf(context: Context, file: File, title: String) {
        val uri: Uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = "application/pdf"
            putExtra(Intent.EXTRA_STREAM, uri)
            putExtra(Intent.EXTRA_SUBJECT, title)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(Intent.createChooser(intent, title))
    }

    /** Shares plain text (CSV / WhatsApp) through the OS share sheet. */
    fun shareText(context: Context, text: String, title: String, mime: String = "text/plain") {
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_TEXT, text)
            putExtra(Intent.EXTRA_SUBJECT, title)
        }
        context.startActivity(Intent.createChooser(intent, title))
    }

    /** Dart `_sendStatementViaWhatsAppText` — opens wa.me with encoded text. */
    fun openWhatsAppText(context: Context, phoneE164: String?, message: String) {
        val encoded = Uri.encode(message)
        val url = if (phoneE164.isNullOrBlank()) {
            "https://wa.me/?text=$encoded"
        } else {
            "https://wa.me/$phoneE164?text=$encoded"
        }
        try {
            context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
        } catch (_: Exception) {
            context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse("whatsapp://send?text=$encoded")))
        }
    }

    /** Report file name — Dart `generateFileName` contract. */
    fun generateFileName(title: String): String {
        val cleaned = title.trim().replace(Regex("\\s+"), "-")
        val stamp = SimpleDateFormat("yyyyMMdd_HHmm", Locale.US).format(System.currentTimeMillis())
        return "$cleaned-$stamp.pdf"
    }
}
