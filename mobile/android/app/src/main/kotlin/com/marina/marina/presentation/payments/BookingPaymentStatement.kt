package com.marina.marina.presentation.payments

import androidx.compose.material3.MaterialTheme

import androidx.compose.material.icons.automirrored.filled.Chat
import androidx.compose.material.icons.automirrored.filled.ReceiptLong
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.util.PdfExporter
import kotlinx.coroutines.CancellationException
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale


@OptIn(ExperimentalMaterial3Api::class)

@Composable
internal fun StatementDialog(
    state: BookingPaymentUiState,
    canViewPriceAdjustments: Boolean = false,
    onBuildStatement: () -> String?,
    onShareText: (String) -> Unit,
    onSharePdf: () -> Unit,
    onDismiss: () -> Unit
) {
    val booking = state.booking ?: return
    val summary = state.summary ?: return
    var showFullPreview by remember { mutableStateOf(false) }
    val message = remember(state.summary?.paidAmount) { onBuildStatement() }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.AutoMirrored.Filled.ReceiptLong, null, tint = OrangePrimary)
                Spacer(Modifier.width(8.dp))
                Text("إرسال كشف حساب", maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        },
        text = {
            Column(modifier = Modifier.verticalScroll(rememberScrollState())) {
                // 1) بطاقة معلومات العميل (Dart l.3069-3109).
                MarinaCard(
                    modifier = Modifier.fillMaxWidth(),
                    variant = MarinaCardVariant.Cell,
                    containerColor = Orange50,
                    borderColor = AppColors.WarningColor
                ) {
                    Column(modifier = Modifier.padding(12.dp)) {
                        StatementPreviewRow("العميل", booking.guestName)
                        StatementPreviewRow("الغرفة", booking.roomNumber)
                        StatementPreviewRow("الهاتف", booking.guestPhone)
                        StatementPreviewRow(
                            "الإجمالي",
                            "${CurrencyFormatter.formatAmount(summary.totalAmount)} ريال"
                        )
                        // التخفيض/الزيادة بحسب الصلاحية، وللمدير عرض كامل.
                        if (canViewPriceAdjustments && summary.totalDiscount > 0) {
                            StatementPreviewRow(
                                "إجمالي التخفيض",
                                "-${CurrencyFormatter.formatAmount(summary.totalDiscount)} ريال"
                            )
                        }
                        if (canViewPriceAdjustments && summary.totalSurcharge > 0) {
                            StatementPreviewRow(
                                "إجمالي الزيادة",
                                "+${CurrencyFormatter.formatAmount(summary.totalSurcharge)} ريال"
                            )
                        }
                        StatementPreviewRow(
                            "المدفوع",
                            "${CurrencyFormatter.formatAmount(summary.paidAmount)} ريال",
                            GreenPrimary
                        )
                        StatementPreviewRow(
                            "المتبقي",
                            "${CurrencyFormatter.formatAmount(summary.displayRemainingAmount)} ريال",
                            if (summary.remainingAmount > 0) RedPrimary else GreenPrimary
                        )
                        if (summary.creditAmount > 0) {
                            StatementPreviewRow(
                                "رصيد دائن للنزيل",
                                "${CurrencyFormatter.formatAmount(summary.creditAmount)} ريال",
                                GreenPrimary
                            )
                        }
                    }
                }
                Spacer(Modifier.height(12.dp))

                // 2) جدول المدفوعات المفصّل (Dart l.3230-3478).
                DialogPaymentsTable(state)

                Spacer(Modifier.height(12.dp))

                // 3) زر معاينة رسالة WhatsApp (Dart l.3121-3145).
                OutlinedButton(
                    onClick = { showFullPreview = !showFullPreview },
                    border = androidx.compose.foundation.BorderStroke(1.dp, TealPrimary)
                ) {
                    Icon(
                        if (showFullPreview) Icons.Filled.VisibilityOff else Icons.Filled.Visibility,
                        null, modifier = Modifier.size(16.dp), tint = TealPrimary
                    )
                    Spacer(Modifier.width(4.dp))
                    Text(
                        if (showFullPreview) "إخفاء المعاينة" else "معاينة رسالة WhatsApp",
                        fontSize = 13.sp, color = TealPrimary
                    )
                }

                if (showFullPreview && message != null) {
                    Spacer(Modifier.height(8.dp))
                    MarinaCard(
                        modifier = Modifier.fillMaxWidth(),
                        variant = MarinaCardVariant.Cell,
                        containerColor = AppColors.SuccessContainerColor,
                        borderColor = Green300
                    ) {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(max = 260.dp)
                                .padding(10.dp)
                                .verticalScroll(rememberScrollState())
                        ) {
                            Text(
                                message,
                                style = MaterialTheme.typography.bodySmall,
                                lineHeight = 19.sp,
                                fontFamily = FontFamily.Monospace,
                                textAlign = TextAlign.End
                            )
                        }
                    }
                    Spacer(Modifier.height(4.dp))
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.Start,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text(
                            "${message.length}/1000 حرف",
                            style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold,
                            color = when {
                                message.length > 1000 -> RedPrimary
                                message.length > 900 -> OrangePrimary
                                else -> Grey600
                            }
                        )
                        if (message.length > 1000) {
                            Spacer(Modifier.width(6.dp))
                            Icon(Icons.Filled.Warning, null, modifier = Modifier.size(12.dp), tint = RedPrimary)
                        }
                    }
                }
            }
        },
        confirmButton = {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilledTonalButton(
                    onClick = {
                        val msg = message ?: onBuildStatement() ?: return@FilledTonalButton
                        onDismiss()
                        onShareText(msg)
                    },
                    colors = androidx.compose.material3.ButtonDefaults.filledTonalButtonColors(
                        containerColor = Green100
                    )
                ) {
                    Icon(Icons.AutoMirrored.Filled.Chat, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("إرسال كنص")
                }
                Button(
                    onClick = {
                        onDismiss()
                        onSharePdf()
                    },
                    colors = ButtonDefaults.buttonColors(containerColor = AppColors.WarningActionColor, contentColor = Color.White)
                ) {
                    Icon(Icons.Filled.Share, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("مشاركة PDF")
                }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

/** جدول المدفوعات داخل الحوار — Dart `_buildDialogPaymentsTable` (l.3230-3478). */
@Composable
internal fun DialogPaymentsTable(state: BookingPaymentUiState) {
    if (state.payments.isEmpty()) {
        MarinaCard(
            modifier = Modifier.fillMaxWidth(),
            variant = MarinaCardVariant.Cell,
            containerColor = Grey100,
            borderColor = Grey300
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Icon(Icons.Filled.Info, null, modifier = Modifier.size(18.dp), tint = Grey600)
                Spacer(Modifier.width(8.dp))
                Text("لا توجد دفعات مسجّلة بعد", fontSize = 13.sp, color = Grey600)
            }
        }
        return
    }

    val sorted = remember(state.payments) {
        state.payments.sortedBy { HotelTimeEngine.parseDate(it.paymentDate) ?: 0L }
    }
    val dateFmt = remember { SimpleDateFormat("yyyy/MM/dd", Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") } }
    val timeFmt = remember { SimpleDateFormat("HH:mm", Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") } }

    Column {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(
                modifier = Modifier
                    .width(4.dp)
                    .height(14.dp)
                    .background(TealPrimary, RoundedCornerShape(2.dp))
            )
            Spacer(Modifier.width(6.dp))
            Text(
                "سجل المدفوعات المفصّل (${sorted.size} دفعة)",
                fontWeight = FontWeight.Bold, fontSize = 13.sp, color = TealPrimary
            )
        }
        Spacer(Modifier.height(3.dp))
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .border(1.dp, Grey300, RoundedCornerShape(8.dp))
        ) {
            // رأس الجدول.
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(Teal700)
                    .padding(horizontal = 8.dp, vertical = 8.dp)
            ) {
                Text("#", textAlign = TextAlign.Center, style = TableHeaderStyle, modifier = Modifier.weight(1f))
                Text("التاريخ", textAlign = TextAlign.Center, style = TableHeaderStyle, modifier = Modifier.weight(3f))
                Text("طريقة الدفع", textAlign = TextAlign.Center, style = TableHeaderStyle, modifier = Modifier.weight(2f))
                Text("المبلغ", textAlign = TextAlign.Center, style = TableHeaderStyle, modifier = Modifier.weight(2f))
            }
            // صفوف الدفعات (تظليل متبادل).
            sorted.forEachIndexed { index, p ->
                val millis = HotelTimeEngine.parseDate(p.paymentDate)
                val method = PayMethodUi.fromDb(p.paymentMethod)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(if (index % 2 == 0) AppColors.SurfaceColor else Grey50)
                        .padding(horizontal = 8.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        "${index + 1}",
                        textAlign = TextAlign.Center, fontSize = 11.sp, color = Grey600,
                        modifier = Modifier.weight(1f)
                    )
                    Column(modifier = Modifier.weight(3f), horizontalAlignment = Alignment.CenterHorizontally) {
                        Text(
                            millis?.let { dateFmt.format(Date(it)) } ?: p.paymentDate.take(10),
                            style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold
                        )
                        Text(
                            millis?.let { timeFmt.format(Date(it)) } ?: "",
                            fontSize = 11.sp, lineHeight = 15.sp, color = Grey600
                        )
                    }
                    Row(
                        modifier = Modifier.weight(2f),
                        horizontalArrangement = Arrangement.Center,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Icon(method.icon, null, modifier = Modifier.size(12.dp), tint = method.colorForTheme())
                        Spacer(Modifier.width(3.dp))
                        Text(method.label, fontSize = 11.sp)
                    }
                    Text(
                        "${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(p.amount))} ريال",
                        textAlign = TextAlign.Center,
                        style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold, color = GreenPrimary,
                        modifier = Modifier.weight(2f)
                    )
                }
            }
            // صف الإجمالي.
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(Orange50)
                    .border(1.dp, AppColors.WarningColor)
                    .padding(horizontal = 8.dp, vertical = 10.dp)
            ) {
                Spacer(Modifier.weight(1f))
                Text(
                    "الإجمالي المدفوع",
                    textAlign = TextAlign.Center, style = MaterialTheme.typography.labelSmall,
                    fontWeight = FontWeight.Bold, color = OrangePrimary,
                    modifier = Modifier.weight(3f)
                )
                Spacer(Modifier.weight(2f))
                Text(
                    "${CurrencyFormatter.formatAmount(state.summary?.paidAmount ?: 0.0)} ريال",
                    textAlign = TextAlign.Center, style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.Bold, color = GreenPrimary,
                    modifier = Modifier.weight(2f)
                )
            }
        }
    }
}

private val TableHeaderStyle = androidx.compose.ui.text.TextStyle(
    color = Color.White,
    fontWeight = FontWeight.Bold,
    fontSize = 11.sp
)

@Composable
internal fun StatementPreviewRow(label: String, value: String, valueColor: Color? = null) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp),
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Text(label, color = Grey600, fontSize = 13.sp)
        Text(
            value,
            fontWeight = FontWeight.Bold, color = valueColor ?: AppColors.TextPrimary, fontSize = 13.sp,
            textAlign = TextAlign.End,
            modifier = Modifier.weight(1f, fill = false)
        )
    }
}

// مساعدات صغيرة

// ---------------------------------------------------------------------------
// توليد PDF الإيصال/الكشف/الفاتورة — بنى Dart، يعمل على IO عند المستدعي.
// ---------------------------------------------------------------------------

internal fun pdfDateTimeText(raw: String): String =
    raw.take(16).replace("T", " ").replace('-', '/')

/** إيصال A5 نظير Receipt.generatePDF في Dart. */
internal fun buildReceiptFile(
    context: android.content.Context,
    state: BookingPaymentUiState,
    receipt: PaymentReceiptUi
): java.io.File {
    val booking = state.booking
    // الدفعة صاحبة مبلغ الإيصال بهويتها، لا آخر دفعة بالتاريخ قد
    // تكون دفعة أخرى (مؤرخة مستقبلاً/متزامنة) بمبلغ مختلف.
    val lastPayment = receipt.paymentId?.let { id ->
        state.payments.firstOrNull { it.id == id }
    }
    val stampFmt = java.text.SimpleDateFormat("yyyy/MM/dd HH:mm", java.util.Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }
        .apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }
    val now = java.util.Date()
    return PdfExporter.buildReceipt(
        context = context,
        data = PdfExporter.ReceiptData(
            receiptNumber = "REC${System.currentTimeMillis()}",
            guestName = booking?.guestName ?: "غير متوفر",
            guestPhone = booking?.guestPhone?.ifBlank { "غير متوفر" } ?: "غير متوفر",
            roomNumber = booking?.roomNumber ?: "-",
            amount = BookingFinancials.wholeAmount(receipt.amount),
            amountText = "${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(receipt.amount))} ريال",
            methodLabel = receipt.methodLabel,
            purpose = receipt.notes?.takeIf { it.isNotBlank() }
                ?: lastPayment?.notes?.takeIf { it.isNotBlank() }
                ?: booking?.let { "حجز رقم ${it.id}" } ?: "دفعة",
            reference = lastPayment?.referenceNumber?.takeIf { it.isNotBlank() },
            receivedBy = receipt.receivedBy?.takeIf { it.isNotBlank() }
                ?: lastPayment?.receivedByName?.takeIf { it.isNotBlank() }
                ?: "غير محدد",
            generatedAtText = stampFmt.format(now),
            paymentDateText = receipt.paymentDateText?.takeIf { it.isNotBlank() }
                ?.let { pdfDateTimeText(it) }
                ?: lastPayment?.paymentDate?.takeIf { it.isNotBlank() }
                    ?.let { pdfDateTimeText(it) } ?: stampFmt.format(now)
        ),
        fileName = PdfExporter.generateFileName("إيصال استلام")
    )
}

/**
 * كشف نزيل نظير GuestStatementPdf في Dart: بطاقة ملخص حساب ومدة،
 * بطاقة مغادرة مخططة، جدول مدفوعات، وملاحظات/توقيع.
 */
internal fun buildGuestStatementFile(
    context: android.content.Context,
    state: BookingPaymentUiState,
    canViewPriceAdjustments: Boolean = false
): java.io.File {
    val booking = requireNotNull(state.booking)
    val summary = requireNotNull(state.summary)
    fun fmt(v: Double) = CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(v))
    val spentDays = summary.actualNights
    val remainingDays = (summary.expectedNights - spentDays).coerceAtLeast(0)
    val remaining = summary.remainingAmount
    // ليالٍ مدفوعة بسعر كل ليلة الفعلي ثم الحدي — لا قسمة على متوسط.
    val paidNights = state.stayBalance?.totalPaidNights ?: 0
    val plannedCheckout = booking.checkoutDate?.take(10)?.replace('-', '/')
        ?: "غير محددة يدوياً"
    val consumedCost = summary.nightTotal
    val actualBalance = summary.paidAmount - consumedCost
    val surplus = if (actualBalance > 0) actualBalance else 0.0
    val extensionDays = (spentDays - summary.expectedNights).coerceAtLeast(0)
    // تكلفة أيام التمديد المستحقة بسعر كل ليلة الفعلي/الحدي لا المتوسط.
    val extensionCost = BookingFinancials.nightCostsTotal(
        booking, state.roomPrice, state.nights,
        startNightIndex = summary.expectedNights.coerceAtLeast(0),
        count = extensionDays,
        adjustments = state.adjustments
    )

    val plannedRows = buildList {
        add(PdfExporter.InfoRow.KeyValue("إجمالي المدفوع", fmt(summary.paidAmount)))
        add(PdfExporter.InfoRow.KeyValue("سعر الليلة", fmt(summary.effectiveNightlyRate)))
        add(PdfExporter.InfoRow.KeyValue("الليالي المدفوعة", "$paidNights"))
        add(PdfExporter.InfoRow.KeyValue("المغادرة المخططة", plannedCheckout))
        add(PdfExporter.InfoRow.KeyValue("تكلفة الإقامة المستهلكة", fmt(consumedCost)))
        add(
            PdfExporter.InfoRow.Amount(
                "الرصيد الفعلي", fmt(actualBalance),
                if (actualBalance >= 0) PdfExporter.SUCCESS else PdfExporter.DANGER
            )
        )
        if (extensionDays > 0) {
            add(PdfExporter.InfoRow.KeyValue("أيام التمديد التلقائي", "$extensionDays"))
            add(PdfExporter.InfoRow.KeyValue("تكلفة التمديد", fmt(extensionCost)))
            add(
                PdfExporter.InfoRow.TextLine(
                    "المغادرة يدوية فقط — التمديد تلقائي ما دام النزيل مقيماً"
                )
            )
        }
        if (surplus > 0) {
            add(PdfExporter.InfoRow.Amount("الفائض", fmt(surplus), PdfExporter.INFO))
        }
    }

    return PdfExporter.buildReport(
        context = context,
        reportTitle = "كشف حساب نزيل تفصيلي",
        periodText = "الفترة من تاريخ غير محدد إلى تاريخ غير محدد",
        compactHeader = true,
        extraHeaderLine = "النزيل: ${booking.guestName} | غرفة: ${booking.roomNumber}",
        blocks = listOf(
            PdfExporter.PdfBlock.InfoCard(
                title = "ملخص الحساب والمدة الزمانية",
                rows = listOf(
                    PdfExporter.InfoRow.KeyValue(
                        "تاريخ الوصول", booking.checkinDate.take(10).replace('-', '/')
                    ),
                    PdfExporter.InfoRow.KeyValue("المغادرة المتوقعة يدوياً", plannedCheckout),
                    PdfExporter.InfoRow.KeyValue("الأيام المقضية", "$spentDays يوم"),
                    PdfExporter.InfoRow.KeyValue("الأيام المتبقية", "$remainingDays يوم"),
                    PdfExporter.InfoRow.KeyValue(
                        "سعر الليلة", fmt(summary.effectiveNightlyRate)
                    ),
                    PdfExporter.InfoRow.Divider(),
                    PdfExporter.InfoRow.KeyValue(
                        "إجمالي تكلفة الإقامة", fmt(summary.totalAmount)
                    ),
                    // التخفيض/الزيادة بحسب الصلاحية، وللمدير عرض كامل.
                    *(
                        if (canViewPriceAdjustments && summary.totalDiscount > 0) {
                            arrayOf<PdfExporter.InfoRow>(
                                PdfExporter.InfoRow.KeyValue(
                                    "إجمالي التخفيض", "-${fmt(summary.totalDiscount)}"
                                )
                            )
                        } else {
                            emptyArray<PdfExporter.InfoRow>()
                        }
                        ),
                    *(
                        if (canViewPriceAdjustments &&
                            summary.excessDiscountAmount > 0
                        ) {
                            arrayOf<PdfExporter.InfoRow>(
                                PdfExporter.InfoRow.KeyValue(
                                    "فائض خصم محفوظ",
                                    fmt(summary.excessDiscountAmount)
                                )
                            )
                        } else {
                            emptyArray<PdfExporter.InfoRow>()
                        }
                        ),
                    *(
                        if (canViewPriceAdjustments && summary.totalSurcharge > 0) {
                            arrayOf<PdfExporter.InfoRow>(
                                PdfExporter.InfoRow.KeyValue(
                                    "إجمالي الزيادة", "+${fmt(summary.totalSurcharge)}"
                                )
                            )
                        } else {
                            emptyArray<PdfExporter.InfoRow>()
                        }
                        ),
                    PdfExporter.InfoRow.Amount(
                        if (remaining < 0) "المتبقي له" else "المتبقي عليه",
                        fmt(kotlin.math.abs(remaining)),
                        if (remaining > 0) PdfExporter.DANGER else PdfExporter.SUCCESS
                    ),
                    PdfExporter.InfoRow.Divider(),
                    PdfExporter.InfoRow.Amount(
                        "إجمالي المدفوع", fmt(summary.paidAmount), PdfExporter.SUCCESS
                    )
                )
            ),
            PdfExporter.PdfBlock.Spacer(16f),
            PdfExporter.PdfBlock.InfoCard(
                title = "المغادرة المخططة والرصيد الفعلي",
                rows = plannedRows
            ),
            PdfExporter.PdfBlock.Spacer(20f),
            PdfExporter.PdfBlock.SectionTitle("سجل المدفوعات التفصيلي"),
            PdfExporter.PdfBlock.Spacer(10f),
            PdfExporter.PdfBlock.Table(
                PdfExporter.PdfTable(
                    headers = listOf(
                        "التاريخ", "المبلغ", "طريقة الدفع", "رقم المرجع", "ملاحظات"
                    ),
                    rows = state.payments.filter {
                        com.marina.marina.domain.model
                            .CountedPaymentPredicate(listOf(booking))(it)
                    }
                        .sortedBy { it.paymentDate }.map { p ->
                        listOf(
                            pdfDateTimeText(p.paymentDate),
                            fmt(p.amount),
                            p.paymentMethod,
                            p.referenceNumber?.takeIf { it.isNotBlank() } ?: "-",
                            p.notes?.takeIf { it.isNotBlank() } ?: "-"
                        )
                    },
                    columnWeights = listOf(80f, 80f, 70f, 70f, 120f)
                )
            ),
            PdfExporter.PdfBlock.Spacer(30f),
            PdfExporter.PdfBlock.SignatureNotes
        ),
        fileName = PdfExporter.generateFileName(
            "كشف_حساب_${booking.guestName}_${booking.roomNumber}"
        )
    )
}

/**
 * توليد الفاتورة ثم مشاركتها، مستخرجاً للاختبار.
 *
 * يعيد رسالة خطأ مرئية عند فشل التوليد أو المشاركة، و`null` عند النجاح.
 * الإلغاء لا يُبتلع: يُعاد رميه كما هو حتى لا يتحول إلغاء حقيقي إلى
 * «خطأ» مضلل أو يختفي بصمت، وحالة التوليد تُصفَّر في كل المسارات.
 * أرقام رسالة الخطأ إنجليزية دائماً (normalizeDigits)؛ مبالغ الفاتورة
 * نفسها ريالات كاملة عبر CurrencyFormatter في [buildInvoiceFile].
 */
internal suspend fun <T> runInvoiceGeneration(
    build: suspend () -> T,
    share: (T) -> Unit,
    onGeneratingChange: (Boolean) -> Unit
): String? {
    onGeneratingChange(true)
    return try {
        share(build())
        null
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        val detail = e.message?.takeIf { it.isNotBlank() } ?: "تعذر توليد PDF"
        "خطأ في إنشاء الفاتورة: ${CurrencyFormatter.normalizeDigits(detail)}"
    } finally {
        onGeneratingChange(false)
    }
}

/** فاتورة A4 نظير Invoice.generatePDF في Dart. */
internal fun buildInvoiceFile(
    context: android.content.Context,
    state: BookingPaymentUiState
): java.io.File {
    val booking = requireNotNull(state.booking)
    val summary = requireNotNull(state.summary)
    fun fmt(v: Double) = CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(v))
    val checkin = HotelTimeEngine.parseDate(booking.checkinDate)
    val actualCheckout = HotelTimeEngine.parseDate(booking.actualCheckout)
    val plannedCheckout = HotelTimeEngine.parseDate(booking.checkoutDate)
    val now = System.currentTimeMillis()
    val checkout = when {
        actualCheckout != null && actualCheckout <= now -> actualCheckout
        booking.actualCheckout == null -> now
        else -> plannedCheckout ?: checkin ?: now
    }
    val nights = if (checkin != null) {
        HotelTimeEngine.nightsWithCutoff(checkin, checkout)
    } else summary.nightsCount
    // تاريخ الإصدار بتوقيت الفندق Asia/Aden لا منطقة الجهاز.
    val generated = java.util.Calendar.getInstance(
        java.util.TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID)
    )
    val generatedText = "${generated.get(java.util.Calendar.DAY_OF_MONTH)}/" +
        "${generated.get(java.util.Calendar.MONTH) + 1}/" +
        "${generated.get(java.util.Calendar.YEAR)}"
    return PdfExporter.buildInvoice(
        context = context,
        data = PdfExporter.InvoiceData(
            invoiceNumber = "INV${System.currentTimeMillis()}",
            guestName = booking.guestName,
            guestPhone = booking.guestPhone.ifBlank { "غير متوفر" },
            roomNumber = booking.roomNumber,
            checkinText = checkin?.let { HotelTimeEngine.formatDisplay(it) } ?: "—",
            checkoutText = HotelTimeEngine.formatDisplay(checkout),
            nights = nights,
            roomRateText = "${fmt(state.roomPrice)} ريال",
            totalText = "${fmt(summary.totalAmount)} ريال",
            paidText = "${fmt(summary.paidAmount)} ريال",
            remainingAmount = BookingFinancials.wholeAmount(summary.remainingAmount),
            remainingText = "${fmt(kotlin.math.abs(summary.remainingAmount))} ريال",
            payments = state.payments.filter { !it.isVoided && !it.isPendingBalance }
                .sortedBy { it.paymentDate }.map { p ->
                val reference = p.referenceNumber?.takeIf { it.isNotBlank() }
                    ?: p.notes?.takeIf { it.isNotBlank() } ?: "—"
                PdfExporter.InvoicePayment(
                    dateText = pdfDateTimeText(p.paymentDate),
                    method = p.paymentMethod,
                    reference = if (reference.length > 22) {
                        reference.take(21) + "…"
                    } else reference,
                    amountText = "${fmt(p.amount)} ريال",
                    statusText = when {
                        p.isVoided -> "ملغي"
                        p.isPendingBalance -> "معلّق"
                        else -> "مكتمل"
                    },
                    statusColor = when {
                        p.isVoided -> PdfExporter.DANGER
                        p.isPendingBalance -> PdfExporter.WARNING
                        else -> PdfExporter.SUCCESS
                    }
                )
            },
            generatedDateText = generatedText
        ),
        fileName = PdfExporter.generateFileName(
            "فاتورة-${booking.guestName}-${booking.roomNumber}"
        )
    )
}
