package com.marina.marina.presentation.reports

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.background
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.ui.theme.ReferenceLayout
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.util.PdfExporter
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaStatCard
import com.marina.marina.ui.components.MarinaTone

/** تقرير دفوعات النزلاء — UI port of `payments_report_screen.dart`. */
@Composable
fun PaymentsReportScreen(
    onBack: () -> Unit = {},
    viewModel: PaymentsReportViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            topBar = {
                MarinaTopAppBar(
                    title = { Text("تقرير دفوعات النزلاء", style = AppTypography.titleLarge) },
                    navigationIcon = {
                        MarinaBackButton(onClick = onBack)
                    },
                    actions = {
                        PdfExportButton(
                            enabled = state.rows.isNotEmpty() && state.canExport,
                            shareTitle = "تقرير مدفوعات النزلاء"
                        ) { exportPaymentsPdf(it, state) }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            LazyColumn(
                modifier = Modifier.fillMaxSize().padding(padding),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(ReferenceLayout.ReportSectionGap)
            ) {
                item {
                    ReportDateFilter(range = state.range, onChange = { viewModel.setRange(it) })
                }
                item {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text("الغرفة:", style = MaterialTheme.typography.bodySmall, color = AppColors.TextSecondary)
                        Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                            FilterChip(
                                selected = state.selectedRoom == null,
                                onClick = { viewModel.setRoom(null) },
                                label = { Text("الكل", style = MaterialTheme.typography.bodySmall) }
                            )
                            state.rooms.forEach { room ->
                                FilterChip(
                                    selected = state.selectedRoom == room,
                                    onClick = { viewModel.setRoom(room) },
                                    label = { Text(room, style = MaterialTheme.typography.bodySmall) }
                                )
                            }
                        }
                        Spacer(modifier = Modifier.weight(1f))
                        ReportSearchButton(onClick = { viewModel.fetch() }, loading = state.isLoading)
                    }
                }

                if (state.error != null) {
                    item {
                        ReportErrorBanner(
                            error = state.error,
                            isStale = state.isStale,
                            onRetry = { viewModel.fetch() }
                        )
                    }
                }

                // Summary card (Dart l.564-618) — 4 tiles.
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                            ReportStat("مدفوعات الغرفة", CurrencyFormatter.formatAmount(state.totalRoomPaid), MarinaTone.Success, Modifier.weight(1f))
                            ReportStat("مدفوعات أخرى", CurrencyFormatter.formatAmount(state.totalOtherPaid), MarinaTone.Primary, Modifier.weight(1f))
                        }
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                            ReportStat("إجمالي المدفوعات", CurrencyFormatter.formatAmount(state.totalAll), MarinaTone.Primary, Modifier.weight(1f), large = true)
                            ReportStat(
                                "متبقي عمر حجوزات الفترة", CurrencyFormatter.formatAmount(state.totalRemaining),
                                if (state.totalRemaining > 0) MarinaTone.Danger else MarinaTone.Success,
                                Modifier.weight(1f), large = true
                            )
                        }
                        if (state.totalSurplus > 0) {
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                                ReportStat("رصيد دائن عمر حجوزات الفترة", CurrencyFormatter.formatAmount(state.totalSurplus), MarinaTone.Success, Modifier.weight(1f), large = true)
                            }
                        }
                    }
                }

                // شريط الدفعات غير المنسوبة — نظير Dart l.442-457 و l.464-491.
                if (state.unattributedCount > 0) {
                    item {
                        MarinaCard(modifier = Modifier.fillMaxWidth(), containerColor = AppColors.WarningContainerColor) {
                            Row(
                                modifier = Modifier.padding(12.dp).fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(
                                    "دفوعات بلا حجز قابل للحل: ${state.unattributedCount}",
                                    fontSize = 11.sp, color = AppColors.WarningColor
                                )
                                Text(
                                    "${CurrencyFormatter.formatAmount(state.unattributedTotal)} ريال",
                                    style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold,
                                    color = AppColors.WarningColor
                                )
                            }
                        }
                    }
                }

                if (state.rows.isEmpty() && !state.isLoading && state.error == null) {
                    item {
                        ReportEmptyCard("لا توجد بيانات", "لم يتم العثور على دفوعات ضمن النطاق المحدد.")
                    }
                } else {
                    items(state.rows, key = { it.payment.id }) { row ->
                        PaymentReportCard(row)
                    }
                }
            }
        }
    }
}

@Composable
private fun PaymentReportCard(row: PaymentReportRow) {
    val payment = row.payment
    MarinaCard(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    // نظير Dart l.227-232: تاريخ اليوم الفندقي المحلول + ساعة
                    // الاستلام — الصباح يظهر يومه الفندقي لا تقويمه.
                    run {
                        val dayKey = HotelTimeEngine.resolvePaymentHotelDayKey(
                            payment.hotelDayKey, payment.paymentDate
                        ) ?: payment.paymentDate.take(10)
                        val time = payment.paymentDate.take(16).replace("T", " ")
                            .substringAfter(" ", "")
                        if (time.isNotEmpty()) "$dayKey $time" else dayKey
                    },
                    style = MaterialTheme.typography.labelSmall, color = AppColors.TextSecondary, fontWeight = FontWeight.SemiBold
                )
                Text(
                    "${CurrencyFormatter.formatAmount(payment.amount)} ريال",
                    color = AppColors.SuccessColor, fontWeight = FontWeight.Bold, fontSize = 15.sp
                )
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("🏠 ${row.roomNumber}", fontSize = 11.sp, color = AppColors.PrimaryColor)
                Text("👤 ${row.payerName}", fontSize = 11.sp, color = AppColors.TextSecondary, modifier = Modifier.weight(1f))
                row.bookingCode?.let {
                    Text("#$it", fontSize = 11.sp, color = AppColors.TextSecondary)
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(translateMethod(payment.paymentMethod), fontSize = 11.sp, color = AppColors.TextSecondary)
            }
        }
    }
}

internal fun translateMethod(method: String): String = when {
    method.contains("cash", true) || method.contains("نقد") -> "نقداً"
    method.contains("card", true) || method.contains("بطاق") -> "بطاقة"
    method.contains("transfer", true) || method.contains("تحويل") -> "تحويل"
    method.contains("check", true) || method.contains("شيك") -> "شيك"
    else -> method
}

/**
 * نظير PaymentsReportPdf في Dart: رأس مضغوط بسطر غرفة إضافي، عنوان
 * قسم يساراً، جدول 6 أعمدة بلا م وتاريخ سطرين وسطاً، وبطاقة
 * إجماليات سفلية — بلا بطاقة معلومات ولا إحصاءات قبل الجدول.
 */
internal fun exportPaymentsPdf(context: android.content.Context, state: PaymentsReportUiState): java.io.File {
    return PdfExporter.buildReport(
        context = context,
        reportTitle = "مدفوعات النزلاء",
        periodText = "الفترة من ${state.range.fromHotelDayKey} إلى ${state.range.toHotelDayKey}",
        compactHeader = true,
        extraHeaderLine = state.selectedRoom?.let { "الغرفة: $it" },
        blocks = listOf(
            PdfExporter.PdfBlock.Spacer(8f),
            PdfExporter.PdfBlock.SectionTitle("تفاصيل المدفوعات"),
            PdfExporter.PdfBlock.Spacer(6f),
            PdfExporter.PdfBlock.Table(
                PdfExporter.PdfTable(
                    headers = listOf("رقم الحجز", "اسم النزيل", "الغرفة", "طريقة الدفع", "التاريخ", "المبلغ"),
                    rows = state.rows.map { row ->
                        // تاريخ سطرين dd/MM/yyyy ثم HH:mm كما Dart،
                        // من اليوم الفندقي المحلول وساعة الاستلام.
                        val dayKey = HotelTimeEngine.resolvePaymentHotelDayKey(
                            row.payment.hotelDayKey, row.payment.paymentDate
                        ) ?: row.payment.paymentDate.take(10)
                        val dateParts = dayKey.split("-")
                        val dateText = if (dateParts.size == 3) {
                            "${dateParts[2]}/${dateParts[1]}/${dateParts[0]}"
                        } else dayKey
                        val time = row.payment.paymentDate.take(16).replace("T", " ")
                            .substringAfter(" ", "")
                        listOf(
                            row.bookingCode ?: "غير متوفر",
                            row.payerName,
                            row.roomNumber,
                            translateMethod(row.payment.paymentMethod),
                            if (time.isNotEmpty()) "$dateText\n$time" else dateText,
                            CurrencyFormatter.formatAmount(row.payment.amount)
                        )
                    },
                    columnWeights = listOf(1.20f, 2.20f, 0.85f, 1.20f, 1.30f, 1.25f),
                    alignments = listOf(
                        PdfExporter.PdfAlign.CENTER, PdfExporter.PdfAlign.RIGHT,
                        PdfExporter.PdfAlign.CENTER, PdfExporter.PdfAlign.CENTER,
                        PdfExporter.PdfAlign.CENTER, PdfExporter.PdfAlign.CENTER
                    )
                )
            ),
            PdfExporter.PdfBlock.Spacer(10f),
            PdfExporter.PdfBlock.PaymentsTotals(
                lines = buildList {
                    add(
                        listOf(
                            PdfExporter.TotalItem(
                                "إجمالي المدفوعات:",
                                CurrencyFormatter.formatAmount(state.totalRoomPaid + state.totalOtherPaid),
                                PdfExporter.SECONDARY
                            ),
                            PdfExporter.TotalItem(
                                "متبقي عمر حجوزات الفترة:",
                                CurrencyFormatter.formatAmount(state.totalRemaining),
                                if (state.totalRemaining > 0) PdfExporter.DANGER else PdfExporter.SUCCESS
                            )
                        )
                    )
                    if (state.totalSurplus > 0) {
                        add(
                            listOf(
                                PdfExporter.TotalItem(
                                    "رصيد دائن للنزلاء:",
                                    CurrencyFormatter.formatAmount(state.totalSurplus),
                                    PdfExporter.SUCCESS
                                )
                            )
                        )
                    }
                    if (state.totalDue > 0) {
                        add(
                            listOf(
                                PdfExporter.TotalItem(
                                    "إجمالي مستحق عمر حجوزات الفترة (لا مستحق الفترة):",
                                    CurrencyFormatter.formatAmount(state.totalDue),
                                    PdfExporter.INFO
                                )
                            )
                        )
                    }
                }
            )
        ),
        fileName = PdfExporter.generateFileName("مدفوعات النزلاء")
    )
}

@Composable
internal fun ReportStat(
    label: String,
    value: String,
    tone: MarinaTone,
    modifier: Modifier = Modifier,
    large: Boolean = false
) {
    MarinaStatCard(label = label, value = value, modifier = modifier, tone = tone, large = large)
}

@Composable
internal fun ReportEmptyCard(title: String, message: String) {
    MarinaCard(modifier = Modifier.fillMaxWidth(), variant = MarinaCardVariant.Section) {
        Column(
            modifier = Modifier.padding(24.dp).fillMaxWidth(),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(4.dp)
        ) {
            Text(title, style = AppTypography.titleMedium, color = AppColors.TextPrimary)
            Text(message, style = AppTypography.bodySmall, color = AppColors.TextSecondary)
        }
    }
}
