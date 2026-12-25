package com.marina.marina.presentation.reports

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.background
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.RoundedCornerShape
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
import com.marina.marina.ui.components.MarinaTone

/** تقرير الديون — UI port of `debts_report_screen.dart`. */
@Composable
fun DebtsReportScreen(
    onBack: () -> Unit = {},
    viewModel: DebtsReportViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            topBar = {
                MarinaTopAppBar(
                    title = { Text("تقرير الديون", style = AppTypography.titleLarge) },
                    navigationIcon = {
                        MarinaBackButton(onClick = onBack)
                    },
                    actions = {
                        PdfExportButton(
                            enabled = state.rows.isNotEmpty() && state.canExport,
                            shareTitle = "تقرير الديون"
                        ) { exportDebtsPdf(it, state) }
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
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        ReportSearchButton(onClick = { viewModel.fetch() }, loading = state.isLoading, label = "تحديث")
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

                // Summary chips (Dart l.529-572).
                item {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        ReportStat("إجمالي الديون", CurrencyFormatter.formatAmount(state.totalDebt), MarinaTone.Danger, Modifier.weight(1f))
                        ReportStat("المدفوعة", CurrencyFormatter.formatAmount(state.totalPaid), MarinaTone.Success, Modifier.weight(1f))
                        ReportStat("المتبقية", CurrencyFormatter.formatAmount(state.totalRemaining), MarinaTone.Warning, Modifier.weight(1f))
                        ReportStat("سجلات", "${state.rows.size}", MarinaTone.Primary, Modifier.weight(1f))
                    }
                }

                // Guest summary table (Dart l.591-620).
                if (state.guestSummaries.isNotEmpty()) {
                    item {
                        MarinaCard(modifier = Modifier.fillMaxWidth(), variant = MarinaCardVariant.Section) {
                            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text("ملخص حسب النزلاء", fontWeight = FontWeight.Bold, color = AppColors.PrimaryColor, fontSize = 13.sp)
                                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                    Text("النزيل", fontSize = 11.sp, color = AppColors.TextSecondary, modifier = Modifier.weight(1.2f))
                                    Text("الدين", fontSize = 11.sp, color = AppColors.TextSecondary, modifier = Modifier.weight(1f))
                                    Text("المدفوع", fontSize = 11.sp, color = AppColors.TextSecondary, modifier = Modifier.weight(1f))
                                    Text("المتبقي", fontSize = 11.sp, color = AppColors.TextSecondary, modifier = Modifier.weight(1f))
                                }
                                HorizontalDivider(color = AppColors.DividerColor.copy(alpha = 0.5f))
                                state.guestSummaries.forEach { guest ->
                                    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                        Text(guest.guestName, fontSize = 11.sp, modifier = Modifier.weight(1.2f), maxLines = 1)
                                        Text(CurrencyFormatter.formatAmount(guest.totalDebt), fontSize = 11.sp, modifier = Modifier.weight(1f))
                                        Text(CurrencyFormatter.formatAmount(guest.paid), fontSize = 11.sp, color = AppColors.SuccessColor, modifier = Modifier.weight(1f))
                                        Text(CurrencyFormatter.formatAmount(guest.remaining), style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold, color = if (guest.remaining > 0) AppColors.DangerColor else AppColors.SuccessColor, modifier = Modifier.weight(1f))
                                    }
                                }
                            }
                        }
                    }
                }

                // Details records (Dart l.622-697).
                if (state.rows.isEmpty() && !state.isLoading && state.error == null) {
                    item { ReportEmptyCard("لا توجد بيانات", "لم يتم العثور على ديون ضمن النطاق المحدد.") }
                } else {
                    items(state.rows.size, key = { state.rows[it].id }) { index ->
                        val debt = state.rows[index]
                        MarinaCard(modifier = Modifier.fillMaxWidth()) {
                            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Text(debt.guestName, fontWeight = FontWeight.Bold, fontSize = 13.sp)
                                    Text(
                                        if (debt.isSettled) "مسدد" else "غير مسدد",
                                        fontSize = 11.sp,
                                        color = if (debt.isSettled) AppColors.SuccessColor else AppColors.DangerColor,
                                        modifier = Modifier.background(
                                            (if (debt.isSettled) AppColors.SuccessColor else AppColors.DangerColor).copy(alpha = 0.12f),
                                            RoundedCornerShape(6.dp)
                                        ).padding(horizontal = 6.dp, vertical = 2.dp)
                                    )
                                }
                                if (debt.debtReason.isNotBlank()) Text("السبب: ${debt.debtReason}", fontSize = 11.sp, color = AppColors.TextSecondary)
                                // نظير أعمدة Dart l.381-456: الدخول/الخروج وسعر
                                // الغرفة (totalDueCached / totalNightsCached).
                                if (debt.checkinDate.isNotBlank() || debt.checkoutDate.isNotBlank()) {
                                    Text(
                                        "الدخول: ${debt.checkinDate.take(10)} • الخروج: ${debt.checkoutDate.take(10)}",
                                        fontSize = 11.sp, color = AppColors.TextSecondary
                                    )
                                }
                                debt.bookingLocalId?.let { bid ->
                                    state.roomPriceByBookingId[bid]?.takeIf { it > 0 }?.let { price ->
                                        Text(
                                            "سعر الغرفة: ${CurrencyFormatter.formatAmount(price)} ريال",
                                            fontSize = 11.sp, color = AppColors.TextSecondary
                                        )
                                    }
                                }
                                // الرهن ونوعه (نظير عمودي الرهن في Dart).
                                if (!debt.pledge.isNullOrBlank() || !debt.pledgeType.isNullOrBlank()) {
                                    Text(
                                        "الرهن: ${debt.pledgeType?.takeIf { it.isNotBlank() } ?: "-"} ${debt.pledge.orEmpty()}".trim(),
                                        fontSize = 11.sp, color = AppColors.TextSecondary, maxLines = 1
                                    )
                                }
                                // التسجيل/الدفع بيومهما الفندقي المحلول
                                // (المخزّن يغلب) لا بادئة تقويمية.
                                Text(
                                    "التسجيل: ${HotelTimeEngine.resolvePaymentHotelDayKey(debt.hotelDayOpened, debt.dateRecorded.ifBlank { debt.paymentDate }) ?: "—"} • " +
                                        "الدفع: ${HotelTimeEngine.resolvePaymentHotelDayKey(debt.hotelDayClosed, debt.paymentDate) ?: "—"}",
                                    fontSize = 11.sp, color = AppColors.TextSecondary
                                )
                                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                    Text("الدين: ${CurrencyFormatter.formatAmount(debt.totalAmount)}", fontSize = 11.sp)
                                    Text("المدفوع: ${CurrencyFormatter.formatAmount(debt.paidAmount)}", fontSize = 11.sp, color = AppColors.SuccessColor)
                                    Text(
                                        "المتبقي: ${CurrencyFormatter.formatAmount(debt.remainingAmount)}",
                                        style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold,
                                        color = if (debt.remainingAmount > 0) AppColors.DangerColor else AppColors.SuccessColor
                                    )
                                }
                                debt.note?.let { if (it.isNotBlank()) Text(it, fontSize = 11.sp, color = AppColors.TextSecondary, maxLines = 2) }
                            }
                        }
                    }
                }
            }
        }
    }
}

/**
 * نظير DebtsReportPdf في Dart: إحصاء ممتد بـsubtitles، بطاقة
 * تفاصيل، بطاقة ملخص نزلاء بجدول داخلها، بطاقة إجماليات، ثم
 * عنوان 14 يساراً وجدول تفاصيل — وعمود «السبب» لا «الرهن».
 */
private fun exportDebtsPdf(context: android.content.Context, state: DebtsReportUiState): java.io.File {
    fun fmt(v: Double) = CurrencyFormatter.formatAmount(v)
    val paidPercent = CurrencyFormatter.formatPercentOf(state.totalPaid, state.totalDebt)
    return PdfExporter.buildReport(
        context = context,
        reportTitle = "تقرير الديون",
        periodText = "الفترة من تاريخ ${state.range.fromHotelDayKey} إلى تاريخ ${state.range.toHotelDayKey}",
        blocks = listOf(
            PdfExporter.PdfBlock.Spacer(12f),
            PdfExporter.PdfBlock.Stats(
                items = listOf(
                    PdfExporter.PdfStat(
                        "إجمالي الديون", fmt(state.totalDebt), PdfExporter.DANGER,
                        subtitle = "${state.guestSummaries.size} نزيل"
                    ),
                    PdfExporter.PdfStat(
                        "المدفوع", fmt(state.totalPaid), PdfExporter.SUCCESS,
                        subtitle = paidPercent
                    ),
                    PdfExporter.PdfStat(
                        "المتبقي", fmt(state.totalRemaining), PdfExporter.WARNING,
                        subtitle = "${state.unsettledCount} غير مسدد"
                    )
                ),
                expandedRow = true
            ),
            PdfExporter.PdfBlock.Spacer(12f),
            PdfExporter.PdfBlock.InfoCard(
                title = "تفاصيل التقرير",
                rows = listOf(
                    PdfExporter.InfoRow.KeyValue("التقرير", "الديون"),
                    PdfExporter.InfoRow.KeyValue(
                        "الفترة",
                        "من ${state.range.fromHotelDayKey} إلى ${state.range.toHotelDayKey}"
                    ),
                    PdfExporter.InfoRow.KeyValue("عدد السجلات", "${state.rows.size}"),
                    PdfExporter.InfoRow.KeyValue("عدد النزلاء", "${state.guestSummaries.size}"),
                    PdfExporter.InfoRow.KeyValue("مسدد", "${state.settledCount} سجل"),
                    PdfExporter.InfoRow.KeyValue("غير مسدد", "${state.unsettledCount} سجل")
                )
            ),
            PdfExporter.PdfBlock.Spacer(12f),
            PdfExporter.PdfBlock.InfoCard(
                title = "ملخص حسب النزلاء",
                rows = if (state.guestSummaries.isEmpty()) {
                    listOf(PdfExporter.InfoRow.TextLine("لا توجد بيانات"))
                } else {
                    listOf(
                        PdfExporter.InfoRow.Table(
                            PdfExporter.PdfTable(
                                headers = listOf("النزيل", "إجمالي الدين", "المدفوع", "المتبقي"),
                                rows = state.guestSummaries.map {
                                    listOf(it.guestName, fmt(it.totalDebt), fmt(it.paid), fmt(it.remaining))
                                },
                                columnWeights = listOf(140f, 100f, 100f, 100f)
                            )
                        )
                    )
                }
            ),
            PdfExporter.PdfBlock.Spacer(12f),
            PdfExporter.PdfBlock.DebtsTotals(
                lines = listOf(
                    PdfExporter.TotalItem("إجمالي الديون", fmt(state.totalDebt), PdfExporter.DANGER),
                    PdfExporter.TotalItem("المدفوع", fmt(state.totalPaid), PdfExporter.SUCCESS),
                    PdfExporter.TotalItem("المتبقي", fmt(state.totalRemaining), PdfExporter.WARNING)
                )
            ),
            PdfExporter.PdfBlock.Spacer(16f),
            PdfExporter.PdfBlock.SectionTitle(
                "تفاصيل السجلات", PdfExporter.PdfTitleStyle.SECTION_14
            ),
            PdfExporter.PdfBlock.Spacer(8f),
            PdfExporter.PdfBlock.Table(
                PdfExporter.PdfTable(
                    headers = listOf(
                        "#", "النزيل", "التسجيل", "سعر الغرفة", "الإجمالي",
                        "المدفوع", "المتبقي", "السبب", "الحالة"
                    ),
                    rows = state.rows.mapIndexed { i, d ->
                        val roomPrice = d.bookingLocalId?.let { state.roomPriceByBookingId[it] }
                        val recorded = HotelTimeEngine.resolvePaymentHotelDayKey(
                            d.hotelDayOpened,
                            d.dateRecorded.ifBlank { d.paymentDate }
                        ).orEmpty()
                        val recordedParts = recorded.split("-")
                        listOf(
                            "${i + 1}", d.guestName,
                            if (recordedParts.size == 3) {
                                "${recordedParts[2]}/${recordedParts[1]}/${recordedParts[0]}"
                            } else recorded.ifBlank { "-" },
                            roomPrice?.takeIf { it > 0 }?.let { fmt(it) } ?: "-",
                            fmt(d.totalAmount), fmt(d.paidAmount), fmt(d.remainingAmount),
                            d.debtReason.ifBlank { "-" },
                            if (d.isSettled) "مسدد" else "غير مسدد"
                        )
                    },
                    totalRow = listOf(
                        "", "الإجمالي", "", "", fmt(state.totalDebt),
                        fmt(state.totalPaid), fmt(state.totalRemaining), "", ""
                    ),
                    columnWeights = listOf(25f, 80f, 60f, 55f, 60f, 60f, 60f, 75f, 55f)
                )
            )
        ),
        fileName = PdfExporter.generateFileName("تقرير الديون")
    )
}
