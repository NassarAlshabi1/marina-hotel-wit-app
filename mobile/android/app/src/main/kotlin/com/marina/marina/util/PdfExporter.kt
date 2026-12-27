package com.marina.marina.util

import android.content.Context
import android.content.Intent
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.Bitmap
import android.graphics.pdf.PdfDocument
import android.graphics.pdf.PdfRenderer
import android.os.Bundle
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.print.PageRange
import android.print.PrintAttributes
import android.print.PrintDocumentAdapter
import android.print.PrintDocumentInfo
import android.print.PrintManager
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
import java.io.FileOutputStream
import java.text.SimpleDateFormat
import java.util.Locale
import kotlin.math.max

/**
 * مولّد PDF بنفس تنسيق Dart حرفياً (قرار المالك: مطابقة بعيوبها).
 *
 * الحقيقة البصرية الحاكمة: حزمة Dart `pdf` تقلب Row/Wrap مع RTL لكن
 * `pw.Table` لا يقلب الأعمدة — أول عمود في القائمة يظهر يساراً دائماً.
 * قوالب التقارير كُتبت بترتيب قراءة فخرجت بصرياً معكوسة، وهذا
 * المولّد يعيد إنتاج نفس الصورة: [PdfTable.headers] بترتيب قائمة
 * Dart وأولها أقصى اليسار، ومحاذاة كل عمود كما `alignments` هناك
 * (الافتراضي يمين)، وشريط بطاقة المعلومات أول عمود جدول = يساراً،
 * وعناوين الأقسام يساراً، وتذييل إنشاؤه يمين وصفحة يسار ملتصقين
 * بالحواف، وبطاقات إحصاء Wrap منكمشة عند الهامش الأيسر.
 *
 * الخط Noto Naskh Arabic كما هو (نفس ملفي Dart بايتاً ببايت).
 */
object PdfExporter {
    private const val PAGE_WIDTH = 595
    private const val PAGE_HEIGHT = 842
    private const val MARGIN = 32f
    private const val TOP = 42f
    // هامش سفلي 48 كما Dart، والتذييل داخله؛ المحتوى ينتهي فوقه.
    private const val BOTTOM = PAGE_HEIGHT - 48f - 18f
    internal const val PRIMARY = 0xFFB46B00.toInt()
    // PdfColors في enhanced_pdf_utils.dart حرفياً.
    internal const val SUCCESS = 0xFF00B34D.toInt()
    internal const val DANGER = 0xFFE63333.toInt()
    internal const val WARNING = 0xFFFF9900.toInt()
    internal const val INFO = 0xFF1A99E6.toInt()
    internal const val SECONDARY = 0xFFD9A621.toInt()
    internal const val TEXT_DARK = 0xFF262626.toInt()
    internal const val MUTED = 0xFF6B6B73.toInt()
    internal const val STRIPE = 0xFFF4F4F6.toInt()
    internal const val CARD = 0xFFFAFAFB.toInt()
    internal const val BORDER = 0xFFD1D1D9.toInt()
    internal const val BACKGROUND_LIGHT = 0xFFFAFAFA.toInt()
    internal const val TEXT_LIGHT = 0xFF808080.toInt()

    /**
     * سقف صفوف تقرير واحد (تدقيق 2026-12-20 بند 22): فوقه يفشل
     * التصدير صراحة برسالة بدل استنزاف ذاكرة PdfDocument الذي يحتفظ
     * بكل الصفحات حتى writeTo. 25 ألف صف ≈ مئات الصفحات — أبعد من
     * أي تقرير فندقي واقعي، والمخرجات دون السقف لا تتغير إطلاقاً.
     */
    internal const val MAX_REPORT_ROWS = 25_000

    /** سقف مدخلات كاش التخطيط؛ الأقدم استخداماً يُطرد أولاً. */
    private const val LAYOUT_CACHE_MAX_ENTRIES = 512

    /** نصوص أطول من هذا لا تُخزَّن في الكاش حتى يبقى محدود الذاكرة فعلاً. */
    private const val LAYOUT_CACHE_MAX_TEXT_LENGTH = 512

    private data class LayoutCacheKey(
        val text: String,
        val widthPx: Int,
        val alignment: Layout.Alignment,
        val maxLines: Int,
        val textSize: Float,
        val color: Int,
        val typefaceId: Int
    )

    /**
     * كاش StaticLayout محدود (بند 22): مرور القياس ومرور الرسم
     * يطلبان التخطيطات نفسها بنفس العرض والخط، فالثاني يصيب الكاش
     * بدل إعادة بناء كل خلية — نفس المخرجات بايتاً ببايت لأن
     * معلمات البناء جزء من المفتاح. كل Paints هذا الملف من
     * Fonts.paint (حجم/لون/خط فقط) فالمفتاح كامل الوصف.
     */
    private val layoutCache =
        object : LinkedHashMap<LayoutCacheKey, StaticLayout>(64, 0.75f, true) {
            override fun removeEldestEntry(
                eldest: MutableMap.MutableEntry<LayoutCacheKey, StaticLayout>?
            ): Boolean = size > LAYOUT_CACHE_MAX_ENTRIES
        }

    /** محاذاة خلية عمود كما `pw.TextAlign` في Dart. */
    enum class PdfAlign { LEFT, CENTER, RIGHT }

    /** شكل عنوان جدول/قسم كما قوالب Dart. */
    enum class PdfTitleStyle {
        /** نص قسم 13 عريض بلون رئيسي، يساراً (sectionTitle). */
        SECTION,

        /** نص 14 عريض داكن، يساراً (تفاصيل سجلات الديون). */
        SECTION_14,

        /** شريط كامل بلون رئيسي ونص أبيض 13 يساراً (أقسام الدخل). */
        BAND,

        /** شريط جانبي 4 + نص 13 كحلي (أقسام الفاتورة). */
        INVOICE_SECTION
    }

    data class PdfTable(
        /** عنوان اختياري فوق الجدول؛ أغلب قوالب Dart بلا عنوان. */
        val title: String? = null,
        val titleStyle: PdfTitleStyle = PdfTitleStyle.SECTION,
        /** بترتيب قائمة Dart: أول عمود أقصى اليسار بصرياً. */
        val headers: List<String>,
        val rows: List<List<String>>,
        val totalRow: List<String>? = null,
        /** Flex لكل عمود كما Dart؛ null = عرض intrinsic بأوسع خلية. */
        val columnWeights: List<Float>? = null,
        /** محاذاة كل عمود؛ null = يمين للكل كما Dart افتراضياً. */
        val alignments: List<PdfAlign>? = null,
        val headerColor: Int = PRIMARY,
        val headerFontSize: Float = 11f,
        val cellFontSize: Float = 12f,
        val cellBold: Boolean = true,
        val headerPaddingV: Float = 6f,
        val cellPaddingV: Float = 5f,
        val cellPaddingH: Float = 4f,
        val borderColor: Int = BORDER,
        val outerBorderColor: Int = PRIMARY,
        val stripeRows: Boolean = true,
        /** لون خلية بعينها (صف، عمود) — حالة دفعات الفاتورة. */
        val cellColorOverrides: Map<Pair<Int, Int>, Int> = emptyMap(),
        /** صفوف عريضة استثناءً (صف إجمالي الفاتورة = rows.size). */
        val boldRowIndices: Set<Int> = emptySet()
    )

    data class PdfStat(
        val title: String,
        val value: String,
        val color: Int,
        val subtitle: String? = null
    )

    /** صف داخل بطاقة معلومات. */
    sealed class InfoRow {
        /** نظير buildKeyValueRow: مفتاح عريض 9.5 بعرض 88 وقيمة 10. */
        data class KeyValue(val label: String, val value: String) : InfoRow()

        /** صف مبلغ spaceBetween: تسمية يمين وقيمة ملوّنة يسار. */
        data class Amount(
            val label: String,
            val value: String,
            val color: Int,
            val fontSize: Float = 11f
        ) : InfoRow()

        data class Divider(val thickness: Float = 0.5f) : InfoRow()

        data class TextLine(
            val text: String,
            val fontSize: Float = 11f,
            val bold: Boolean = false,
            val color: Int = TEXT_DARK
        ) : InfoRow()

        /** جدول داخل البطاقة (ملخص نزلاء الديون). */
        data class Table(val table: PdfTable) : InfoRow()

        /** صف نصفين (إجمالي العقد/المتبقي في بطاقة نزيل الأرصدة). */
        data class TwoColumn(
            val rightText: String,
            val leftText: String,
            val leftColor: Int
        ) : InfoRow()
    }

    /** مجموعة تسمية/قيمة في بطاقة إجماليات. */
    data class TotalItem(val label: String, val value: String, val color: Int)

    /** صندوق ملخص مصروفات (عنوان 11 وقيمة 16 بلون مميز). */
    data class SummaryBox(val title: String, val value: String, val color: Int)

    sealed class PdfBlock {
        data class Spacer(val height: Float) : PdfBlock()

        /** نظير buildInfoCard: عنوان 13 وفاصل وشريط أول عمود يساراً. */
        data class InfoCard(
            val title: String,
            val rows: List<InfoRow>,
            val color: Int = PRIMARY
        ) : PdfBlock()

        /**
         * بطاقات إحصاء 120×64: Wrap منكمش عند الهامش الأيسر كما Dart،
         * أو صف Expanded ممتد بعرض الصفحة (ديون) عند [expandedRow].
         */
        data class Stats(
            val items: List<PdfStat>,
            val expandedRow: Boolean = false
        ) : PdfBlock()

        data class Table(val table: PdfTable) : PdfBlock()

        data class SectionTitle(
            val text: String,
            val style: PdfTitleStyle = PdfTitleStyle.SECTION
        ) : PdfBlock()

        /** بطاقة إجماليات مدفوعات: مجموعات spaceBetween، تسمية 10.5 وقيمة 13. */
        data class PaymentsTotals(val lines: List<List<TotalItem>>) : PdfBlock()

        /** بطاقة إجماليات ديون: أسطر ملوّنة بفواصل، تسمية 12 وقيمة 13. */
        data class DebtsTotals(val lines: List<TotalItem>) : PdfBlock()

        /** شبكة ملخص مصروفات: صفوف صناديق Expanded. */
        data class SummaryGrid(val rows: List<List<SummaryBox>>) : PdfBlock()

        data class EmptyNote(val text: String) : PdfBlock()

        /** ملاحظات + ختم وتوقيع + شكر (كشف النزيل). */
        object SignatureNotes : PdfBlock()
    }

    private class Fonts(context: Context) {
        val regular: Typeface = requireNotNull(ResourcesCompat.getFont(context, R.font.noto_naskh_arabic_regular))
        val bold: Typeface = requireNotNull(ResourcesCompat.getFont(context, R.font.noto_naskh_arabic_bold))
        fun paint(size: Float, bold: Boolean = false, color: Int = TEXT_DARK) = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            textSize = size
            this.color = color
            typeface = if (bold) this@Fonts.bold else regular
        }
    }

    /**
     * مؤشر صفحات بمرورين: الأول قياس فقط (doc=null) لعدّ الصفحات
     * لتذييل «X من Y»، والثاني رسم فعلي بنفس الحسابات.
     */
    private class PageCursor(
        val doc: PdfDocument?,
        val fonts: Fonts,
        val stamp: String,
        val totalPages: Int = 0,
        val pageWidth: Int = PAGE_WIDTH,
        val pageHeight: Int = PAGE_HEIGHT,
        val margin: Float = MARGIN,
        val top: Float = TOP,
        val bottom: Float = BOTTOM,
        val footer: Boolean = true
    ) {
        var page: PdfDocument.Page? = null
        var y = top
        var pageNo = 0
        /** تذييل مخصص (فاتورة) بدل تذييل التقارير. */
        var footerDrawer: ((PageCursor, Int, Int) -> Unit)? = null
        /** يُستدعى بعد فتح صفحة جديدة (رأس فاتورة مختصر بعد الأولى). */
        var onNewPage: ((PageCursor) -> Unit)? = null
        val canvas: Canvas? get() = page?.canvas
        val contentWidth: Float get() = pageWidth - 2 * margin
        val left: Float get() = margin
        val right: Float get() = pageWidth - margin

        fun newPage() {
            finishPage()
            pageNo++
            page = doc?.startPage(PdfDocument.PageInfo.Builder(pageWidth, pageHeight, pageNo).create())
            y = top
            if (pageNo > 1) onNewPage?.invoke(this)
        }

        fun finishPage() {
            page?.let { current ->
                val custom = footerDrawer
                if (custom != null) custom(this, pageNo, totalPages)
                else if (footer) drawFooter(current.canvas)
                doc?.finishPage(current)
            }
            page = null
        }

        /** تذييل Dart: إنشاء يمين، وثيقة وسط، صفحة يسار — ملتصقة بالحواف. */
        private fun drawFooter(canvas: Canvas) {
            val lineY = bottom + 4
            canvas.drawLine(left, lineY, right, lineY, stroke(BORDER, 0.5f))
            val paint = fonts.paint(8f, color = MUTED)
            val created = "تاريخ الإنشاء: $stamp"
            val internal = "وثيقة داخلية"
            val pageLabel = "صفحة $pageNo من $totalPages"
            val createdW = paint.measureText(created)
            val internalW = paint.measureText(internal)
            val pageW = paint.measureText(pageLabel)
            drawLayout(canvas, layout(created, paint, createdW + 2, Layout.Alignment.ALIGN_NORMAL), right - createdW, lineY + 4)
            drawLayout(
                canvas,
                layout(internal, paint, internalW + 2, Layout.Alignment.ALIGN_CENTER),
                left + (contentWidth - internalW) / 2, lineY + 4
            )
            drawLayout(canvas, layout(pageLabel, paint, pageW + 2, Layout.Alignment.ALIGN_OPPOSITE), left, lineY + 4)
        }

        fun ensureSpace(height: Float) {
            // كتلة أطول من صفحة لا تُرفض: تبدأ صفحة جديدة ويقسّمها
            // راسمها على صفحات (أسطر/صفوف) بدل رمي استثناء.
            if (y + height > bottom && y > top) newPage()
        }

        val pageContentHeight: Float get() = bottom - top
    }

    internal fun layout(
        text: String, paint: TextPaint, width: Float,
        alignment: Layout.Alignment = Layout.Alignment.ALIGN_NORMAL, maxLines: Int = Int.MAX_VALUE
    ): StaticLayout {
        val widthPx = width.toInt().coerceAtLeast(1)
        val key = if (text.length <= LAYOUT_CACHE_MAX_TEXT_LENGTH) {
            LayoutCacheKey(
                text = text,
                widthPx = widthPx,
                alignment = alignment,
                maxLines = maxLines,
                textSize = paint.textSize,
                color = paint.color,
                typefaceId = System.identityHashCode(paint.typeface)
            )
        } else {
            null
        }
        if (key != null) {
            synchronized(layoutCache) { layoutCache[key] }?.let { return it }
        }
        val built = StaticLayout.Builder.obtain(text, 0, text.length, paint, widthPx)
            .setTextDirection(TextDirectionHeuristics.RTL)
            .setAlignment(alignment)
            .setIncludePad(false)
            .setMaxLines(maxLines)
            // StaticLayout does not stop line generation at maxLines without ellipsizing.
            // Use an explicit truncation marker rather than silently overflowing a cell.
            .setEllipsize(if (maxLines == Int.MAX_VALUE) null else TextUtils.TruncateAt.END)
            .build()
        if (key != null) {
            synchronized(layoutCache) { layoutCache[key] = built }
        }
        return built
    }

    /** عدّ صفوف جداول الكتل (بما فيها جداول داخل بطاقات) لسقف بند 22. */
    private fun countReportRows(blocks: List<PdfBlock>): Int {
        var total = 0
        for (block in blocks) {
            when (block) {
                is PdfBlock.Table -> total += block.table.rows.size
                is PdfBlock.InfoCard -> for (row in block.rows) {
                    if (row is InfoRow.Table) total += row.table.rows.size
                }
                else -> Unit
            }
            if (total > MAX_REPORT_ROWS) return total
        }
        return total
    }

    private fun requireRowCap(rows: Int) {
        require(rows <= MAX_REPORT_ROWS) {
            "التقرير كبير جداً للتصدير دفعة واحدة ($rows صفاً، السقف $MAX_REPORT_ROWS) — ضيّق النطاق الزمني"
        }
    }

    /** ختم بتوقيت الفندق Asia/Aden لا منطقة الجهاز. */
    internal fun adenStamp(pattern: String, millis: Long = System.currentTimeMillis()): String =
        SimpleDateFormat(pattern, Locale.US).apply {
            timeZone = java.util.TimeZone.getTimeZone("Asia/Aden")
        }.format(millis)

    /** قيمة مبلغ بلا تكرار «ريال ريال»: تُنزع لاحقة قائمة قبل الإضافة. */
    internal fun amountWithRiyal(value: String): String {
        val clean = value.trim()
            .removeSuffix("ريال يمني").trim()
            .removeSuffix("ريال").trim()
        return "$clean ريال"
    }

    internal fun amountWithYemeniRiyal(value: String): String {
        val clean = value.trim()
            .removeSuffix("ريال يمني").trim()
            .removeSuffix("ريال").trim()
        return "$clean ريال يمني"
    }

    /** تقسيم نص طويل إلى قطع بعدد أسطر أقصى بحسب تخطيطه الفعلي. */
    private fun splitByLines(text: String, layout: StaticLayout, maxLines: Int): List<String> {
        if (layout.lineCount <= maxLines) return listOf(text)
        val chunks = mutableListOf<String>()
        var line = 0
        while (line < layout.lineCount) {
            val endLine = minOf(line + maxLines, layout.lineCount) - 1
            val start = layout.getLineStart(line)
            val end = layout.getLineEnd(endLine)
            chunks += text.substring(start, end).trim()
            line += maxLines
        }
        return chunks.ifEmpty { listOf(text) }
    }

    private fun drawLayout(canvas: Canvas?, text: StaticLayout, left: Float, top: Float) {
        if (canvas == null) return
        // تخطيط مخزَّن قد يُرسم من تصديرين متزامنين — قفل على النسخة
        // نفسها فقط، فلا تسلسل بين تخطيطات مختلفة.
        synchronized(text) {
            val saved = canvas.save()
            try {
                canvas.translate(left, top)
                canvas.clipRect(0, 0, text.width, text.height)
                text.draw(canvas)
            } finally {
                canvas.restoreToCount(saved)
            }
        }
    }

    private fun alignOf(align: PdfAlign): Layout.Alignment = when (align) {
        PdfAlign.RIGHT -> Layout.Alignment.ALIGN_NORMAL
        PdfAlign.LEFT -> Layout.Alignment.ALIGN_OPPOSITE
        PdfAlign.CENTER -> Layout.Alignment.ALIGN_CENTER
    }

    /**
     * حواف أعمدة من اليسار: أول عمود قائمة Dart عند الهامش الأيسر.
     * دالة نقية مختبَرة لتثبيت ترتيب الأعمدة البصري.
     */
    internal fun columnLeftEdges(widths: List<Float>, left: Float): List<Float> {
        val edges = ArrayList<Float>(widths.size)
        var x = left
        widths.forEach { w -> edges += x; x += w }
        return edges
    }

    /**
     * عرض intrinsic: متناسب مع أوسع خلية مقاسة، بسقف نصف العرض
     * لعمود واحد وإعادة توزيع الباقي — نظير غياب Flex في Dart.
     */
    internal fun intrinsicColumnWidths(measured: List<Float>, totalWidth: Float): List<Float> {
        require(measured.isNotEmpty() && measured.all { it > 0f && it.isFinite() })
        val cap = if (measured.size >= 3) totalWidth / 2f else totalWidth
        var widths = measured.map { it / measured.sum() * totalWidth }
        // سقف تكراري: عمود يتجاوز النصف يُثبّت ويوزع الباقي على غيره.
        repeat(measured.size) {
            val over = widths.indices.filter { widths[it] > cap }
            if (over.isEmpty()) return widths
            val fixed = over.sumOf { cap.toDouble() }.toFloat()
            val restMeasured = measured.indices.filter { it !in over }.sumOf { measured[it].toDouble() }.toFloat()
            widths = widths.mapIndexed { i, w ->
                when {
                    i in over -> cap
                    restMeasured > 0f -> measured[i] / restMeasured * (totalWidth - fixed)
                    else -> w
                }
            }
        }
        return widths
    }

    /**
     * بناء تقرير A4 بهوامش Dart (32/42/32/48) ورأس افتراضي أو مضغوط
     * وسطر رأس إضافي اختياري، ثم كتل المحتوى بترتيب القالب.
     * التوليد متزامن — المستدعي يضعه على IO.
     */
    fun buildReport(
        context: Context,
        reportTitle: String,
        periodText: String?,
        blocks: List<PdfBlock>,
        fileName: String,
        compactHeader: Boolean = false,
        extraHeaderLine: String? = null
    ): File {
        requireRowCap(countReportRows(blocks))
        val fonts = Fonts(context)
        val stamp = adenStamp("yyyy-MM-dd HH:mm")
        fun render(cur: PageCursor) {
            cur.newPage()
            drawHeader(cur, reportTitle, periodText, compactHeader, extraHeaderLine)
            blocks.forEach { drawBlock(cur, it) }
            cur.finishPage()
        }
        val measurement = PageCursor(null, fonts, stamp)
        render(measurement)
        val file = resolveWithinDirectory(context.cacheDir, fileName)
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

    private fun drawHeader(
        cur: PageCursor, title: String, period: String?,
        compact: Boolean, extraHeaderLine: String?
    ) {
        val fonts = cur.fonts
        if (compact) {
            // Row spaceBetween في RTL: كتلة العنوان/الفترة يميناً ملتصقة
            // بالحافة، وكتلة الفندق/الإنشاء يساراً ملتصقة بالحافة.
            val contextLine = listOfNotNull(
                period?.takeIf { it.isNotBlank() },
                extraHeaderLine?.trim()?.takeIf { it.isNotEmpty() }
            ).joinToString(" • ")
            val half = (cur.contentWidth - 24) / 2
            val titleLayout = layout(title, fonts.paint(11f, true, Color.WHITE), half)
            val periodLayout = layout(contextLine, fonts.paint(7.5f, color = Color.WHITE), half)
            val hotelLayout = layout(
                "فندق مارينا بلازا", fonts.paint(11f, true, Color.WHITE), half,
                Layout.Alignment.ALIGN_OPPOSITE
            )
            val stampLayout = layout(
                "تاريخ الإنشاء: ${cur.stamp}", fonts.paint(7.5f, color = Color.WHITE), half,
                Layout.Alignment.ALIGN_OPPOSITE
            )
            val height = max(
                titleLayout.height + 2 + periodLayout.height,
                hotelLayout.height + 2 + stampLayout.height
            ) + 12f
            cur.canvas?.drawRect(RectF(cur.left, cur.y, cur.right, cur.y + height), fill(PRIMARY))
            drawLayout(cur.canvas, titleLayout, cur.right - 12 - half, cur.y + 6)
            drawLayout(cur.canvas, periodLayout, cur.right - 12 - half, cur.y + 8 + titleLayout.height)
            drawLayout(cur.canvas, hotelLayout, cur.left + 12, cur.y + 6)
            drawLayout(cur.canvas, stampLayout, cur.left + 12, cur.y + 8 + hotelLayout.height)
            cur.y += height
        } else {
            val lines = mutableListOf(
                layout("فندق مارينا بلازا", fonts.paint(22f, true, Color.WHITE), cur.contentWidth - 48, Layout.Alignment.ALIGN_CENTER),
                layout(title, fonts.paint(20f, true, Color.WHITE), cur.contentWidth - 48, Layout.Alignment.ALIGN_CENTER),
                layout(period.orEmpty(), fonts.paint(12f, color = Color.WHITE), cur.contentWidth - 48, Layout.Alignment.ALIGN_CENTER)
            )
            val extra = extraHeaderLine?.trim()?.takeIf { it.isNotEmpty() }
            if (extra != null) {
                lines += layout(extra, fonts.paint(12f, color = Color.WHITE), cur.contentWidth - 48, Layout.Alignment.ALIGN_CENTER)
            }
            // حشو عمودي 24 وفواصل 8 (و4 قبل السطر الإضافي في Dart؛
            // الفرق 4pt لا يغيّر البنية).
            val height = lines.sumOf { it.height } + 48f + 8f * (lines.size - 1)
            cur.ensureSpace(height)
            cur.canvas?.drawRect(RectF(cur.left, cur.y, cur.right, cur.y + height), fill(PRIMARY))
            var y = cur.y + 24
            lines.forEach { drawLayout(cur.canvas, it, cur.left + 24, y); y += it.height + 8 }
            cur.y += height
        }
    }

    private fun drawBlock(cur: PageCursor, block: PdfBlock) {
        when (block) {
            is PdfBlock.Spacer -> cur.y += block.height
            is PdfBlock.InfoCard -> drawInfoCard(cur, block)
            is PdfBlock.Stats -> drawStats(cur, block)
            is PdfBlock.Table -> drawTable(cur, block.table, cur.left, cur.contentWidth)
            is PdfBlock.SectionTitle -> drawSectionTitle(cur, block.text, block.style)
            is PdfBlock.PaymentsTotals -> drawPaymentsTotals(cur, block)
            is PdfBlock.DebtsTotals -> drawDebtsTotals(cur, block)
            is PdfBlock.SummaryGrid -> drawSummaryGrid(cur, block)
            is PdfBlock.EmptyNote -> drawEmptyNote(cur, block.text)
            PdfBlock.SignatureNotes -> drawSignatureNotes(cur)
        }
    }

    private fun drawSectionTitle(cur: PageCursor, text: String, style: PdfTitleStyle) {
        when (style) {
            PdfTitleStyle.BAND -> {
                // شريط قسم الدخل: هامش علوي 16، حشو 8/12، نص أبيض يساراً.
                cur.y += 16
                val title = layout(
                    text, cur.fonts.paint(13f, true, Color.WHITE),
                    cur.contentWidth - 24, Layout.Alignment.ALIGN_OPPOSITE
                )
                val height = title.height + 16f
                cur.ensureSpace(height)
                cur.canvas?.drawRoundRect(
                    RectF(cur.left, cur.y, cur.right, cur.y + height), 4f, 4f, fill(PRIMARY)
                )
                drawLayout(cur.canvas, title, cur.left + 12, cur.y + 8)
                cur.y += height
            }
            PdfTitleStyle.INVOICE_SECTION -> {
                val title = layout(text, cur.fonts.paint(13f, true, INVOICE_PRIMARY), cur.contentWidth - 12)
                cur.ensureSpace(max(16f, title.height.toFloat()))
                // Row في RTL: الشريط أول عنصر = أقصى اليمين.
                cur.canvas?.drawRoundRect(
                    RectF(cur.right - 4, cur.y, cur.right, cur.y + 16), 2f, 2f, fill(INVOICE_ACCENT)
                )
                drawLayout(cur.canvas, title, cur.left, cur.y)
                cur.y += max(16f, title.height.toFloat())
            }
            PdfTitleStyle.SECTION, PdfTitleStyle.SECTION_14 -> {
                val size = if (style == PdfTitleStyle.SECTION_14) 14f else 13f
                val color = if (style == PdfTitleStyle.SECTION_14) TEXT_DARK else PRIMARY
                val title = layout(
                    text, cur.fonts.paint(size, true, color),
                    cur.contentWidth, Layout.Alignment.ALIGN_OPPOSITE
                )
                cur.ensureSpace(title.height.toFloat())
                drawLayout(cur.canvas, title, cur.left, cur.y)
                cur.y += title.height
            }
        }
    }

    /**
     * بطاقة معلومات Dart: جدول صف واحد عموده الأول شريط 4pt يساراً،
     * عنوان sectionTitle ثم فاصل 5 ثم الصفوف، حشو (10,8,10,9)
     * وهامش سفلي 8.
     */
    private fun drawInfoCard(cur: PageCursor, card: PdfBlock.InfoCard) {
        val fonts = cur.fonts
        val contentLeft = cur.left + 4 + 10
        val contentWidth = cur.contentWidth - 4 - 20
        val title = layout(card.title, fonts.paint(13f, true, PRIMARY), contentWidth)
        val rowHeights = card.rows.map { infoRowHeight(cur, it, contentWidth) }
        val height = 8f + title.height + 5f + rowHeights.sum() + 9f
        // بطاقة أطول من صفحة (أرصدة كثيرة) تُرسم على صفحات متتالية
        // بلا إطار ممتد — Dart MultiPage يفعل الشيء نفسه تقريباً.
        if (height <= cur.bottom - cur.top) {
            cur.ensureSpace(height)
            val bounds = RectF(cur.left, cur.y, cur.right, cur.y + height)
            cur.canvas?.drawRoundRect(bounds, 4f, 4f, fill(CARD))
            cur.canvas?.drawRoundRect(bounds, 4f, 4f, stroke(BORDER, 0.5f))
            cur.canvas?.drawRect(RectF(cur.left, cur.y, cur.left + 4, cur.y + height), fill(card.color))
            drawLayout(cur.canvas, title, contentLeft, cur.y + 8)
            var y = cur.y + 8 + title.height + 5
            card.rows.forEach { row ->
                y += drawInfoRow(cur, row, contentLeft, contentWidth, y)
            }
            cur.y += height + 8
        } else {
            cur.ensureSpace(8f + title.height + 5f)
            drawLayout(cur.canvas, title, contentLeft, cur.y + 8)
            cur.y += 8 + title.height + 5
            card.rows.forEach { row ->
                // صف نصي أطول من صفحة يُقسَّم قطعاً لا يُقصّ ولا يفيض.
                val chunks: List<InfoRow> = when (row) {
                    is InfoRow.TextLine -> {
                        val probe = layout(
                            row.text, cur.fonts.paint(row.fontSize, row.bold, row.color),
                            contentWidth
                        )
                        val maxLines = maxOf(
                            1, (cur.pageContentHeight /
                                (probe.height.toFloat() / maxOf(1, probe.lineCount))).toInt()
                        )
                        splitByLines(row.text, probe, maxLines).map { row.copy(text = it) }
                    }
                    is InfoRow.KeyValue -> {
                        val probe = layout(row.value, cur.fonts.paint(10f), contentWidth - 88)
                        val maxLines = maxOf(
                            1, (cur.pageContentHeight /
                                (probe.height.toFloat() / maxOf(1, probe.lineCount))).toInt()
                        )
                        splitByLines(row.value, probe, maxLines).mapIndexed { i, chunk ->
                            row.copy(label = if (i == 0) row.label else "", value = chunk)
                        }
                    }
                    else -> listOf(row)
                }
                chunks.forEach { chunk ->
                    val h = infoRowHeight(cur, chunk, contentWidth)
                    if (chunk !is InfoRow.Table) cur.ensureSpace(h)
                    cur.y += drawInfoRow(cur, chunk, contentLeft, contentWidth, cur.y)
                }
            }
            cur.y += 9 + 8
        }
    }

    private fun infoRowHeight(cur: PageCursor, row: InfoRow, width: Float): Float = when (row) {
        is InfoRow.KeyValue -> {
            val label = layout("${row.label}:", cur.fonts.paint(9.5f, true), 88f)
            val value = layout(row.value, cur.fonts.paint(10f), width - 88)
            max(label.height, value.height) + 3f
        }
        is InfoRow.Amount -> {
            val label = layout("${row.label}:", cur.fonts.paint(row.fontSize), width / 2)
            val value = layout(amountWithRiyal(row.value), cur.fonts.paint(row.fontSize, true, row.color), width / 2)
            max(label.height, value.height) + 6f
        }
        is InfoRow.Divider -> 12f
        is InfoRow.TextLine ->
            layout(row.text, cur.fonts.paint(row.fontSize, row.bold, row.color), width).height.toFloat()
        is InfoRow.Table -> tableHeight(cur, row.table, width)
        is InfoRow.TwoColumn -> {
            val half = (width - 12) / 2
            val right = layout(row.rightText, cur.fonts.paint(10f, true), half)
            val left = layout(row.leftText, cur.fonts.paint(10f, true, row.leftColor), half, Layout.Alignment.ALIGN_OPPOSITE)
            max(right.height, left.height).toFloat()
        }
    }

    /** يرسم صفاً عند [y] ويعيد ارتفاعه. */
    private fun drawInfoRow(
        cur: PageCursor, row: InfoRow, left: Float, width: Float, y: Float
    ): Float {
        val fonts = cur.fonts
        val right = left + width
        when (row) {
            is InfoRow.KeyValue -> {
                val label = layout("${row.label}:", fonts.paint(9.5f, true), 88f)
                val value = layout(row.value, fonts.paint(10f), width - 88)
                drawLayout(cur.canvas, label, right - 88, y)
                drawLayout(cur.canvas, value, left, y)
            }
            is InfoRow.Amount -> {
                val label = layout("${row.label}:", fonts.paint(row.fontSize), width / 2)
                val value = layout(
                    amountWithRiyal(row.value), fonts.paint(row.fontSize, true, row.color),
                    width / 2, Layout.Alignment.ALIGN_OPPOSITE
                )
                drawLayout(cur.canvas, label, right - width / 2, y + 3)
                drawLayout(cur.canvas, value, left, y + 3)
            }
            is InfoRow.Divider -> {
                cur.canvas?.drawLine(left, y + 6, right, y + 6, stroke(BORDER, row.thickness))
            }
            is InfoRow.TextLine -> {
                val text = layout(row.text, fonts.paint(row.fontSize, row.bold, row.color), width)
                drawLayout(cur.canvas, text, left, y)
            }
            is InfoRow.Table -> {
                val savedY = cur.y
                cur.y = y
                drawTable(cur, row.table, left, width)
                val used = cur.y - y
                cur.y = savedY
                return used
            }
            is InfoRow.TwoColumn -> {
                val half = (width - 12) / 2
                val rightText = layout(row.rightText, fonts.paint(10f, true), half)
                val leftText = layout(
                    row.leftText, fonts.paint(10f, true, row.leftColor), half,
                    Layout.Alignment.ALIGN_OPPOSITE
                )
                drawLayout(cur.canvas, rightText, right - half, y)
                drawLayout(cur.canvas, leftText, left, y)
            }
        }
        return infoRowHeight(cur, row, width)
    }

    /** بطاقات إحصاء 120×64 متدرجة، عنوان 8 وقيمة 15 وsubtitle ‏6.8. */
    private fun drawStats(cur: PageCursor, block: PdfBlock.Stats) {
        if (block.items.isEmpty()) return
        if (block.expandedRow) {
            cur.ensureSpace(64f)
            val gap = 6f
            val boxWidth = (cur.contentWidth - gap * (block.items.size - 1)) / block.items.size
            block.items.forEachIndexed { i, stat ->
                // Row في RTL: أول بطاقة أقصى اليمين.
                val left = cur.right - boxWidth - i * (boxWidth + gap)
                drawStatBox(cur, stat, left, boxWidth)
            }
            cur.y += 64
            return
        }
        // Wrap منكمش عند الهامش الأيسر: 4 بطاقات 120 + تباعد 6 =
        // 498 من 531، فراغ 33 يميناً كما Dart.
        val perRow = max(1, ((cur.contentWidth + 6) / 126).toInt())
        block.items.chunked(perRow).forEachIndexed { rowIndex, group ->
            if (rowIndex > 0) cur.y += 6
            cur.ensureSpace(64f)
            group.forEachIndexed { i, stat ->
                drawStatBox(cur, stat, cur.left + i * 126f, 120f)
            }
            cur.y += 64
        }
    }

    private fun drawStatBox(cur: PageCursor, stat: PdfStat, left: Float, width: Float) {
        val bounds = RectF(left, cur.y, left + width, cur.y + 64)
        val lighter = mixWithWhite(stat.color, 0.12f)
        val gradient = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            shader = android.graphics.LinearGradient(
                bounds.right, bounds.top, bounds.left, bounds.bottom,
                stat.color, lighter, android.graphics.Shader.TileMode.CLAMP
            )
        }
        cur.canvas?.drawRoundRect(bounds, 4f, 4f, gradient)
        val textWidth = width - 14
        val label = layout(stat.title, cur.fonts.paint(8f, color = Color.WHITE), textWidth, Layout.Alignment.ALIGN_CENTER, maxLines = 1)
        val value = layout(stat.value, cur.fonts.paint(15f, true, Color.WHITE), textWidth, Layout.Alignment.ALIGN_CENTER, maxLines = 1)
        val subtitle = stat.subtitle?.takeIf { it.isNotBlank() }?.let {
            layout(it, cur.fonts.paint(6.8f, color = Color.WHITE), textWidth, Layout.Alignment.ALIGN_CENTER, maxLines = 1)
        }
        var total = label.height + 2 + value.height
        if (subtitle != null) total += 1 + subtitle.height
        var y = cur.y + (64 - total) / 2
        drawLayout(cur.canvas, label, left + 7, y); y += label.height + 2
        drawLayout(cur.canvas, value, left + 7, y); y += value.height
        if (subtitle != null) drawLayout(cur.canvas, subtitle, left + 7, y + 1)
    }

    private fun mixWithWhite(color: Int, whiteRatio: Float): Int {
        fun mix(channel: Int) = (channel + (255 - channel) * whiteRatio).toInt().coerceIn(0, 255)
        return Color.rgb(mix(Color.red(color)), mix(Color.green(color)), mix(Color.blue(color)))
    }

    private fun tableWidths(cur: PageCursor, table: PdfTable, width: Float): List<Float> {
        val weights = table.columnWeights
        if (weights != null) {
            require(weights.size == table.headers.size && weights.all { it.isFinite() && it > 0 })
            return weights.map { it / weights.sum() * width }
        }
        // Intrinsic: أوسع خلية (سطر واحد) في كل عمود + حشو.
        val headerPaint = cur.fonts.paint(table.headerFontSize, true)
        val cellPaint = cur.fonts.paint(table.cellFontSize, table.cellBold)
        val measured = table.headers.indices.map { col ->
            var widest = headerPaint.measureText(table.headers[col])
            // بلا نسخ قائمة الصفوف (بند 22): مرور مباشر ثم صف الإجمالي.
            table.rows.forEach { row ->
                row.getOrNull(col)?.split("\n")?.forEach { line ->
                    widest = max(widest, cellPaint.measureText(line))
                }
            }
            table.totalRow?.getOrNull(col)?.split("\n")?.forEach { line ->
                widest = max(widest, cellPaint.measureText(line))
            }
            max(30f, widest + table.cellPaddingH * 2)
        }
        return intrinsicColumnWidths(measured, width)
    }

    private fun tableHeight(cur: PageCursor, table: PdfTable, width: Float): Float {
        val widths = tableWidths(cur, table, width)
        fun cells(values: List<String>, header: Boolean) = values.mapIndexed { i, value ->
            layout(
                value,
                cur.fonts.paint(
                    if (header) table.headerFontSize else table.cellFontSize,
                    header || table.cellBold
                ),
                widths[i] - table.cellPaddingH * 2
            )
        }
        var height = 0f
        table.title?.let {
            height += layout(it, cur.fonts.paint(13f, true), width).height + 6f
        }
        height += cells(table.headers, true).maxOf { it.height } + table.headerPaddingV * 2
        table.rows.forEach { row ->
            height += cells(row, false).maxOf { it.height } + table.cellPaddingV * 2
        }
        table.totalRow?.let { row ->
            height += cells(row, false).maxOf { it.height } + table.cellPaddingV * 2
        }
        return height
    }

    /**
     * جدول Dart الاحترافي: أول عمود يساراً، محاذاة لكل عمود، رأس
     * 11 عريض أبيض، خلايا 12 عريضة بلا قصّ أسطر، تظليل زوجي.
     * رأس الجدول يتكرر عند كسر الصفحة (Dart لا يكرره إلا كل 200
     * صف — انحراف مقصود معلَن لصالح القراءة).
     */
    private fun drawTable(cur: PageCursor, table: PdfTable, left: Float, width: Float) {
        require(table.headers.isNotEmpty())
        require(table.rows.all { it.size == table.headers.size } &&
            (table.totalRow == null || table.totalRow.size == table.headers.size))
        require(table.alignments == null || table.alignments.size == table.headers.size)
        val widths = tableWidths(cur, table, width)
        val edges = columnLeftEdges(widths, left)
        fun alignment(col: Int) = alignOf(table.alignments?.getOrNull(col) ?: PdfAlign.RIGHT)
        fun cells(values: List<String>, header: Boolean, rowIndex: Int = -1) =
            values.mapIndexed { i, value ->
                layout(
                    value,
                    cur.fonts.paint(
                        if (header) table.headerFontSize else table.cellFontSize,
                        header || table.cellBold || rowIndex in table.boldRowIndices,
                        if (header) Color.WHITE
                        else table.cellColorOverrides[rowIndex to i] ?: TEXT_DARK
                    ),
                    widths[i] - table.cellPaddingH * 2, alignment(i)
                )
            }
        val headers = cells(table.headers, true)
        fun height(cells: List<StaticLayout>, padding: Float) =
            cells.maxOf { it.height } + padding * 2
        val headerHeight = height(headers, table.headerPaddingV)
        fun row(cells: List<StaticLayout>, rowHeight: Float, color: Int, padding: Float) {
            cur.canvas?.drawRect(RectF(left, cur.y, left + width, cur.y + rowHeight), fill(color))
            cells.forEachIndexed { i, cell ->
                drawLayout(cur.canvas, cell, edges[i] + table.cellPaddingH, cur.y + padding)
                cur.canvas?.drawRect(
                    RectF(edges[i], cur.y, edges[i] + widths[i], cur.y + rowHeight),
                    stroke(table.borderColor, 0.55f)
                )
            }
            cur.y += rowHeight
        }
        val first = table.rows.firstOrNull() ?: table.totalRow
        val firstHeight = first?.let { height(cells(it, false), table.cellPaddingV) } ?: 0f
        val titleHeight = table.title?.let {
            layout(it, cur.fonts.paint(13f, true), width).height + 6f
        } ?: 0f
        cur.ensureSpace(minOf(titleHeight + headerHeight + firstHeight, cur.pageContentHeight))
        table.title?.let {
            val savedY = cur.y
            drawSectionTitle(cur, it, table.titleStyle)
            // فاصل العنوان عن الجدول كما قوالب Dart (6 تقريباً).
            cur.y = max(cur.y, savedY + titleHeight)
        }
        var segmentTop = cur.y
        fun finishSegment() {
            cur.canvas?.drawRect(
                RectF(left, segmentTop, left + width, cur.y),
                stroke(table.outerBorderColor, 0.75f)
            )
        }
        row(headers, headerHeight, table.headerColor, table.headerPaddingV)
        val count = table.rows.size + if (table.totalRow != null) 1 else 0
        for (index in 0 until count) {
            val values = table.rows.getOrElse(index) { table.totalRow.orEmpty() }
            // صف أطول من صفحة يُقسَّم قطعاً بأسطر خلاياه لا يُرفض ولا يُقصّ.
            val probe = cells(values, false, index)
            val lineHeight = probe.maxOf {
                if (it.lineCount > 0) it.height.toFloat() / it.lineCount else 1f
            }.coerceAtLeast(1f)
            val maxLines = maxOf(
                1,
                ((cur.pageContentHeight - headerHeight - table.cellPaddingV * 2) /
                    lineHeight).toInt()
            )
            val chunksPerCell = values.mapIndexed { i, value ->
                splitByLines(value, probe[i], maxLines)
            }
            val chunkCount = chunksPerCell.maxOf { it.size }
            for (chunk in 0 until chunkCount) {
                val chunkValues = chunksPerCell.map { it.getOrElse(chunk) { "" } }
                val text = cells(chunkValues, false, index)
                val rowHeight = height(text, table.cellPaddingV)
                if (cur.y + rowHeight > cur.bottom) {
                    finishSegment()
                    cur.newPage()
                    segmentTop = cur.y
                    row(headers, headerHeight, table.headerColor, table.headerPaddingV)
                }
                val color = if (!table.stripeRows) Color.WHITE
                else if (index % 2 == 0) STRIPE else CARD
                row(text, rowHeight, color, table.cellPaddingV)
            }
        }
        finishSegment()
    }

    private fun drawPaymentsTotals(cur: PageCursor, block: PdfBlock.PaymentsTotals) {
        val fonts = cur.fonts
        // كتلة أطول من صفحة تنقسم سطراً سطراً بدل الرفض.
        block.lines.forEachIndexed { lineIndex, line ->
            val layouts = line.map { item ->
                layout("${item.label} ", fonts.paint(10.5f, true), cur.contentWidth / 2) to
                    layout(item.value, fonts.paint(13f, true, item.color), cur.contentWidth / 2)
            }
            val lineHeight = layouts.maxOf { max(it.first.height, it.second.height) }.toFloat()
            val segmentHeight = lineHeight + 18f
            cur.ensureSpace(segmentHeight)
            val bounds = RectF(cur.left, cur.y, cur.right, cur.y + segmentHeight)
            cur.canvas?.drawRoundRect(bounds, 4f, 4f, fill(CARD))
            cur.canvas?.drawRoundRect(bounds, 4f, 4f, stroke(BORDER, 0.5f))
            val y = cur.y + 9
            line.forEachIndexed { i, _ ->
                val (label, value) = layouts[i]
                val groupWidth = label.width.coerceAtMost(
                    fonts.paint(10.5f, true).measureText("${line[i].label} ").toInt()
                ) + value.width.coerceAtMost(
                    fonts.paint(13f, true).measureText(line[i].value).toInt()
                )
                val groupLeft = when {
                    line.size == 1 -> cur.left + 10
                    i == 0 -> cur.right - 10 - groupWidth
                    else -> cur.left + 10
                }
                drawLayout(cur.canvas, value, groupLeft.toFloat(), y)
                drawLayout(
                    cur.canvas, label,
                    groupLeft + fonts.paint(13f, true).measureText(line[i].value), y
                )
            }
            cur.y += segmentHeight + if (lineIndex < block.lines.lastIndex) 4f else 0f
        }
    }

    private fun drawDebtsTotals(cur: PageCursor, block: PdfBlock.DebtsTotals) {
        val fonts = cur.fonts
        block.lines.forEachIndexed { i, item ->
            val label = layout(item.label, fonts.paint(12f, true, item.color), cur.contentWidth / 2)
            val value = layout(
                item.value, fonts.paint(13f, true, item.color),
                cur.contentWidth / 2, Layout.Alignment.ALIGN_OPPOSITE
            )
            val segmentHeight = max(label.height, value.height) + 28f
            cur.ensureSpace(segmentHeight)
            val bounds = RectF(cur.left, cur.y, cur.right, cur.y + segmentHeight)
            cur.canvas?.drawRoundRect(bounds, 6f, 6f, fill(BACKGROUND_LIGHT))
            cur.canvas?.drawRoundRect(bounds, 6f, 6f, stroke(PRIMARY, 0.5f))
            drawLayout(cur.canvas, label, cur.right - 14 - cur.contentWidth / 2, cur.y + 18)
            drawLayout(cur.canvas, value, cur.left + 14, cur.y + 18)
            cur.y += segmentHeight + if (i < block.lines.lastIndex) 12f else 0f
        }
    }

    private fun drawSummaryGrid(cur: PageCursor, block: PdfBlock.SummaryGrid) {
        val fonts = cur.fonts
        block.rows.forEachIndexed { rowIndex, row ->
            val boxHeight = row.maxOf { box ->
                val title = layout(box.title, fonts.paint(11f), cur.contentWidth / 2)
                val value = layout(box.value, fonts.paint(16f, true, box.color), cur.contentWidth / 2)
                title.height + 4 + value.height + 20f
            }
            val segmentHeight = boxHeight + 24f
            cur.ensureSpace(segmentHeight)
            val bounds = RectF(cur.left, cur.y, cur.right, cur.y + segmentHeight)
            cur.canvas?.drawRoundRect(bounds, 6f, 6f, fill(BACKGROUND_LIGHT))
            cur.canvas?.drawRoundRect(bounds, 6f, 6f, stroke(PRIMARY, 0.4f))
            val y = cur.y + 12
            val gap = 8f
            val boxWidth = (cur.contentWidth - 24 - gap * (row.size - 1)) / row.size
            row.forEachIndexed { i, box ->
                val left = cur.right - 12 - boxWidth - i * (boxWidth + gap)
                val boxBounds = RectF(left, y, left + boxWidth, y + boxHeight)
                cur.canvas?.drawRoundRect(boxBounds, 4f, 4f, fill(CARD))
                cur.canvas?.drawRoundRect(boxBounds, 4f, 4f, stroke(box.color, 0.7f))
                val title = layout(box.title, fonts.paint(11f), boxWidth - 20, Layout.Alignment.ALIGN_CENTER)
                val value = layout(box.value, fonts.paint(16f, true, box.color), boxWidth - 20, Layout.Alignment.ALIGN_CENTER)
                drawLayout(cur.canvas, title, left + 10, y + 10)
                drawLayout(cur.canvas, value, left + 10, y + 10 + title.height + 4)
            }
            cur.y += segmentHeight + if (rowIndex < block.rows.lastIndex) 8f else 0f
        }
    }

    private fun drawEmptyNote(cur: PageCursor, text: String) {
        val probe = layout(text, cur.fonts.paint(10f), cur.contentWidth - 20, Layout.Alignment.ALIGN_CENTER)
        val lineHeight = if (probe.lineCount > 0) {
            probe.height.toFloat() / probe.lineCount
        } else {
            1f
        }.coerceAtLeast(1f)
        val maxLines = maxOf(1, ((cur.pageContentHeight - 20f) / lineHeight).toInt())
        splitByLines(text, probe, maxLines).forEach { chunk ->
            val chunkLayout = layout(
                chunk, cur.fonts.paint(10f), cur.contentWidth - 20,
                Layout.Alignment.ALIGN_CENTER
            )
            val height = chunkLayout.height + 20f
            cur.ensureSpace(height)
            val bounds = RectF(cur.left, cur.y, cur.right, cur.y + height)
            cur.canvas?.drawRoundRect(bounds, 4f, 4f, fill(CARD))
            cur.canvas?.drawRoundRect(bounds, 4f, 4f, stroke(BORDER, 0.5f))
            drawLayout(cur.canvas, chunkLayout, cur.left + 10, cur.y + 10)
            cur.y += height
        }
    }

    private fun drawSignatureNotes(cur: PageCursor) {
        val fonts = cur.fonts
        val notes = listOf(
            "ملاحظات:" to true,
            "يُحتسب اليوم الفندقي من الساعة 2:01 ظهراً (14:01) إلى 2:00 ظهراً من اليوم التالي." to false,
            "تاريخ المغادرة التلقائي يُحسب من إجمالي المدفوعات التراكمية مقسومة على سعر الليلة." to false,
            "أي دفعة جديدة تُحدّث تاريخ المغادرة التلقائي فوراً." to false
        ).map { (text, bold) ->
            layout(text, fonts.paint(if (bold) 10f else 9f, bold), cur.contentWidth * 0.62f)
        }
        val notesHeight = notes.sumOf { it.height }.toFloat()
        val stampTitle = layout("ختم وتوقيع الإدارة", fonts.paint(12f, true), 160f, Layout.Alignment.ALIGN_CENTER)
        val stampHeight = stampTitle.height + 40f + 1f
        val thanks = layout(
            "شكراً لاختياركم فندق مارينا - نتمنى لكم إقامة سعيدة",
            fonts.paint(10f, color = MUTED), cur.contentWidth, Layout.Alignment.ALIGN_CENTER
        )
        val height = max(notesHeight, stampHeight) + 20f + thanks.height
        cur.ensureSpace(height)
        var y = cur.y
        notes.forEach { line ->
            drawLayout(cur.canvas, line, cur.right - cur.contentWidth * 0.62f, y)
            y += line.height
        }
        drawLayout(cur.canvas, stampTitle, cur.left, cur.y)
        cur.canvas?.drawLine(
            cur.left + 20, cur.y + stampTitle.height + 40,
            cur.left + 140, cur.y + stampTitle.height + 40, stroke(TEXT_DARK, 1f)
        )
        drawLayout(cur.canvas, thanks, cur.left, cur.y + max(notesHeight, stampHeight) + 20)
        cur.y += height
    }

    private fun fill(color: Int) = Paint().apply { this.color = color; style = Paint.Style.FILL }
    private fun stroke(color: Int = BORDER, width: Float = 0.55f) = Paint().apply {
        this.color = color; style = Paint.Style.STROKE; strokeWidth = width
    }

    // ─── سجل المعلومية: نظير _handleExport في information_screen.dart ───
    // A4 أفقي، هوامش top10/sides20/bottom20، رأس جدول blue800 بخط 10
    // عريض أبيض، خلايا 9 عادية موسّطة، حدود grey400 بعرض 0.5.
    // عناوين Dart معكوسة عمداً تعويضاً عن عدم قلب الجدول، فأول عمود
    // بصرياً تاريخ الدخول وآخره # يميناً — نفس صورة Kotlin المنطقية.
    internal const val GUEST_HEADER_BG = 0xFF1565C0.toInt() // PdfColors.blue800
    internal const val GUEST_HOTEL_COLOR = 0xFF0D47A1.toInt() // PdfColors.blue900
    internal const val GUEST_GREY_800 = 0xFF424242.toInt()
    internal const val GUEST_GREY_400 = 0xFFBDBDBD.toInt()
    internal const val GUEST_HEADER_FONT = 10f
    internal const val GUEST_CELL_FONT = 9f

    /**
     * PDF سجل المعلومية بنفس تصميم Dart: ترويسة (اسم الفندق 18 عريض
     * blue900 والعنوان تحته يميناً، «سجل المعلومية» 16 وسطاً، تاريخ
     * التقرير 12 عريض ملتصق باليسار)، جدول 11 عموداً بعرض intrinsic
     * متناسب مع أوسع خلية، وتذييل تاريخ طباعة يمين وصفحة يسار
     * ملتصقين بالحواف بخط 10.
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
        requireRowCap(rows.size)
        val fonts = Fonts(context)
        val printDate = adenStamp("yyyy/MM/dd HH:mm")
        val pageW = 842f
        val pageH = 595f
        val marginX = 20f
        val contentW = pageW - 2 * marginX
        val tableBottom = pageH - 20f - 28f // هامش سفلي 20 + تذييل

        // عرض intrinsic كما TableHelper بلا columnWidths في Dart.
        val headerPaint = fonts.paint(GUEST_HEADER_FONT, true)
        val cellPaint = fonts.paint(GUEST_CELL_FONT)
        val measured = headers.indices.map { col ->
            var widest = headerPaint.measureText(headers[col])
            rows.forEach { row ->
                row[col].split("\n").forEach { line ->
                    widest = max(widest, cellPaint.measureText(line))
                }
            }
            max(24f, widest + 10f)
        }
        // الأعمدة منطقية يميناً أولاً؛ العرض لكل عمود منطقي.
        val widths = intrinsicColumnWidths(measured, contentW)
        fun cellLayout(value: String, header: Boolean, col: Int) = layout(
            value,
            fonts.paint(
                if (header) GUEST_HEADER_FONT else GUEST_CELL_FONT,
                bold = header,
                color = if (header) Color.WHITE else Color.BLACK
            ),
            widths[col] - 10,
            Layout.Alignment.ALIGN_CENTER
        )

        fun render(doc: PdfDocument?, totalPages: Int): Int {
            var pageNo = 0
            var page: PdfDocument.Page? = null
            var y = 0f
            fun finishPage() {
                page?.let { current ->
                    val canvas = current.canvas
                    val lineY = pageH - 20f - 18f
                    canvas.drawLine(marginX, lineY, pageW - marginX, lineY, stroke(GUEST_GREY_400, 0.5f))
                    // Row spaceBetween في RTL: تاريخ الطباعة يمين وصفحة يسار.
                    val paint = fonts.paint(10f)
                    val printText = "تاريخ الطباعة: $printDate"
                    val pageText = "صفحة $pageNo من $totalPages"
                    drawLayout(
                        canvas,
                        layout(printText, paint, paint.measureText(printText) + 2),
                        pageW - marginX - paint.measureText(printText), lineY + 4
                    )
                    drawLayout(
                        canvas,
                        layout(pageText, paint, paint.measureText(pageText) + 2, Layout.Alignment.ALIGN_OPPOSITE),
                        marginX, lineY + 4
                    )
                    doc?.finishPage(current)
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
                // يمين: اسم الفندق وتحته العنوان؛ وسط: العنوان؛ يسار ملتصق: التاريخ.
                val hotel = layout("فندق مارينا بلازا", fonts.paint(18f, true, GUEST_HOTEL_COLOR), third, Layout.Alignment.ALIGN_NORMAL)
                val address = layout("القاهرة - شارع أحمد قاسم", fonts.paint(12f, color = GUEST_GREY_800), third, Layout.Alignment.ALIGN_NORMAL)
                drawLayout(canvas, hotel, pageW - marginX - third, y)
                drawLayout(canvas, address, pageW - marginX - third, y + hotel.height + 2)
                drawLayout(
                    canvas,
                    layout("سجل المعلومية", fonts.paint(16f, true, GUEST_GREY_800), third, Layout.Alignment.ALIGN_CENTER),
                    marginX + third, y
                )
                val datePaint = fonts.paint(12f, true, GUEST_GREY_800)
                val dateText = "تاريخ التقرير: $printDate"
                drawLayout(
                    canvas,
                    layout(dateText, datePaint, datePaint.measureText(dateText) + 2, Layout.Alignment.ALIGN_OPPOSITE),
                    marginX, y
                )
                y += hotel.height + 2 + address.height + 10f
                canvas?.drawLine(marginX, y, pageW - marginX, y, stroke(GUEST_GREY_400, 0.5f))
                y += 10f
            }
            fun drawRow(values: List<String>, header: Boolean) {
                val probe = values.mapIndexed { col, v -> cellLayout(v, header, col) }
                val probeH = probe.maxOf { it.height } + 10f
                // صف أطول من مساحة الجدول يُقسَّم قطعاً بأسطره لا يفيض.
                if (!header && probeH > tableBottom - 90f) {
                    val lineHeight = probe.maxOf {
                        if (it.lineCount > 0) it.height.toFloat() / it.lineCount else 1f
                    }.coerceAtLeast(1f)
                    val maxLines = maxOf(1, ((tableBottom - 120f) / lineHeight).toInt())
                    val chunks = values.mapIndexed { col, v ->
                        splitByLines(v, probe[col], maxLines)
                    }
                    val chunkCount = chunks.maxOf { it.size }
                    for (chunk in 0 until chunkCount) {
                        drawRow(chunks.map { it.getOrElse(chunk) { "" } }, false)
                    }
                    return
                }
                val cells = probe
                val rowH = probeH
                if (y + rowH > tableBottom) {
                    newPage()
                    if (!header) drawRow(headers, true)
                }
                val canvas = page?.canvas
                if (header) {
                    canvas?.drawRect(RectF(marginX, y, pageW - marginX, y + rowH), fill(GUEST_HEADER_BG))
                }
                var right = pageW - marginX
                cells.forEachIndexed { col, cell ->
                    drawLayout(canvas, cell, right - widths[col] + 5, y + 5f)
                    canvas?.drawRect(
                        RectF(right - widths[col], y, right, y + rowH),
                        stroke(GUEST_GREY_400, 0.5f)
                    )
                    right -= widths[col]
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
        val file = resolveWithinDirectory(context.cacheDir, fileName)
        val doc = PdfDocument()
        try {
            render(doc, totalPages)
            file.outputStream().use { doc.writeTo(it) }
        } finally {
            doc.close()
        }
        return file
    }

    // ─── إيصال A5: نظير Receipt.generatePDF في payment_models.dart ───

    data class ReceiptData(
        val receiptNumber: String,
        val guestName: String,
        val guestPhone: String,
        val roomNumber: String,
        val amount: Double,
        val amountText: String,
        val methodLabel: String,
        val purpose: String,
        val reference: String?,
        val receivedBy: String,
        val generatedAtText: String,
        val paymentDateText: String
    )

    /** إيصال استلام A5 بهامش 16 وبنية Dart كاملة. */
    fun buildReceipt(context: Context, data: ReceiptData, fileName: String): File {
        val fonts = Fonts(context)
        val pageW = 420
        val pageH = 595
        val margin = 16f
        val width = pageW - 2 * margin
        val file = resolveWithinDirectory(context.cacheDir, fileName)
        val doc = PdfDocument()
        try {
            var pageNo = 1
            var page = doc.startPage(PdfDocument.PageInfo.Builder(pageW, pageH, pageNo).create())
            var canvas = page.canvas
            var y = margin
            // إيصال A5 ينقسم على صفحات عند طول الاسم/الغرض بدل الفيض
            // خارج الصفحة الواحدة وقصّ التوقيع/المبلغ.
            fun ensure(height: Float) {
                if (y + height > pageH - margin && y > margin) {
                    doc.finishPage(page)
                    pageNo++
                    page = doc.startPage(
                        PdfDocument.PageInfo.Builder(pageW, pageH, pageNo).create()
                    )
                    canvas = page.canvas
                    y = margin
                }
            }

            // رأس: شعار M يميناً (أول Row في RTL)، اسم الفندق وسطاً، $ يساراً.
            val headerHeight = 48f + 28f
            canvas.drawRoundRect(RectF(margin, y, margin + width, y + headerHeight), 8f, 8f, fill(PRIMARY))
            canvas.drawRoundRect(
                RectF(pageW - margin - 8 - 48, y + 14, pageW - margin - 8, y + 14 + 48),
                24f, 24f, fill(Color.WHITE)
            )
            val logo = layout("M", fonts.paint(22f, true, PRIMARY), 48f, Layout.Alignment.ALIGN_CENTER)
            drawLayout(canvas, logo, pageW - margin - 8 - 48, y + 14 + (48 - logo.height) / 2)
            canvas.drawRoundRect(
                RectF(margin + 8, y + 14, margin + 8 + 48, y + 14 + 48), 8f, 8f, fill(SECONDARY)
            )
            val dollar = layout("$", fonts.paint(22f, true, Color.WHITE), 48f, Layout.Alignment.ALIGN_CENTER)
            drawLayout(canvas, dollar, margin + 8, y + 14 + (48 - dollar.height) / 2)
            val hotelLines = listOf(
                layout("فندق مارينا بلازا", fonts.paint(16f, true, Color.WHITE), width - 112, Layout.Alignment.ALIGN_CENTER),
                layout("MARINA PLAZA HOTEL", fonts.paint(10f, color = 0xFFB3D9FF.toInt()), width - 112, Layout.Alignment.ALIGN_CENTER),
                layout("عدن - اليمن - شارع أحمد قاسم", fonts.paint(9f, color = 0xFFCCE6FF.toInt()), width - 112, Layout.Alignment.ALIGN_CENTER),
                layout("+967-2-324457", fonts.paint(9f, color = 0xFFCCE6FF.toInt()), width - 112, Layout.Alignment.ALIGN_CENTER)
            )
            var hy = y + 14
            hotelLines.forEachIndexed { i, line ->
                drawLayout(canvas, line, margin + 56, hy)
                hy += line.height + if (i < 2) 3 else 0
            }
            y += headerHeight + 14

            // عنوان الإيصال + الرقم.
            val title = layout("إيصال استلام نقدي", fonts.paint(13f, true, PRIMARY), width / 2)
            val number = layout(
                "رقم: ${data.receiptNumber}", fonts.paint(10f, color = TEXT_LIGHT),
                width / 2, Layout.Alignment.ALIGN_OPPOSITE
            )
            val titleHeight = max(title.height, number.height) + 16f
            ensure(titleHeight + 10)
            canvas.drawRoundRect(RectF(margin, y, margin + width, y + titleHeight), 6f, 6f, fill(BACKGROUND_LIGHT))
            canvas.drawRoundRect(RectF(margin, y, margin + width, y + titleHeight), 6f, 6f, stroke(0xFFE6E6E6.toInt(), 0.5f))
            drawLayout(canvas, title, margin + width / 2, y + 8)
            drawLayout(canvas, number, margin, y + 8)
            y += titleHeight + 10

            // تفاصيل: تسمية عريضة 11 (flex2 يمين) وقيمة 11 (flex3).
            val details = mutableListOf(
                "رقم الإيصال" to data.receiptNumber,
                "التاريخ والوقت" to data.generatedAtText,
                "تاريخ الدفع" to data.paymentDateText,
                "استلم من" to data.guestName
            )
            if (data.guestPhone.isNotBlank()) details += "رقم الهاتف" to data.guestPhone.trim()
            if (data.roomNumber.isNotBlank()) details += "رقم الغرفة" to data.roomNumber.trim()
            details += "مقابل" to data.purpose
            details += "طريقة الدفع" to data.methodLabel
            data.reference?.trim()?.takeIf { it.isNotEmpty() }?.let { details += "رقم المرجع" to it }
            details += "الموظف المسؤول" to data.receivedBy

            val labelWidth = (width - 24 - 10) * 2 / 5
            val valueWidth = (width - 24 - 10) * 3 / 5
            val detailLayouts = details.map { (label, value) ->
                layout(label, fonts.paint(11f, true), labelWidth) to
                    layout(value, fonts.paint(11f), valueWidth)
            }
            detailLayouts.forEachIndexed { i, (label, value) ->
                val rowHeight = max(label.height, value.height) + 22f
                ensure(rowHeight)
                canvas.drawRoundRect(
                    RectF(margin, y, margin + width, y + rowHeight), 8f, 8f,
                    stroke(0xFFE0E0E0.toInt(), 0.5f)
                )
                drawLayout(canvas, label, margin + width - 12 - labelWidth, y + 11)
                drawLayout(canvas, value, margin + 12, y + 11)
                y += rowHeight + if (i < detailLayouts.lastIndex) 1f else 10f
            }

            // المبلغ البارز بتدرج أزرق.
            val amountLabel = layout(
                "المبلغ المدفوع", fonts.paint(11f, color = 0xFFCCE6FF.toInt()),
                width - 32, Layout.Alignment.ALIGN_CENTER
            )
            val amountValue = layout(
                amountWithYemeniRiyal(data.amountText), fonts.paint(22f, true, Color.WHITE),
                width - 32, Layout.Alignment.ALIGN_CENTER
            )
            val amountWords = layout(
                formatYemeniAmount(data.amount), fonts.paint(9f, color = 0xFFD9EBFF.toInt()),
                width - 32, Layout.Alignment.ALIGN_CENTER
            )
            val amountHeight = 28f + amountLabel.height + 6 + amountValue.height + 6 + amountWords.height
            ensure(amountHeight + 18)
            val gradient = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                shader = android.graphics.LinearGradient(
                    margin + width, y, margin, y,
                    0xFF0554A8.toInt(), 0xFF0D73C7.toInt(),
                    android.graphics.Shader.TileMode.CLAMP
                )
            }
            canvas.drawRoundRect(RectF(margin, y, margin + width, y + amountHeight), 8f, 8f, gradient)
            var ay = y + 14
            drawLayout(canvas, amountLabel, margin + 16, ay); ay += amountLabel.height + 6
            drawLayout(canvas, amountValue, margin + 16, ay); ay += amountValue.height + 6
            drawLayout(canvas, amountWords, margin + 16, ay)
            y += amountHeight + 18

            // توقيع النزيل يميناً وختم الفندق يساراً.
            val half = width / 2
            ensure(120f)
            val signTitle = layout("توقيع النزيل", fonts.paint(11f, true), half, Layout.Alignment.ALIGN_CENTER)
            val signName = layout(data.guestName, fonts.paint(10f, color = TEXT_LIGHT), half, Layout.Alignment.ALIGN_CENTER)
            drawLayout(canvas, signTitle, margin + half, y)
            drawLayout(canvas, signName, margin + half, y + signTitle.height + 6)
            val signLineY = y + signTitle.height + 6 + signName.height + 24
            canvas.drawLine(
                margin + half + (half - 120) / 2, signLineY,
                margin + half + (half + 120) / 2, signLineY, stroke(TEXT_LIGHT, 1f)
            )
            val stampTitle = layout("ختم الفندق", fonts.paint(11f, true), half, Layout.Alignment.ALIGN_CENTER)
            drawLayout(canvas, stampTitle, margin, y)
            val stampTop = y + stampTitle.height + 8
            canvas.drawRoundRect(
                RectF(margin + (half - 64) / 2, stampTop, margin + (half + 64) / 2, stampTop + 64),
                32f, 32f, stroke(PRIMARY, 2f)
            )
            val stampText = layout("ختم", fonts.paint(9f, color = TEXT_LIGHT), 64f, Layout.Alignment.ALIGN_CENTER)
            drawLayout(canvas, stampText, margin + (half - 64) / 2, stampTop + (64 - stampText.height) / 2)
            y = max(signLineY, stampTop + 64) + 14

            // تذييل شكر.
            val thanks = layout(
                "شكراً لتعاملكم معنا - نتطلع لخدمتكم مرة أخرى",
                fonts.paint(9f, color = TEXT_LIGHT), width, Layout.Alignment.ALIGN_CENTER
            )
            ensure(thanks.height + 12f)
            canvas.drawRoundRect(
                RectF(margin, y, margin + width, y + thanks.height + 12), 4f, 4f, fill(BACKGROUND_LIGHT)
            )
            drawLayout(canvas, thanks, margin, y + 6)

            doc.finishPage(page)
            file.outputStream().use { doc.writeTo(it) }
        } finally {
            doc.close()
        }
        return file
    }

    /**
     * نظير formatYemeniAmount في arabic_amount_formatter.dart — مع قاعدة
     * المالك: ريالات كاملة فقط، فالكسر يُقتطع نحو الصفر كما في المبلغ
     * الرقمي (CurrencyFormatter) لا يُقرَّب، حتى لا يختلف المبلغ
     * بالحروف عن المبلغ بالأرقام في الإيصال نفسه.
     */
    internal fun formatYemeniAmount(amount: Double): String {
        val whole = if (amount.isNaN() || amount.isInfinite()) 0L else amount.toLong()
        val words = convertNumberToArabicWords(whole)
        return "$words ريال يمني فقط"
    }

    private fun convertNumberToArabicWords(number: Long): String {
        if (number == 0L) return "صفر"
        if (number < 0) return "سالب ${convertNumberToArabicWords(-number)}"
        val segments = mutableListOf<String>()
        var remainder = number
        // مقاييس فوق المليون: مليار/تريليون/كوادريليون — مبلغ فوق
        // 999,999,999 لا ينهار ولا يخرج بحروف خاطئة.
        val scales = listOf(
            1_000_000_000_000_000L to Triple("كوادريليون", "كوادريليونان", "كوادريليونات"),
            1_000_000_000_000L to Triple("تريليون", "تريليونان", "تريليونات"),
            1_000_000_000L to Triple("مليار", "ملياران", "مليارات")
        )
        for ((scale, names) in scales) {
            val part = remainder / scale
            if (part > 0) {
                segments += formatWithScale(part, names.first, names.second, names.third)
                remainder %= scale
            }
        }
        val million = remainder / 1_000_000
        if (million > 0) {
            segments += formatWithScale(million, "مليون", "مليونان", "ملايين")
            remainder %= 1_000_000
        }
        val thousand = remainder / 1_000
        if (thousand > 0) {
            segments += formatWithScale(thousand, "ألف", "ألفان", "آلاف")
            remainder %= 1_000
        }
        if (remainder > 0) segments += convertBelowThousand(remainder)
        return segments.joinToString(" و ")
    }

    private fun formatWithScale(value: Long, singular: String, dual: String, plural: String): String {
        if (value == 1L) return singular
        if (value == 2L) return dual
        val words = convertBelowThousand(value)
        return if (value in 3..10) "$words $plural" else "$words $singular"
    }

    private fun convertBelowThousand(number: Long): String {
        val hundreds = (number / 100).toInt()
        val remainder = (number % 100).toInt()
        val parts = mutableListOf<String>()
        if (hundreds > 0) parts += HUNDREDS[hundreds]
        if (remainder > 0) {
            val words = convertBelowHundred(remainder)
            if (words.isNotEmpty()) parts += words
        }
        return parts.joinToString(" و ")
    }

    private fun convertBelowHundred(number: Int): String = when {
        number == 0 -> ""
        number < 10 -> UNITS[number]
        number == 10 -> "عشرة"
        number < 20 -> TEENS[number - 11]
        else -> {
            val tens = TENS[number / 10]
            val units = number % 10
            if (units == 0) tens else "${UNITS[units]} و$tens"
        }
    }

    private val UNITS = listOf("", "واحد", "اثنان", "ثلاثة", "أربعة", "خمسة", "ستة", "سبعة", "ثمانية", "تسعة")
    private val TEENS = listOf(
        "أحد عشر", "اثنا عشر", "ثلاثة عشر", "أربعة عشر", "خمسة عشر",
        "ستة عشر", "سبعة عشر", "ثمانية عشر", "تسعة عشر"
    )
    private val TENS = listOf("", "", "عشرون", "ثلاثون", "أربعون", "خمسون", "ستون", "سبعون", "ثمانون", "تسعون")
    private val HUNDREDS = listOf(
        "", "مائة", "مائتان", "ثلاثمائة", "أربعمائة",
        "خمسمائة", "ستمائة", "سبعمائة", "ثمانمائة", "تسعمائة"
    )

    // ─── فاتورة A4: نظير Invoice.generatePDF في payment_models.dart ───
    internal const val INVOICE_PRIMARY = 0xFF21456E.toInt() // PdfColor(0.13,0.27,0.45)
    internal const val INVOICE_ACCENT = 0xFF2E85BD.toInt() // PdfColor(0.18,0.52,0.74)
    private const val INVOICE_LIGHT = 0xFFF5F7FA.toInt()
    private const val INVOICE_BORDER = 0xFFD9DEE6.toInt()
    private const val INVOICE_TEXT_DARK = 0xFF26262E.toInt()
    private const val INVOICE_TEXT_LIGHT = 0xFF8C949E.toInt()
    private const val INVOICE_GREEN = 0xFF299952.toInt()
    private const val INVOICE_RED = 0xFFC73333.toInt()
    private const val INVOICE_GOLD = 0xFFBF941A.toInt()

    data class InvoicePayment(
        val dateText: String,
        val method: String,
        val reference: String,
        val amountText: String,
        val statusText: String,
        val statusColor: Int
    )

    data class InvoiceData(
        val invoiceNumber: String,
        val guestName: String,
        val guestPhone: String,
        val roomNumber: String,
        val checkinText: String,
        val checkoutText: String,
        val nights: Int,
        val roomRateText: String,
        val totalText: String,
        val paidText: String,
        val remainingAmount: Double,
        val remainingText: String,
        val payments: List<InvoicePayment>,
        val generatedDateText: String,
        /**
         * صفوف تفصيل التخفيض/الزيادة (قبل، المبلغ، الصافي
         * بمعادلته) — فارغة بلا تخفيض ولا زيادة فيبقى سطر
         * إجمالي الفاتورة وحده. تُعرض لكل المستخدمين.
         */
        val priceBreakdownRows: List<Pair<String, String>> = emptyList()
    )

    /**
     * فاتورة/كشف A4 بهامش 20: رأس كحلي كامل أول صفحة ومختصر بعدها،
     * بطاقتا عميل/إقامة، جدول تفاصيل، جدول مدفوعات، ملخص مالي،
     * وتذييل صفحة — بنية Invoice في Dart.
     */
    fun buildInvoice(context: Context, data: InvoiceData, fileName: String): File {
        requireRowCap(data.payments.size)
        val fonts = Fonts(context)
        val stamp = adenStamp("yyyy-MM-dd HH:mm")
        // محتوى بلا رأس التقرير العام: رأس/تذييل الفاتورة خاصان.
        fun render(cur: PageCursor) {
            cur.newPage()
            drawInvoiceHeader(cur, data, firstPage = true)
            drawInvoiceCards(cur, data)
            cur.y += 14
            drawSectionTitle(cur, "تفاصيل الفاتورة", PdfTitleStyle.INVOICE_SECTION)
            cur.y += 6
            drawTable(
                cur,
                PdfTable(
                    headers = listOf("البيان", "الكمية", "السعر", "الإجمالي"),
                    rows = listOf(
                        listOf(
                            "إقامة — غرفة ${data.roomNumber}",
                            "${data.nights} ليلة",
                            amountWithRiyal(data.roomRateText),
                            amountWithRiyal(data.totalText)
                        )
                    ),
                    columnWeights = listOf(3f, 1.5f, 1.5f, 1.5f),
                    alignments = List(4) { PdfAlign.CENTER },
                    headerColor = INVOICE_PRIMARY,
                    headerFontSize = 10f,
                    cellFontSize = 10f,
                    cellBold = false,
                    headerPaddingV = 8f,
                    cellPaddingV = 8f,
                    cellPaddingH = 10f,
                    borderColor = INVOICE_BORDER,
                    outerBorderColor = INVOICE_BORDER,
                    stripeRows = false
                ),
                cur.left, cur.contentWidth
            )
            if (data.payments.isNotEmpty()) {
                cur.y += 14
                drawSectionTitle(
                    cur, "سجل المدفوعات المفصّل (${data.payments.size} دفعة)",
                    PdfTitleStyle.INVOICE_SECTION
                )
                cur.y += 6
                drawInvoicePaymentsTable(cur, data)
            }
            cur.y += 14
            drawInvoiceSummary(cur, data)
            cur.y += 14
            drawInvoiceThanks(cur, data)
            cur.finishPage()
        }
        fun newCursor(doc: PdfDocument?, total: Int) = PageCursor(
            doc, fonts, stamp, total,
            margin = 20f, top = 20f, bottom = PAGE_HEIGHT - 20f - 52f, footer = false
        ).also { cursor ->
            cursor.footerDrawer = { c, pageNo, pages -> drawInvoiceFooter(c, pageNo, pages) }
            cursor.onNewPage = { c -> drawInvoiceHeader(c, data, firstPage = false) }
        }
        val measurement = newCursor(null, 0)
        render(measurement)
        val file = resolveWithinDirectory(context.cacheDir, fileName)
        val doc = PdfDocument()
        val cursor = newCursor(doc, measurement.pageNo)
        try {
            render(cursor)
            file.outputStream().use { doc.writeTo(it) }
        } finally {
            cursor.finishPage()
            doc.close()
        }
        return file
    }

    private fun drawInvoiceFooter(cur: PageCursor, pageNo: Int, totalPages: Int) {
        val canvas = cur.canvas ?: return
        val top = PAGE_HEIGHT - 20f - 42f
        canvas.drawRoundRect(RectF(cur.left, top, cur.right, top + 32), 6f, 6f, fill(INVOICE_LIGHT))
        canvas.drawRoundRect(RectF(cur.left, top, cur.right, top + 32), 6f, 6f, stroke(INVOICE_BORDER, 0.5f))
        val contact = layout(
            "مارينا هوتل | 9677734587456", cur.fonts.paint(9f, color = INVOICE_TEXT_LIGHT),
            cur.contentWidth / 2
        )
        val pageLabel = layout(
            "صفحة $pageNo من $totalPages", cur.fonts.paint(9f, true, INVOICE_PRIMARY),
            cur.contentWidth / 2, Layout.Alignment.ALIGN_OPPOSITE
        )
        drawLayout(canvas, contact, cur.right - 14 - cur.contentWidth / 2, top + 8)
        drawLayout(canvas, pageLabel, cur.left + 14, top + 8)
    }

    private fun drawInvoiceHeader(cur: PageCursor, data: InvoiceData, firstPage: Boolean) {
        val fonts = cur.fonts
        if (!firstPage) {
            val height = 34f
            cur.canvas?.drawRoundRect(RectF(cur.left, cur.y, cur.right, cur.y + height), 6f, 6f, fill(INVOICE_PRIMARY))
            val hotel = layout("فندق مارينا بلازا", fonts.paint(11f, true, Color.WHITE), cur.contentWidth / 2)
            val cont = layout("— كشف حساب (متابعة)", fonts.paint(9f, color = 0xFFCCE0F2.toInt()), cur.contentWidth / 2)
            val number = layout(
                "رقم: ${data.invoiceNumber}", fonts.paint(9f, color = 0xFFCCE0F2.toInt()),
                cur.contentWidth / 2, Layout.Alignment.ALIGN_OPPOSITE
            )
            drawLayout(cur.canvas, hotel, cur.right - 12 - cur.contentWidth / 2, cur.y + 8)
            drawLayout(
                cur.canvas, cont,
                cur.right - 12 - fonts.paint(11f, true).measureText("فندق مارينا بلازا") - 8 - cur.contentWidth / 2,
                cur.y + 10
            )
            drawLayout(cur.canvas, number, cur.left + 12, cur.y + 10)
            cur.y += height + 10
            return
        }
        val height = 92f
        cur.canvas?.drawRoundRect(RectF(cur.left, cur.y, cur.right, cur.y + height), 12f, 12f, fill(INVOICE_PRIMARY))
        // شعار M أقصى اليمين.
        cur.canvas?.drawRoundRect(
            RectF(cur.right - 20 - 52, cur.y + 20, cur.right - 20, cur.y + 72), 26f, 26f, fill(Color.WHITE)
        )
        val logo = layout("M", fonts.paint(24f, true, INVOICE_PRIMARY), 52f, Layout.Alignment.ALIGN_CENTER)
        drawLayout(cur.canvas, logo, cur.right - 20 - 52, cur.y + 20 + (52 - logo.height) / 2)
        val hotel = layout("فندق مارينا بلازا", fonts.paint(20f, true, Color.WHITE), 220f)
        val hotelEn = layout("MARINA PLAZA HOTEL", fonts.paint(9f, color = 0xFFB3D1F2.toInt()), 220f)
        val city = layout("عدن - اليمن", fonts.paint(9f, color = 0xFFBFD9F2.toInt()), 220f)
        var hy = cur.y + 20
        drawLayout(cur.canvas, hotel, cur.right - 86 - 220, hy); hy += hotel.height + 2
        drawLayout(cur.canvas, hotelEn, cur.right - 86 - 220, hy); hy += hotelEn.height
        drawLayout(cur.canvas, city, cur.right - 86 - 220, hy)
        // شارة كشف حساب ذهبية + الرقم + التاريخ يساراً.
        val badge = layout("كشف حساب", fonts.paint(13f, true, Color.WHITE), 120f, Layout.Alignment.ALIGN_OPPOSITE)
        val badgeWidth = fonts.paint(13f, true).measureText("كشف حساب") + 28
        cur.canvas?.drawRoundRect(
            RectF(cur.left + 20, cur.y + 20, cur.left + 20 + badgeWidth, cur.y + 20 + badge.height + 10),
            6f, 6f, fill(INVOICE_GOLD)
        )
        drawLayout(cur.canvas, badge, cur.left + 20 + 14, cur.y + 25)
        val number = layout(
            "رقم: ${data.invoiceNumber}", fonts.paint(10f, color = 0xFFBFD9F2.toInt()),
            180f, Layout.Alignment.ALIGN_OPPOSITE
        )
        val date = layout(
            data.generatedDateText, fonts.paint(9f, color = 0xFFA6C7EB.toInt()),
            180f, Layout.Alignment.ALIGN_OPPOSITE
        )
        drawLayout(cur.canvas, number, cur.left + 20, cur.y + 20 + badge.height + 16)
        drawLayout(cur.canvas, date, cur.left + 20, cur.y + 20 + badge.height + 16 + number.height)
        cur.y += height + 14
    }

    private fun drawInvoiceCards(cur: PageCursor, data: InvoiceData) {
        val gap = 10f
        val cardWidth = (cur.contentWidth - gap) / 2
        val customer = listOf(
            "الاسم" to data.guestName,
            "الهاتف" to data.guestPhone.ifEmpty { "—" },
            "الغرفة" to data.roomNumber
        )
        val stay = listOf(
            "الوصول" to data.checkinText,
            "المغادرة" to data.checkoutText,
            "الليالي" to "${data.nights} ليلة",
            "سعر الليلة" to amountWithRiyal(data.roomRateText)
        )
        fun cardHeight(rows: List<Pair<String, String>>): Float {
            val titleH = layout("عنوان", cur.fonts.paint(11f, true), cardWidth - 24).height + 10f
            val rowsH = rows.sumOf { (label, value) ->
                max(
                    layout(label, cur.fonts.paint(10f), cardWidth / 2).height,
                    layout(value, cur.fonts.paint(10f, true), cardWidth / 2).height
                ) + 5
            } - 5
            return 24f + titleH + 8f + rowsH
        }
        val height = max(cardHeight(customer), cardHeight(stay))
        cur.ensureSpace(height)
        // Row في RTL: بطاقة العميل يميناً والإقامة يساراً.
        drawInvoiceInfoCard(cur, "بيانات العميل", INVOICE_PRIMARY, customer, cur.right - cardWidth, cardWidth, height)
        drawInvoiceInfoCard(cur, "تفاصيل الإقامة", INVOICE_ACCENT, stay, cur.left, cardWidth, height)
        cur.y += height
    }

    private fun drawInvoiceInfoCard(
        cur: PageCursor, title: String, titleColor: Int,
        rows: List<Pair<String, String>>, left: Float, width: Float, height: Float
    ) {
        val fonts = cur.fonts
        val bounds = RectF(left, cur.y, left + width, cur.y + height)
        cur.canvas?.drawRoundRect(bounds, 8f, 8f, fill(Color.WHITE))
        cur.canvas?.drawRoundRect(bounds, 8f, 8f, stroke(INVOICE_BORDER, 0.5f))
        val titleLayout = layout(title, fonts.paint(11f, true, Color.WHITE), width - 44)
        cur.canvas?.drawRoundRect(
            RectF(left + 12, cur.y + 12, left + width - 12, cur.y + 12 + titleLayout.height + 10),
            4f, 4f, fill(titleColor)
        )
        drawLayout(cur.canvas, titleLayout, left + 12, cur.y + 17)
        var y = cur.y + 12 + titleLayout.height + 10 + 8
        rows.forEachIndexed { i, (label, value) ->
            val labelLayout = layout(label, fonts.paint(10f, color = INVOICE_TEXT_LIGHT), width / 2)
            val valueLayout = layout(
                value, fonts.paint(10f, true, INVOICE_TEXT_DARK), width / 2,
                Layout.Alignment.ALIGN_OPPOSITE
            )
            drawLayout(cur.canvas, labelLayout, left + width - 12 - width / 2, y)
            drawLayout(cur.canvas, valueLayout, left + 12, y)
            y += max(labelLayout.height, valueLayout.height) + if (i < rows.lastIndex) 5 else 0
        }
    }

    private fun drawInvoicePaymentsTable(cur: PageCursor, data: InvoiceData) {
        val table = PdfTable(
            headers = listOf("#", "التاريخ", "طريقة الدفع", "المرجع", "المبلغ", "الحالة"),
            rows = data.payments.mapIndexed { i, p ->
                listOf("${i + 1}", p.dateText, p.method, p.reference, amountWithRiyal(p.amountText), p.statusText)
            },
            totalRow = listOf("", "", "", "الإجمالي المدفوع", amountWithRiyal(data.paidText), ""),
            columnWeights = listOf(0.6f, 2.4f, 2.2f, 2.0f, 1.8f, 1.4f),
            alignments = listOf(
                PdfAlign.CENTER, PdfAlign.CENTER, PdfAlign.RIGHT,
                PdfAlign.CENTER, PdfAlign.CENTER, PdfAlign.CENTER
            ),
            headerColor = INVOICE_ACCENT,
            headerFontSize = 9.5f,
            cellFontSize = 9.5f,
            cellBold = false,
            headerPaddingV = 7f,
            cellPaddingV = 7f,
            cellPaddingH = 6f,
            borderColor = INVOICE_BORDER,
            outerBorderColor = INVOICE_BORDER,
            stripeRows = false,
            cellColorOverrides = data.payments.mapIndexed { i, p -> (i to 5) to p.statusColor }.toMap() +
                data.payments.indices.map { i -> (i to 4) to INVOICE_TEXT_DARK },
            boldRowIndices = data.payments.indices.toSet() + data.payments.size
        )
        drawTable(cur, table, cur.left, cur.contentWidth)
    }

    private fun drawInvoiceSummary(cur: PageCursor, data: InvoiceData) {
        val fonts = cur.fonts
        // عند وجود تخفيض/زيادة: قبل، ثم المبلغ، ثم الصافي
        // بمعادلته الصريحة (18,000 − 3,000 = 15,000).
        val totalRows = if (data.priceBreakdownRows.isNotEmpty()) {
            data.priceBreakdownRows.map { (label, value) ->
                Triple(label, amountWithRiyal(value), INVOICE_TEXT_DARK)
            }
        } else {
            listOf(
                Triple(
                    "إجمالي الفاتورة",
                    amountWithRiyal(data.totalText),
                    INVOICE_TEXT_DARK
                )
            )
        }
        val rows = totalRows + Triple(
            "المدفوع", amountWithRiyal(data.paidText), INVOICE_GREEN
        )
        val rowLayouts = rows.map { (label, value, color) ->
            layout(label, fonts.paint(11f, color = INVOICE_TEXT_LIGHT), cur.contentWidth / 2) to
                layout(value, fonts.paint(12f, true, color), cur.contentWidth / 2, Layout.Alignment.ALIGN_OPPOSITE)
        }
        val remainingColor = if (data.remainingAmount > 0) INVOICE_RED else INVOICE_GREEN
        val remainingBg = if (data.remainingAmount > 0) 0xFFFFEDED.toInt() else 0xFFEBFAED.toInt()
        val remLabel = layout("المتبقي", fonts.paint(12f, true, remainingColor), cur.contentWidth / 2)
        val remValue = layout(
            amountWithRiyal(data.remainingText), fonts.paint(14f, true, remainingColor),
            cur.contentWidth / 2, Layout.Alignment.ALIGN_OPPOSITE
        )
        val height = 28f + rowLayouts.sumOf { max(it.first.height, it.second.height) + 14 } +
            max(remLabel.height, remValue.height) + 16f
        cur.ensureSpace(height)
        val bounds = RectF(cur.left, cur.y, cur.right, cur.y + height)
        cur.canvas?.drawRoundRect(bounds, 8f, 8f, fill(INVOICE_LIGHT))
        cur.canvas?.drawRoundRect(bounds, 8f, 8f, stroke(INVOICE_BORDER, 0.5f))
        var y = cur.y + 14
        rowLayouts.forEach { (label, value) ->
            drawLayout(cur.canvas, label, cur.right - 14 - cur.contentWidth / 2, y)
            drawLayout(cur.canvas, value, cur.left + 14, y)
            y += max(label.height, value.height)
            cur.canvas?.drawLine(cur.left + 14, y + 7, cur.right - 14, y + 7, stroke(INVOICE_BORDER, 0.5f))
            y += 14
        }
        val remHeight = max(remLabel.height, remValue.height) + 16f
        cur.canvas?.drawRoundRect(
            RectF(cur.left + 14, y, cur.right - 14, y + remHeight), 6f, 6f, fill(remainingBg)
        )
        cur.canvas?.drawRoundRect(
            RectF(cur.left + 14, y, cur.right - 14, y + remHeight), 6f, 6f, stroke(remainingColor, 0.5f)
        )
        drawLayout(cur.canvas, remLabel, cur.right - 26 - cur.contentWidth / 2, y + 8)
        drawLayout(cur.canvas, remValue, cur.left + 26, y + 8)
        cur.y += height
    }

    private fun drawInvoiceThanks(cur: PageCursor, data: InvoiceData) {
        val fonts = cur.fonts
        val title = layout("شكراً لاختياركم فندق مارينا بلازا", fonts.paint(11f, true, INVOICE_PRIMARY), cur.contentWidth / 2)
        val subtitle = layout("نتطلع لخدمتكم مرة أخرى", fonts.paint(9f, color = INVOICE_TEXT_LIGHT), cur.contentWidth / 2)
        val date = layout(
            "تاريخ الإصدار: ${data.generatedDateText}",
            fonts.paint(9f, color = INVOICE_TEXT_LIGHT),
            cur.contentWidth / 2, Layout.Alignment.ALIGN_OPPOSITE
        )
        val height = 28f + title.height + 2 + subtitle.height
        cur.ensureSpace(height)
        val bounds = RectF(cur.left, cur.y, cur.right, cur.y + height)
        cur.canvas?.drawRoundRect(bounds, 8f, 8f, fill(INVOICE_LIGHT))
        cur.canvas?.drawRoundRect(bounds, 8f, 8f, stroke(INVOICE_BORDER, 0.5f))
        drawLayout(cur.canvas, title, cur.right - 20 - cur.contentWidth / 2, cur.y + 14)
        drawLayout(cur.canvas, subtitle, cur.right - 20 - cur.contentWidth / 2, cur.y + 14 + title.height + 2)
        drawLayout(cur.canvas, date, cur.left + 20, cur.y + 14)
        cur.y += height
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

    /**
     * طباعة فعلية عبر Android PrintManager — لا مشاركة متنكرة باسم
     * طباعة. تُرسم صفحات PDF القائم بـPdfRenderer داخل محول الطباعة،
     * مع احترام نطاقات الصفحات التي يختارها المستخدم في حوار النظام.
     */
    fun printPdf(context: Context, file: File, title: String) {
        require(file.isFile && file.length() > 0) { "ملف PDF غير موجود للطباعة" }
        val printManager = context.getSystemService(Context.PRINT_SERVICE) as? PrintManager
            ?: error("خدمة الطباعة غير متاحة على هذا الجهاز")
        val attributes = PrintAttributes.Builder()
            .setMediaSize(PrintAttributes.MediaSize.ISO_A4)
            .setResolution(PrintAttributes.Resolution("marina-pdf", "marina-pdf", 300, 300))
            .setMinMargins(PrintAttributes.Margins.NO_MARGINS)
            .build()
        printManager.print(title, PdfFilePrintAdapter(file, title), attributes)
    }

    private class PdfFilePrintAdapter(
        private val file: File,
        private val title: String
    ) : PrintDocumentAdapter() {
        private var descriptor: ParcelFileDescriptor? = null
        private var renderer: PdfRenderer? = null

        override fun onLayout(
            oldAttributes: PrintAttributes?,
            newAttributes: PrintAttributes,
            cancellationSignal: CancellationSignal?,
            callback: LayoutResultCallback,
            extras: Bundle?
        ) {
            if (cancellationSignal?.isCanceled == true) {
                callback.onLayoutCancelled()
                return
            }
            try {
                closeRenderer()
                descriptor = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
                renderer = PdfRenderer(descriptor!!)
                val info = PrintDocumentInfo.Builder(file.name)
                    .setContentType(PrintDocumentInfo.CONTENT_TYPE_DOCUMENT)
                    .setPageCount(renderer!!.pageCount)
                    .build()
                callback.onLayoutFinished(info, oldAttributes != newAttributes)
            } catch (e: Exception) {
                callback.onLayoutFailed(e.message ?: "تعذر تجهيز PDF للطباعة")
            }
        }

        override fun onWrite(
            pages: Array<out PageRange>,
            destination: ParcelFileDescriptor,
            cancellationSignal: CancellationSignal?,
            callback: WriteResultCallback
        ) {
            val activeRenderer = renderer
            if (activeRenderer == null) {
                callback.onWriteFailed("لم يُجهز PDF للطباعة")
                return
            }
            val written = mutableListOf<PageRange>()
            try {
                val document = PdfDocument()
                try {
                    for (pageIndex in 0 until activeRenderer.pageCount) {
                        if (cancellationSignal?.isCanceled == true) {
                            callback.onWriteCancelled()
                            return
                        }
                        if (!pages.any { pageIndex in it.start..it.end }) continue
                        activeRenderer.openPage(pageIndex).use { page ->
                            // 2x من نقاط PDF توازن وضوح الطباعة والذاكرة.
                            val bitmap = Bitmap.createBitmap(
                                (page.width * 2).coerceAtLeast(1),
                                (page.height * 2).coerceAtLeast(1),
                                Bitmap.Config.ARGB_8888
                            )
                            try {
                                bitmap.eraseColor(Color.WHITE)
                                page.render(
                                    bitmap,
                                    null,
                                    null,
                                    PdfRenderer.Page.RENDER_MODE_FOR_PRINT
                                )
                                val info = PdfDocument.PageInfo.Builder(
                                    page.width,
                                    page.height,
                                    pageIndex + 1
                                ).create()
                                val printedPage = document.startPage(info)
                                printedPage.canvas.drawBitmap(
                                    bitmap,
                                    null,
                                    RectF(
                                        0f,
                                        0f,
                                        page.width.toFloat(),
                                        page.height.toFloat()
                                    ),
                                    Paint(Paint.FILTER_BITMAP_FLAG)
                                )
                                document.finishPage(printedPage)
                            } finally {
                                bitmap.recycle()
                            }
                        }
                        written += PageRange(pageIndex, pageIndex)
                    }
                    FileOutputStream(destination.fileDescriptor).use { output ->
                        document.writeTo(output)
                    }
                } finally {
                    document.close()
                }
                if (written.isEmpty()) {
                    callback.onWriteFailed("لم تُختر صفحات للطباعة")
                } else {
                    callback.onWriteFinished(written.toTypedArray())
                }
            } catch (e: Exception) {
                callback.onWriteFailed(e.message ?: "فشلت طباعة $title")
            }
        }

        override fun onFinish() {
            closeRenderer()
        }

        private fun closeRenderer() {
            runCatching { renderer?.close() }
            renderer = null
            runCatching { descriptor?.close() }
            descriptor = null
        }
    }

    /** مشاركة أي ملف مولد (PDF/CSV) كمرفق فعلي لا كنص داخل الرسالة. */
    fun shareFile(context: Context, file: File, title: String, mime: String) {
        val uri: Uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_STREAM, uri)
            putExtra(Intent.EXTRA_SUBJECT, title)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(Intent.createChooser(intent, title))
    }

    /** كتابة CSV في cache كمرفق ملف قابل للمشاركة/الحفظ. */
    fun writeTextFile(context: Context, fileName: String, text: String): File {
        val file = resolveWithinDirectory(context.cacheDir, fileName)
        file.writeText(text, Charsets.UTF_8)
        return file
    }

    /** نسخ ملف مولد إلى وجهة اختارها المستخدم بـCreateDocument. */
    fun copyFileToUri(context: Context, source: File, destination: Uri) {
        val output = context.contentResolver.openOutputStream(destination, "wt")
            ?: error("تعذر فتح وجهة الحفظ")
        output.use { out ->
            source.inputStream().use { input -> input.copyTo(out) }
        }
    }

    /** كتابة نص (CSV) مباشرة إلى وجهة CreateDocument. */
    fun writeTextToUri(context: Context, destination: Uri, text: String) {
        val output = context.contentResolver.openOutputStream(destination, "wt")
            ?: error("تعذر فتح وجهة الحفظ")
        output.use { it.write(text.toByteArray(Charsets.UTF_8)) }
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

    /**
     * مصرف كتابة PDF: اسم وارد (نزيل/موظف/عنوان) قد يحمل `../`
     * أو فواصل Windows فيكتب خارج cache. يُؤخذ آخر مقطع فقط،
     * ويُتحقق أن الأب القانوني هو المجلد نفسه؛ أي هروب يرمي
     * صراحة بدل كتابة صامتة فوق ملف آخر.
     */
    internal fun resolveWithinDirectory(dir: File, fileName: String): File {
        val lastSegment = fileName.substringAfterLast('/').substringAfterLast('\\')
        val cleaned = lastSegment
            .map { ch ->
                if (ch.code < 0x20 || ch in "\\/:*?\"<>|") '_' else ch
            }
            .joinToString("")
            .trim()
            .trimStart('.')
            .trimEnd('.', ' ')
        val safeName = cleaned.ifBlank { "report.pdf" }
        val dest = File(dir, safeName)
        require(dest.canonicalFile.parentFile == dir.canonicalFile) {
            "اسم ملف PDF غير آمن"
        }
        return dest
    }

    /**
     * Report file name — Dart `generateFileName`: أحرف محظورة في
     * أنظمة الملفات تُستبدل بمسافة ثم شرطة، فلا يكسر اسم نزيل فيه
     * `/` مسار الملف.
     */
    fun generateFileName(title: String): String {
        val sanitized = title
            .replace(Regex("[\\\\/:*?\"<>|\\u0000-\\u001F]"), " ")
            .replace(Regex("\\s+"), "-")
            .trim('-')
        val safeTitle = sanitized.ifEmpty { "report" }
        val stamp = adenStamp("yyyyMMdd_HHmm")
        return "$safeTitle-$stamp.pdf"
    }
}
