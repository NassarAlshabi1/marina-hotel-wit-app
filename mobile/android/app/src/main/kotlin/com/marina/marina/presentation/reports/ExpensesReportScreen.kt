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
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.ui.theme.ReferenceLayout
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.util.PdfExporter
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone

/** تقرير المصروفات — UI port of `expenses_report_screen.dart`. */
@Composable
fun ExpensesReportScreen(
    onBack: () -> Unit = {},
    viewModel: ExpensesReportViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            topBar = {
                MarinaTopAppBar(
                    title = { Text("تقرير المصروفات", style = AppTypography.titleLarge) },
                    navigationIcon = {
                        MarinaBackButton(onClick = onBack)
                    },
                    actions = {
                        PdfExportButton(
                            enabled = state.groups.isNotEmpty() && state.canExport,
                            shareTitle = "تقرير المصروفات"
                        ) { exportExpensesPdf(it, state) }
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
                    // بحث فوري فوق فلاتر النطاق/النوع — المجاميع والتصدير
                    // يتبعان النتائج المعروضة نفسها.
                    OutlinedTextField(
                        value = state.searchQuery,
                        onValueChange = viewModel::setSearchQuery,
                        modifier = Modifier.fillMaxWidth().height(48.dp),
                        textStyle = AppTypography.bodyMedium.copy(color = AppColors.TextPrimary),
                        placeholder = {
                            Text(
                                "ابحث بالوصف أو النوع أو الموظف أو المبلغ...",
                                style = AppTypography.bodyMedium,
                                color = AppColors.TextSecondary
                            )
                        },
                        singleLine = true,
                        shape = RoundedCornerShape(12.dp)
                    )
                }
                item {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text("النوع:", style = MaterialTheme.typography.bodySmall, color = AppColors.TextSecondary)
                        Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                            FilterChip(
                                selected = state.selectedType == null,
                                onClick = { viewModel.setType(null) },
                                label = { Text("الكل", style = MaterialTheme.typography.bodySmall) }
                            )
                            state.availableTypes.forEach { type ->
                                FilterChip(
                                    selected = state.selectedType == type,
                                    onClick = { viewModel.setType(type) },
                                    label = { Text(type, style = MaterialTheme.typography.bodySmall) }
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

                if (state.unresolvedMirrorCount > 0) {
                    item {
                        Text(
                            "تنبيه: ${state.unresolvedMirrorCount} سحباً بلا مرآة مؤكدة ضمن النتائج. " +
                                "لم تُخفَ السجلات بالتخمين؛ قد تتضمن المجاميع ازدواجاً تاريخياً يحتاج مراجعة.",
                            color = AppColors.WarningColor,
                            modifier = Modifier.padding(12.dp)
                        )
                    }
                }

                // Summary strip (Dart _buildDetailedSummary l.1177-1364).
                item {
                    MarinaCard(
                        modifier = Modifier.fillMaxWidth(),
                        variant = MarinaCardVariant.Section,
                        containerColor = AppColors.WarningContainerColor
                    ) {
                        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(
                                    "إجمالي المصروفات: ${CurrencyFormatter.formatAmount(state.totalAmount)}",
                                    color = AppColors.WarningColor, fontWeight = FontWeight.Bold
                                )
                                MarinaStatusChip(
                                    text = "${state.groups.sumOf { it.rows.size }} عملية",
                                    tone = MarinaTone.Primary
                                )
                            }
                            if (state.salaryTotal > 0) {
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                                    ReportStat(
                                        "سحوبات الرواتب", CurrencyFormatter.formatAmount(state.salaryTotal),
                                        MarinaTone.Primary, Modifier.weight(1f)
                                    )
                                    ReportStat(
                                        "مصروفات تشغيلية", CurrencyFormatter.formatAmount(state.operationalTotal),
                                        MarinaTone.Primary, Modifier.weight(1f)
                                    )
                                }
                            }
                        }
                    }
                }

                if (state.groups.isEmpty() && !state.isLoading && state.error == null) {
                    item {
                        if (state.searchQuery.isNotBlank()) {
                            ReportEmptyCard(
                                "لا توجد نتائج مطابقة",
                                "لم يتم العثور على مصروفات مطابقة للبحث ضمن النطاق والفلاتر المحددة."
                            )
                        } else {
                            ReportEmptyCard("لا توجد بيانات", "لم يتم العثور على مصروفات ضمن النطاق المحدد.")
                        }
                    }
                } else {
                    state.groups.forEach { group ->
                        item(key = "group_${group.type}") {
                            ExpenseGroupCard(group)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun typeVisual(type: String): Pair<Color, String> = when {
    type.contains("رواتب") || type.contains("سحب راتب") || type.contains("سحب من الراتب") -> AppColors.InfoColor to "👛"
    type.contains("خصم") -> AppColors.InfoColor to "➖"
    type.contains("ديزل") -> AppColors.WarningColor to "⛽"
    type.contains("صيانة") -> AppColors.WarningColor to "🔧"
    type.contains("كهرباء") || type.contains("مياه") -> AppColors.PrimaryColor to "⚡"
    type.contains("مستلزمات") -> AppColors.PrimaryColor to "📦"
    type.contains("مساعدة") -> AppColors.DangerColor to "🤝"
    else -> AppColors.TextSecondary to "🧾"
}

@Composable
private fun ExpenseGroupCard(group: ExpenseTypeGroup) {
    val (color, icon) = typeVisual(group.type)
    MarinaCard(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(icon, style = MaterialTheme.typography.bodyLarge)
                    Text(group.type, fontWeight = FontWeight.Bold, color = color, fontSize = 13.sp)
                    Text(
                        "${group.rows.size}", fontSize = 11.sp, color = AppColors.PrimaryColor,
                        modifier = Modifier.background(AppColors.PrimaryLight, RoundedCornerShape(6.dp)).padding(horizontal = 6.dp, vertical = 1.dp)
                    )
                }
                Text(
                    CurrencyFormatter.formatAmount(group.subtotal),
                    fontWeight = FontWeight.Bold, color = color, style = MaterialTheme.typography.bodyMedium
                )
            }
            HorizontalDivider(color = AppColors.DividerColor.copy(alpha = 0.5f))
            group.rows.forEachIndexed { index, row ->
                Row(
                    modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        "${index + 1}", fontSize = 11.sp, color = AppColors.TextSecondary,
                        modifier = Modifier
                            .background(AppColors.LightGray, RoundedCornerShape(6.dp))
                            .padding(horizontal = 6.dp, vertical = 2.dp)
                    )
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            "${row.displayDate.take(10)} • ${row.type}",
                            fontSize = 11.sp, color = AppColors.TextSecondary
                        )
                        if (row.description.isNotBlank()) {
                            Text(row.description, fontSize = 11.sp, color = AppColors.TextPrimary, maxLines = 2)
                        }
                        if (row.isSalaryWithdrawal) {
                            Text("سحب راتب", fontSize = 11.sp, color = AppColors.InfoColor)
                        }
                        row.employeeName?.let {
                            Text("👤 $it", fontSize = 11.sp, color = if (row.type.contains("راتب") || row.type.contains("خصم")) AppColors.InfoColor else AppColors.PrimaryColor)
                        }
                    }
                    Text(
                        CurrencyFormatter.formatAmount(row.amount),
                        color = color, fontWeight = FontWeight.Bold, fontSize = 13.sp
                    )
                }
            }
        }
    }
}

/**
 * نظير ExpensesReportPdf في Dart: بطاقة معلومات بعنوان، جدول بلا
 * عنوان بعرض intrinsic، وبطاقة ملخص سفلية بصناديق.
 */
internal fun exportExpensesPdf(context: android.content.Context, state: ExpensesReportUiState): java.io.File {
    val allRows = state.groups.flatMap { it.rows }
    val hasSalaryData = allRows.any { it.employeeId != null || it.employeeName != null || it.isSalaryWithdrawal }
    return PdfExporter.buildReport(
        context = context,
        reportTitle = "تقرير المصروفات",
        periodText = "الفترة من تاريخ ${state.range.fromHotelDayKey} إلى تاريخ ${state.range.toHotelDayKey}",
        blocks = listOf(
            PdfExporter.PdfBlock.Spacer(16f),
            PdfExporter.PdfBlock.InfoCard(
                title = "تقرير المصروفات",
                rows = buildList {
                    add(PdfExporter.InfoRow.KeyValue(
                        "الفترة",
                        "من ${state.range.fromHotelDayKey} إلى ${state.range.toHotelDayKey}"
                    ))
                    add(PdfExporter.InfoRow.KeyValue("نوع المصروف", state.selectedType ?: "الكل"))
                    if (state.searchQuery.isNotBlank()) {
                        add(PdfExporter.InfoRow.KeyValue("البحث", state.searchQuery.trim()))
                    }
                    add(PdfExporter.InfoRow.KeyValue("عدد السجلات", "${allRows.size}"))
                    if (hasSalaryData) {
                        add(PdfExporter.InfoRow.KeyValue(
                            "يشمل", "مصروفات تشغيلية + سحوبات الرواتب"
                        ))
                    }
                }
            ),
            PdfExporter.PdfBlock.Spacer(12f),
            PdfExporter.PdfBlock.Table(expensesPdfTable(state)),
            PdfExporter.PdfBlock.Spacer(12f),
            PdfExporter.PdfBlock.SummaryGrid(
                rows = buildList {
                    add(
                        listOf(
                            PdfExporter.SummaryBox(
                                "إجمالي المصروفات",
                                CurrencyFormatter.formatAmount(state.totalAmount),
                                PdfExporter.SECONDARY
                            ),
                            PdfExporter.SummaryBox(
                                "عدد السجلات", "${allRows.size}", PdfExporter.INFO
                            )
                        )
                    )
                    if (hasSalaryData) {
                        add(
                            listOf(
                                PdfExporter.SummaryBox(
                                    "سحوبات الرواتب",
                                    CurrencyFormatter.formatAmount(state.salaryTotal),
                                    PdfExporter.WARNING
                                ),
                                PdfExporter.SummaryBox(
                                    "مصروفات تشغيلية",
                                    CurrencyFormatter.formatAmount(state.operationalTotal),
                                    PdfExporter.INFO
                                )
                            )
                        )
                    }
                }
            )
        ),
        fileName = PdfExporter.generateFileName("تقرير المصروفات")
    )
}

/** Screen and PDF consume the same finalized rows, never merge withdrawals again. */
internal fun expensesPdfTable(state: ExpensesReportUiState): PdfExporter.PdfTable {
    val allRows = state.groups.flatMap { it.rows }
    val showEmployee = allRows.any { it.employeeId != null || it.employeeName != null || it.isSalaryWithdrawal }
    val headers = listOf("التاريخ", "المبلغ", "النوع", "الوصف") + if (showEmployee) listOf("الموظف") else emptyList()
    return PdfExporter.PdfTable(
        headers = headers,
        rows = allRows.map { row ->
            listOf(row.displayDate.take(10).replace('-', '/'), CurrencyFormatter.formatAmount(row.amount),
                row.type, row.description.ifBlank { "-" }) +
                if (showEmployee) listOf(row.employeeName ?: if (row.isSalaryWithdrawal) "غير محدد" else "-") else emptyList()
        },
        totalRow = listOf("الإجمالي", CurrencyFormatter.formatAmount(state.totalAmount), "", "") +
            if (showEmployee) listOf("") else emptyList()
        // بلا columnWeights: عرض intrinsic كما Dart.
    )
}
