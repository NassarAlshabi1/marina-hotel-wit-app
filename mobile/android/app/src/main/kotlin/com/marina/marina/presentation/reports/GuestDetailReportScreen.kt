package com.marina.marina.presentation.reports

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.background
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.MarinaPalette
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.util.PdfExporter
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone

/** تقرير مدفوعات النزلاء التفصيلي — UI port of `guest_payments_detail_report_screen.dart`. */
@Composable
fun GuestDetailReportScreen(
    onBack: () -> Unit = {},
    viewModel: GuestDetailReportViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val rows = remember(state) { viewModel.filteredRows() }
    LaunchedEffect(rows) { viewModel.recalcTotals(rows) }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            topBar = {
                MarinaTopAppBar(
                    title = {
                        Column {
                            Text("مارينا هوتيل", style = AppTypography.titleLarge)
                            Text("تقرير مدفوعات النزلاء التفصيلي", fontSize = 11.sp, color = AppColors.TextSecondary)
                        }
                    },
                    navigationIcon = {
                        MarinaBackButton(onClick = onBack)
                    },
                    actions = {
                        PdfExportButton(
                            enabled = rows.isNotEmpty() && state.canExport,
                            shareTitle = "تقرير مدفوعات النزلاء التفصيلي"
                        ) { exportGuestBalancesPdf(it, state, rows) }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            Column(modifier = Modifier.fillMaxSize().padding(padding)) {
                // Search + filters + sort (Dart header controls).
                Column(modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    OutlinedTextField(
                        value = state.searchQuery,
                        onValueChange = { viewModel.setSearch(it) },
                        modifier = Modifier.fillMaxWidth(),
                        placeholder = { Text("بحث (الاسم، الغرفة، الهاتف)", style = MaterialTheme.typography.bodySmall) },
                        singleLine = true,
                        shape = RoundedCornerShape(12.dp)
                    )
                    Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        FilterChip(selected = state.showOnlyActive, onClick = { viewModel.setShowOnlyActive(!state.showOnlyActive) },
                            label = { Text("النشطة فقط", style = MaterialTheme.typography.bodySmall) })
                        listOf("all" to "الكل", "partial" to "دفع جزئي", "unpaid" to "غير مدفوع", "overpaid" to "زيادة").forEach { (key, label) ->
                            FilterChip(
                                selected = state.filterStatus == key,
                                onClick = { viewModel.setFilterStatus(key) },
                                label = { Text(label, style = MaterialTheme.typography.bodySmall) }
                            )
                        }
                    }
                    Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        listOf("room" to "ترتيب: الغرفة", "remaining" to "ترتيب: المتبقي", "name" to "ترتيب: الاسم").forEach { (key, label) ->
                            FilterChip(
                                selected = state.sortBy == key,
                                onClick = { viewModel.setSortBy(key) },
                                label = { Text(label, style = MaterialTheme.typography.bodySmall) }
                            )
                        }
                    }
                }

                if (state.error != null) {
                    ReportErrorBanner(
                        error = state.error,
                        isStale = state.isStale,
                        onRetry = { viewModel.retry() },
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp)
                    )
                }

                // Summary bar (Dart l.644-680).
                MarinaCard(
                    modifier = Modifier.padding(horizontal = 16.dp).fillMaxWidth(),
                    variant = MarinaCardVariant.Section,
                    containerColor = MarinaPalette.OceanDeep,
                    borderColor = MarinaPalette.OceanDeep
                ) {
                    Row(
                        modifier = Modifier
                            .padding(16.dp)
                            .fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        SummaryBarItem("النزلاء", "${rows.size}")
                        SummaryBarItem("المستحق", CurrencyFormatter.formatAmount(state.totalDue))
                        SummaryBarItem("المحصل", CurrencyFormatter.formatAmount(state.totalPaid))
                        SummaryBarItem("المتبقي", CurrencyFormatter.formatAmount(state.totalRemaining))
                        // نظير شريط الملخص في Dart (l.723-730): الزيادة تظهر
                        // عند وجود أرصدة دائنة للنزلاء.
                        if (state.totalSurplus > 0) {
                            SummaryBarItem("زيادة", CurrencyFormatter.formatAmount(state.totalSurplus))
                        }
                    }
                }

                if (state.isLoading) {
                    Box(modifier = Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator()
                    }
                } else if (rows.isEmpty() && state.error == null) {
                    Box(modifier = Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.Center) {
                        ReportEmptyCard("لا توجد بيانات تطابق معايير البحث", "")
                    }
                } else {
                    LazyColumn(
                        modifier = Modifier.weight(1f),
                        contentPadding = PaddingValues(16.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        items(rows.size, key = { rows[it].booking.id }) { index ->
                            GuestDetailCard(rows[index]) {
                                // كشف قديم لا يُرسل: الخطأ/القدم يعطّل المشاركة كالتصدير.
                                if (state.canExport) {
                                    val phone = BookingFinancials.cleanAndFormatPhone(rows[index].booking.guestPhone)
                                    PdfExporter.openWhatsAppText(context, phone, viewModel.buildGuestStatement(rows[index]))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SummaryBarItem(label: String, value: String) {
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
        Text(value, color = Color.White, fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodySmall)
        Text(label, color = Color.White.copy(alpha = 0.8f), fontSize = 11.sp)
    }
}

@Composable
private fun GuestDetailCard(row: GuestDetailRow, onShare: () -> Unit) {
    val b = row.booking
    MarinaCard(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    MarinaStatusChip(text = "غرفة ${b.roomNumber}", tone = MarinaTone.Primary)
                    Text(b.guestName.ifBlank { "ضيف" }, fontWeight = FontWeight.Bold, fontSize = 13.sp)
                }
                Column(horizontalAlignment = Alignment.End) {
                    Text("سعر الليلة: ${CurrencyFormatter.formatAmount(row.nightlyRate)} ريال", fontSize = 11.sp, color = AppColors.TextSecondary)
                    Text(
                        if (b.remainingBalanceCached >= 0) "متبقي: ${CurrencyFormatter.formatAmount(b.remainingBalanceCached)}" else "رصيد للنزيل: ${CurrencyFormatter.formatAmount(-b.remainingBalanceCached)}",
                        style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold,
                        color = if (b.remainingBalanceCached > 0) AppColors.DangerColor else AppColors.SuccessColor
                    )
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Text("الدخول: ${b.checkinDate.take(10)}", fontSize = 11.sp, color = AppColors.TextSecondary)
                Text("الليالي المدفوعة: ${row.paidNights} ليلة", fontSize = 11.sp, color = AppColors.TextSecondary)
                row.autoCheckoutMillis?.let {
                    Text(
                        (if (row.isAutoExtended) "المغادرة المخططة (مُمدَّدة)" else "المغادرة المخططة (محسوبة)") + ": " + HotelTimeEngine.formatDisplayDateOnly(it),
                        fontSize = 11.sp, color = if (row.isAutoExtended) AppColors.WarningColor else AppColors.TextSecondary
                    )
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                MiniStat("المقضية", "${row.actualDays}", Modifier.weight(1f))
                // نظير `_buildDaysSection` (Dart l.1039-1085): إما تمديد
                // (+أيام) أو متبقية (حتى المغادرة المخططة)، والمخططة = الليالي
                // المدفوعة فعلاً لا المتوقعة.
                MiniStat(
                    if (row.autoOverdueDays > 0) "إضافية (تمديد)" else "المتبقية",
                    if (row.autoOverdueDays > 0) "+${row.autoOverdueDays}" else "${row.nightsUntilPlanned}",
                    Modifier.weight(1f)
                )
                MiniStat("المخططة", "${row.paidNights}", Modifier.weight(1f))
                MiniStat("المدفوع", CurrencyFormatter.formatAmount(b.totalPaidCached), Modifier.weight(1f))

                // تنبيه التأخير (نظير `_buildOverdueAlert` Dart l.1171-1196).
                if (row.autoOverdueDays > 0) {
                    Text(
                        "تجاوز موعد المغادرة بـ ${row.autoOverdueDays} يوم (تكلفة إضافية: " +
                            "${CurrencyFormatter.formatAmount(row.overdueCost)} ريال)",
                        style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold,
                        color = AppColors.DangerColor,
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(AppColors.DangerColor.copy(alpha = 0.08f), RoundedCornerShape(6.dp))
                            .padding(horizontal = 8.dp, vertical = 4.dp)
                    )
                }
            }

            // Coverage progress (Dart l.1116+).
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("تغطية التكاليف الحالية", fontSize = 11.sp, color = AppColors.TextSecondary)
                    Text(CurrencyFormatter.formatPercent(row.paidPercent), fontSize = 11.sp, color = AppColors.TextSecondary)
                }
                LinearProgressIndicator(
                    progress = { (row.paidPercent / 100.0).coerceIn(0.0, 1.0).toFloat() },
                    modifier = Modifier.fillMaxWidth().height(6.dp),
                    color = if (row.paidPercent >= 100) AppColors.SuccessColor else AppColors.WarningColor,
                    trackColor = AppColors.LightGray
                )
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column {
                    Text(
                        "إجمالي العقد: ${CurrencyFormatter.formatAmount(b.totalDueCached)} ريال",
                        fontSize = 11.sp, color = AppColors.TextSecondary
                    )
                    // نظير الصف المالي في Dart (l.1139-1163): إجمالي المدفوع.
                    Text(
                        "إجمالي المدفوع: ${CurrencyFormatter.formatAmount(b.totalPaidCached)} ريال",
                        fontSize = 11.sp, color = AppColors.SuccessColor
                    )
                }
                TextButton(onClick = onShare, contentPadding = PaddingValues(horizontal = 8.dp)) {
                    Text("إرسال كشف (واتساب)", fontSize = 11.sp, color = AppColors.SuccessColor)
                }
            }
        }
    }
}

@Composable
private fun MiniStat(label: String, value: String, modifier: Modifier = Modifier) {
    MarinaCard(
        modifier = modifier,
        variant = MarinaCardVariant.Cell,
        containerColor = AppColors.LightGray,
        borderColor = AppColors.LightGray
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(vertical = 8.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            Text(value, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold, color = AppColors.TextPrimary)
            Text(label, fontSize = 11.sp, color = AppColors.TextSecondary)
        }
    }
}

/**
 * نظير GuestsBalancesPdf في Dart — كان غائباً في Kotlin (واتساب فقط).
 * بطاقة ملخص ثم بطاقة لكل نزيل بصف عمودين للعقد والمتبقي.
 */
internal fun exportGuestBalancesPdf(
    context: android.content.Context,
    state: GuestDetailUiState,
    rows: List<GuestDetailRow>
): java.io.File {
    fun fmt(v: Double) = CurrencyFormatter.formatAmount(v)
    val reportDate = java.text.SimpleDateFormat("yyyy/MM/dd", java.util.Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }
        .format(java.util.Date())
    val blocks = mutableListOf<PdfExporter.PdfBlock>()
    blocks += PdfExporter.PdfBlock.InfoCard(
        title = "ملخص التقرير",
        rows = buildList {
            add(PdfExporter.InfoRow.KeyValue("تاريخ التقرير", reportDate))
            add(PdfExporter.InfoRow.KeyValue("عدد النزلاء", "${rows.size}"))
            add(
                PdfExporter.InfoRow.Amount(
                    "إجمالي المستحق", fmt(state.totalDue), PdfExporter.WARNING
                )
            )
            add(
                PdfExporter.InfoRow.Amount(
                    "إجمالي المحصل", fmt(state.totalPaid), PdfExporter.SUCCESS
                )
            )
            add(
                PdfExporter.InfoRow.Amount(
                    "إجمالي المتبقي", fmt(state.totalRemaining), PdfExporter.DANGER
                )
            )
            if (state.totalSurplus > 0) {
                add(
                    PdfExporter.InfoRow.Amount(
                        "إجمالي الزيادة", fmt(state.totalSurplus), PdfExporter.INFO
                    )
                )
            }
        }
    )
    rows.forEach { row ->
        val b = row.booking
        val remaining = b.remainingBalanceCached
        blocks += PdfExporter.PdfBlock.Spacer(12f)
        blocks += PdfExporter.PdfBlock.InfoCard(
            title = "غرفة ${b.roomNumber} — ${b.guestName}",
            rows = buildList {
                add(
                    PdfExporter.InfoRow.KeyValue(
                        "تاريخ الوصول", b.checkinDate.take(10).replace('-', '/')
                    )
                )
                add(
                    PdfExporter.InfoRow.KeyValue(
                        "المغادرة المتوقعة",
                        b.checkoutDate?.take(10)?.replace('-', '/') ?: "غير محددة"
                    )
                )
                add(PdfExporter.InfoRow.KeyValue("الأيام المقضية", "${row.actualDays} يوم"))
                add(PdfExporter.InfoRow.KeyValue("سعر الليلة", fmt(row.nightlyRate)))
                add(
                    PdfExporter.InfoRow.TwoColumn(
                        rightText = "إجمالي العقد: ${fmt(b.totalDueCached)}",
                        leftText = (if (remaining < 0) "المتبقي له: " else "المتبقي عليه: ") +
                            fmt(kotlin.math.abs(remaining)),
                        leftColor = if (remaining > 0) PdfExporter.DANGER else PdfExporter.SUCCESS
                    )
                )
                add(PdfExporter.InfoRow.Divider())
                add(
                    PdfExporter.InfoRow.Amount(
                        "إجمالي المدفوع", fmt(b.totalPaidCached), PdfExporter.SUCCESS
                    )
                )
                if (b.totalPaidCached > 0) {
                    row.autoCheckoutMillis?.let { millis ->
                        add(
                            PdfExporter.InfoRow.KeyValue(
                                "المغادرة التلقائية",
                                java.text.SimpleDateFormat(
                                    "yyyy/MM/dd", java.util.Locale.US
                                ).apply {
                                    timeZone = java.util.TimeZone.getTimeZone("Asia/Aden")
                                }.format(java.util.Date(millis))
                            )
                        )
                    }
                    add(PdfExporter.InfoRow.KeyValue("الليالي المدفوعة", "${row.paidNights}"))
                    add(
                        PdfExporter.InfoRow.KeyValue(
                            "تمديد تلقائي", if (row.isAutoExtended) "نعم" else "لا"
                        )
                    )
                    add(
                        PdfExporter.InfoRow.KeyValue(
                            "أيام غير مغطاة",
                            "${(row.actualDays - row.paidNights).coerceAtLeast(0)}"
                        )
                    )
                }
            }
        )
    }
    return PdfExporter.buildReport(
        context = context,
        reportTitle = "تقرير مدفوعات النزلاء التفصيلي",
        periodText = "الفترة من تاريخ غير محدد إلى تاريخ غير محدد",
        compactHeader = true,
        extraHeaderLine = "مارينا هوتيل | $reportDate",
        blocks = blocks,
        fileName = PdfExporter.generateFileName("تقرير مدفوعات النزلاء التفصيلي")
    )
}
