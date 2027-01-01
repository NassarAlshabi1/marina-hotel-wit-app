package com.marina.marina.presentation.reports

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.background
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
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
import com.marina.marina.ui.components.MarinaTone
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** تقرير الدخل والمصروفات — UI port of `income_expense_report_screen.dart`. */
@Composable
fun IncomeExpenseReportScreen(
    onBack: () -> Unit = {},
    viewModel: IncomeExpenseReportViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var exportMenuExpanded by remember { mutableStateOf(false) }
    var exporting by remember { mutableStateOf(false) }
    var exportError by remember { mutableStateOf<String?>(null) }
    var pendingPdfToSave by remember { mutableStateOf<File?>(null) }
    var pendingCsvToSave by remember { mutableStateOf<String?>(null) }
    val canExport = state.entries.isNotEmpty() && state.canExport && !exporting

    // حفظ فعلي باختيار المستخدم مكان الملف (CreateDocument)، لا cache فقط.
    val savePdfLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("application/pdf")
    ) { uri ->
        val source = pendingPdfToSave
        pendingPdfToSave = null
        if (uri != null && source != null) {
            scope.launch {
                try {
                    withContext(Dispatchers.IO) {
                        PdfExporter.copyFileToUri(context, source, uri)
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    exportError = e.message ?: "تعذر حفظ ملف PDF"
                }
            }
        }
    }
    val saveCsvLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.CreateDocument("text/csv")
    ) { uri ->
        val csv = pendingCsvToSave
        pendingCsvToSave = null
        if (uri != null && csv != null) {
            scope.launch {
                try {
                    withContext(Dispatchers.IO) {
                        PdfExporter.writeTextToUri(context, uri, csv)
                    }
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    exportError = e.message ?: "تعذر حفظ ملف CSV"
                }
            }
        }
    }

    fun runPdfExport(action: String) {
        if (!canExport) return
        exporting = true
        val snapshot = state.copy(groups = viewModel.groupsForExport())
        scope.launch {
            try {
                val file = withContext(Dispatchers.IO) {
                    exportIncomeExpensePdf(context, snapshot)
                }
                when (action) {
                    "print" -> PdfExporter.printPdf(
                        context, file, "تقرير الدخل والمصروفات الشامل"
                    )
                    "save" -> {
                        pendingPdfToSave = file
                        savePdfLauncher.launch(file.name)
                    }
                    else -> PdfExporter.sharePdf(
                        context, file, "تقرير الدخل والمصروفات الشامل"
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                exportError = e.message ?: "تعذر تصدير ملف PDF"
            } finally {
                exporting = false
            }
        }
    }

    fun runCsvExport(save: Boolean) {
        if (!canExport) return
        exporting = true
        val csv = viewModel.buildCsv()
        val fileName = PdfExporter.generateFileName("تقرير الدخل والمصروفات")
            .removeSuffix(".pdf") + ".csv"
        scope.launch {
            try {
                if (save) {
                    pendingCsvToSave = csv
                    saveCsvLauncher.launch(fileName)
                } else {
                    // CSV كمرفق ملف فعلي، لا نصاً داخل رسالة المشاركة.
                    val file = withContext(Dispatchers.IO) {
                        PdfExporter.writeTextFile(context, fileName, csv)
                    }
                    PdfExporter.shareFile(
                        context, file, "تقرير الدخل والمصروفات", "text/csv"
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                exportError = e.message ?: "تعذر تصدير ملف CSV"
            } finally {
                exporting = false
            }
        }
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            topBar = {
                MarinaTopAppBar(
                    title = { Text("تقرير الدخل والمصروفات", style = AppTypography.titleLarge) },
                    navigationIcon = {
                        MarinaBackButton(onClick = onBack)
                    },
                    actions = {
                        Box {
                            TextButton(
                                onClick = { exportMenuExpanded = true },
                                enabled = canExport
                            ) {
                                if (exporting) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(16.dp),
                                        strokeWidth = 2.dp
                                    )
                                } else {
                                    Text(
                                        "تصدير",
                                        color = if (canExport) {
                                            AppColors.PrimaryColor
                                        } else {
                                            AppColors.TextSecondary
                                        }
                                    )
                                }
                            }
                            DropdownMenu(
                                expanded = exportMenuExpanded,
                                onDismissRequest = { exportMenuExpanded = false }
                            ) {
                                DropdownMenuItem(
                                    text = { Text("مشاركة PDF مجمع ${incomeExpenseGroupByLabel(state.groupBy)}") },
                                    onClick = {
                                        exportMenuExpanded = false
                                        runPdfExport("share")
                                    }
                                )
                                DropdownMenuItem(
                                    text = { Text("طباعة PDF") },
                                    onClick = {
                                        exportMenuExpanded = false
                                        runPdfExport("print")
                                    }
                                )
                                DropdownMenuItem(
                                    text = { Text("حفظ PDF في ملف") },
                                    onClick = {
                                        exportMenuExpanded = false
                                        runPdfExport("save")
                                    }
                                )
                                DropdownMenuItem(
                                    text = { Text("مشاركة CSV كملف") },
                                    onClick = {
                                        exportMenuExpanded = false
                                        runCsvExport(save = false)
                                    }
                                )
                                DropdownMenuItem(
                                    text = { Text("حفظ CSV في ملف") },
                                    onClick = {
                                        exportMenuExpanded = false
                                        runCsvExport(save = true)
                                    }
                                )
                            }
                        }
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
                        FilterChip(
                            selected = state.detailedMode,
                            onClick = { viewModel.setDetailedMode(true) },
                            label = { Text("تفصيلي", style = MaterialTheme.typography.bodySmall) }
                        )
                        FilterChip(
                            selected = !state.detailedMode,
                            onClick = { viewModel.setDetailedMode(false) },
                            label = { Text("ملخص", style = MaterialTheme.typography.bodySmall) }
                        )
                        Spacer(modifier = Modifier.weight(1f))
                        ReportSearchButton(onClick = { viewModel.fetch() }, loading = state.isLoading)
                    }
                }
                item {
                    // التجميع ظاهر دائماً لأنه يحكم العرض والتصدير معاً،
                    // حتى في وضع الملخص.
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp)
                    ) {
                        Text(
                            "تجميع:",
                            style = MaterialTheme.typography.bodySmall,
                            color = AppColors.TextSecondary
                        )
                        listOf("daily" to "يومي", "monthly" to "شهري", "yearly" to "سنوي")
                            .forEach { (key, label) ->
                                FilterChip(
                                    selected = state.groupBy == key,
                                    onClick = { viewModel.setGroupBy(key) },
                                    label = {
                                        Text(label, style = MaterialTheme.typography.bodySmall)
                                    }
                                )
                            }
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

                // Summary stat cards (Dart l.2453-2508).
                item {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                            ReportStat("إجمالي الدخل", CurrencyFormatter.formatAmount(state.incomeTotal), MarinaTone.Success, Modifier.weight(1f))
                            ReportStat("إجمالي المصروفات", CurrencyFormatter.formatAmount(state.expenseTotal), MarinaTone.Danger, Modifier.weight(1f))
                            ReportStat("مصروفات الرواتب", CurrencyFormatter.formatAmount(state.salaryTotal), MarinaTone.Warning, Modifier.weight(1f))
                        }
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                            ReportStat(
                                "صافي الربح", CurrencyFormatter.formatAmount(state.net),
                                if (state.net >= 0) MarinaTone.Primary else MarinaTone.Danger,
                                Modifier.weight(1f), large = true
                            )
                            ReportStat("ديون مستحقة", CurrencyFormatter.formatAmount(state.unsettledDebtsAmount), MarinaTone.Primary, Modifier.weight(1f), large = true)
                            ReportStat("التزام الرواتب", CurrencyFormatter.formatAmount(state.totalSalaryObligation), MarinaTone.Primary, Modifier.weight(1f), large = true)
                        }
                    }
                }

                // Summary mode counts (Dart _buildStatsList).
                if (!state.detailedMode) {
                    item {
                        MarinaCard(modifier = Modifier.fillMaxWidth(), variant = MarinaCardVariant.Section) {
                            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                IndicatorsRow("عدد معاملات الدخل", "${state.entries.count { it.isIncome }}")
                                IndicatorsRow("عدد معاملات المصروفات", "${state.entries.count { !it.isIncome }}")
                                IndicatorsRow("عدد معاملات الرواتب", "${state.entries.count { !it.isIncome && it.isSalary }}")
                                IndicatorsRow("حجوزات الفترة", "${state.bookingsInPeriod}")
                                IndicatorsRow("حجوزات نشطة", "${state.activeBookings}")
                                IndicatorsRow("حجوزات منتهية", "${state.checkoutBookings}")
                                IndicatorsRow("موظفون نشطون", "${state.activeEmployees}")
                                IndicatorsRow("موظفون منتهي خدمتهم", "${state.terminatedEmployees}")
                            }
                        }
                    }
                }

                // Financial indicators table (Dart l.1080-1133).
                item {
                    MarinaCard(modifier = Modifier.fillMaxWidth(), variant = MarinaCardVariant.Section) {
                        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text("المؤشرات المالية الرئيسية", fontWeight = FontWeight.Bold, color = AppColors.PrimaryColor, fontSize = 13.sp)
                            IndicatorsRow(
                                "هامش الربح", "${CurrencyFormatter.formatPercent(state.profitMargin)} ${rating(state.profitMargin, 20.0, 10.0, true)}",
                                ratingColor(state.profitMargin, 20.0, 10.0)
                            )
                            IndicatorsRow(
                                "نسبة المصروفات من الدخل", "${CurrencyFormatter.formatPercent(state.expenseRatio)} ${rating(100 - state.expenseRatio, 40.0, 20.0, true)}",
                                ratingColor(100 - state.expenseRatio, 40.0, 20.0)
                            )
                            IndicatorsRow(
                                "نسبة الرواتب من الدخل", "${CurrencyFormatter.formatPercent(state.salaryExpenseRatio)} ${rating(100 - state.salaryExpenseRatio, 70.0, 50.0, true)}",
                                ratingColor(100 - state.salaryExpenseRatio, 70.0, 50.0)
                            )
                            IndicatorsRow(
                                "قدرة تغطية الديون",
                                if (state.debtCoverage > 0) "${CurrencyFormatter.formatRatio(state.debtCoverage)}x ${rating(state.debtCoverage, 2.0, 1.0, false)}" else "غير كافٍ",
                                if (state.debtCoverage > 2) AppColors.SuccessColor else if (state.debtCoverage > 1) AppColors.WarningColor else AppColors.DangerColor
                            )
                        }
                    }
                }

                // Detailed grouped list (Dart _buildCombinedList / grouped view).
                if (state.detailedMode) {
                    if (state.groups.isEmpty() && !state.isLoading && state.error == null) {
                        item { ReportEmptyCard("لا توجد بيانات", "لا يوجد دخل أو مصروفات ضمن الفترة المحددة.") }
                    } else {
                        state.groups.forEach { group ->
                            item(key = "group_${group.key}") {
                                IncomeExpenseGroupCard(group)
                            }
                        }
                    }
                }
            }
        }
    }
    exportError?.let { message ->
        AlertDialog(
            onDismissRequest = { exportError = null },
            title = { Text("فشل التصدير") },
            text = { Text(message) },
            confirmButton = {
                TextButton(onClick = { exportError = null }) { Text("حسناً") }
            }
        )
    }
}

private fun rating(value: Double, excellent: Double, good: Double, greaterIsBetter: Boolean): String = when {
    value >= excellent -> "ممتاز"
    value >= good -> "جيد"
    value > 0 -> "مقبول"
    else -> if (greaterIsBetter) "خسارة" else "مرتفع"
}

@Composable
private fun ratingColor(value: Double, excellent: Double, good: Double): Color = when {
    value >= excellent -> AppColors.SuccessColor
    value >= good -> AppColors.WarningColor
    value > 0 -> AppColors.TextSecondary
    else -> AppColors.DangerColor
}

@Composable
private fun IndicatorsRow(label: String, value: String, valueColor: Color? = null) {
    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        Text(label, fontSize = 11.sp, color = AppColors.TextSecondary)
        Text(value, style = MaterialTheme.typography.labelSmall, color = valueColor ?: AppColors.TextPrimary, fontWeight = FontWeight.SemiBold)
    }
}

@Composable
private fun IncomeExpenseGroupCard(group: ReportGroup) {
    MarinaCard(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(group.label, fontWeight = FontWeight.Bold, fontSize = 13.sp, color = AppColors.PrimaryColor)
                Text(
                    if (group.net >= 0) "ربح: ${CurrencyFormatter.formatAmount(group.net)}" else "خسارة: ${CurrencyFormatter.formatAmount(-group.net)}",
                    style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold,
                    color = if (group.net >= 0) AppColors.SuccessColor else AppColors.DangerColor
                )
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                ReportStat("الدخل", CurrencyFormatter.formatAmount(group.incomeTotal), MarinaTone.Success, Modifier.weight(1f))
                ReportStat("المصروفات", CurrencyFormatter.formatAmount(group.expenseTotal), MarinaTone.Danger, Modifier.weight(1f))
                ReportStat("الرواتب", CurrencyFormatter.formatAmount(group.salaryTotal), MarinaTone.Warning, Modifier.weight(1f))
                ReportStat(
                    "الصافي", CurrencyFormatter.formatAmount(group.net),
                    if (group.net >= 0) MarinaTone.Primary else MarinaTone.Danger,
                    Modifier.weight(1f)
                )
            }
            HorizontalDivider(color = AppColors.DividerColor.copy(alpha = 0.5f))
            group.entries.take(30).forEach { entry ->
                Row(
                    modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        if (entry.isIncome) "⬇️" else if (entry.isSalary) "👥" else "⬆️",
                        fontSize = 13.sp
                    )
                    Column(modifier = Modifier.weight(1f)) {
                        Text(entry.description, fontSize = 11.sp, maxLines = 1)
                        Text(
                            // تاريخ القيد يومه الفندقي المحلول لا تقويمي تسجيله.
                            "${entry.dateKey.replace('-', '/')} • " +
                                when {
                                    entry.isIncome -> "دخل"
                                    entry.isSalary -> "راتب"
                                    else -> "مصروف"
                                },
                            fontSize = 11.sp, color = AppColors.TextSecondary
                        )
                    }
                    Text(
                        (if (entry.isIncome) "+" else "-") + CurrencyFormatter.formatAmount(entry.amount),
                        style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold,
                        color = if (entry.isIncome) AppColors.SuccessColor else AppColors.DangerColor
                    )
                }
            }
            if (group.entries.size > 30) {
                Text("... و${group.entries.size - 30} معاملة أخرى", fontSize = 11.sp, color = AppColors.TextSecondary)
            }
        }
    }
}

private fun incomeTypeArabic(raw: String): String = when (raw) {
    "room_payment" -> "إيجار غرفة"
    "other_income" -> "إيرادات أخرى"
    "deposit" -> "تأمين"
    "service" -> "خدمات"
    "penalty" -> "غرامات"
    "" -> "إقامة"
    else -> raw
}

private fun percentText(part: Double, whole: Double): String =
    CurrencyFormatter.formatPercentOf(part, whole)

/**
 * نظير IncomeExpenseReportPdf في Dart: تسعة أقسام بعناوين شريطية،
 * ملخص تنفيذي 6 بطاقات، تحليلات طرق دفع وفئات، موارد بشرية،
 * حجوزات، مؤشرات بتقييم، وملخص محاسبي — من بيانات الحالة القائمة.
 * ملحوظة: نسبة الإشغال ومتوسط سعر الليلة في Dart يحتاجان عدد الغرف
 * وليالي الإشغال غير الموجودة في حالة Kotlin، فاستُبدلا بحجوزات
 * الفترة/النشطة/المنتهية المتاحة دون اختراع أرقام.
 */
internal fun exportIncomeExpensePdf(
    context: android.content.Context,
    state: IncomeExpenseReportUiState
): java.io.File {
    val totalIncome = state.incomeTotal
    val totalExpenses = state.expenseTotal
    val operationalTotal = (totalExpenses - state.salaryTotal).coerceAtLeast(0.0)
    val netProfit = state.net
    val margin = state.profitMargin
    fun fmt(v: Double) = CurrencyFormatter.formatAmount(v)
    val band = PdfExporter.PdfTitleStyle.BAND

    val revenueRows = state.entries.filter { it.isIncome }.sortedBy { it.date }
    val expenseRows = state.entries.filter { !it.isIncome }.sortedBy { it.date }
    val roomIncome = revenueRows
        .filter { it.revenueType.isBlank() || it.revenueType == "room_payment" }
        .sumOf { it.amount }
    val otherIncome = totalIncome - roomIncome

    val blocks = mutableListOf<PdfExporter.PdfBlock>()
    blocks += PdfExporter.PdfBlock.SectionTitle("الملخص التنفيذي", band)
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    blocks += PdfExporter.PdfBlock.Stats(
        items = listOf(
            PdfExporter.PdfStat("إجمالي الإيرادات", fmt(totalIncome), PdfExporter.SUCCESS),
            PdfExporter.PdfStat("إجمالي المصروفات", fmt(totalExpenses), PdfExporter.DANGER),
            PdfExporter.PdfStat("مصروفات الرواتب", fmt(state.salaryTotal), PdfExporter.WARNING),
            PdfExporter.PdfStat("مصروفات تشغيلية", fmt(operationalTotal), PdfExporter.INFO),
            PdfExporter.PdfStat(
                if (netProfit >= 0) "صافي الربح" else "صافي الخسارة",
                fmt(kotlin.math.abs(netProfit)),
                if (netProfit >= 0) PdfExporter.SUCCESS else PdfExporter.DANGER
            ),
            PdfExporter.PdfStat(
                "هامش الربح",
                CurrencyFormatter.formatPercent(margin),
                if (margin >= 0) PdfExporter.SUCCESS else PdfExporter.DANGER
            )
        )
    )

    // ملخص مجمع بحسب اختيار يومي/شهري/سنوي — يُحسب دائمًا من
    // القيود والاختيار الحاليين، لا من مجموعات حالة قديمة.
    val exportGroups = buildIncomeExpenseGroups(state.entries, state.groupBy)
        .sortedBy { it.key }
    blocks += PdfExporter.PdfBlock.SectionTitle(
        "ملخص مجمع ${incomeExpenseGroupByLabel(state.groupBy)}",
        band
    )
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    blocks += PdfExporter.PdfBlock.Table(
        PdfExporter.PdfTable(
            headers = listOf(
                "الفترة", "الدخل", "المصروفات", "الرواتب", "الصافي", "القيود"
            ),
            rows = exportGroups.map { group ->
                listOf(
                    group.label,
                    fmt(group.incomeTotal),
                    fmt(group.expenseTotal),
                    fmt(group.salaryTotal),
                    fmt(group.net),
                    "${group.count}"
                )
            },
            totalRow = listOf(
                "الإجمالي",
                fmt(totalIncome),
                fmt(totalExpenses),
                fmt(state.salaryTotal),
                fmt(netProfit),
                "${state.entries.size}"
            ),
            columnWeights = listOf(1.7f, 1.0f, 1.0f, 0.9f, 1.0f, 0.65f),
            alignments = listOf(
                PdfExporter.PdfAlign.RIGHT,
                PdfExporter.PdfAlign.CENTER,
                PdfExporter.PdfAlign.CENTER,
                PdfExporter.PdfAlign.CENTER,
                PdfExporter.PdfAlign.CENTER,
                PdfExporter.PdfAlign.CENTER
            )
        )
    )

    blocks += PdfExporter.PdfBlock.SectionTitle("تفاصيل الإيرادات", band)
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    if (revenueRows.isEmpty()) {
        blocks += PdfExporter.PdfBlock.EmptyNote("لا توجد إيرادات في الفترة المحددة")
    } else {
        blocks += PdfExporter.PdfBlock.Table(
            PdfExporter.PdfTable(
                headers = listOf("#", "التاريخ", "الغرفة", "النزيل", "طريقة الدفع", "نوع الإيراد", "المبلغ"),
                rows = revenueRows.mapIndexed { i, e ->
                    listOf(
                        "${i + 1}", e.dateKey.replace('-', '/'),
                        e.roomNumber.ifBlank { "-" }, e.guestName.ifBlank { "-" },
                        translateMethod(e.paymentMethod).ifBlank { "-" },
                        incomeTypeArabic(e.revenueType), fmt(e.amount)
                    )
                },
                columnWeights = listOf(0.55f, 1.15f, 0.8f, 1.5f, 1.0f, 1.0f, 1.05f),
                alignments = listOf(
                    PdfExporter.PdfAlign.CENTER, PdfExporter.PdfAlign.CENTER,
                    PdfExporter.PdfAlign.CENTER, PdfExporter.PdfAlign.RIGHT,
                    PdfExporter.PdfAlign.CENTER, PdfExporter.PdfAlign.CENTER,
                    PdfExporter.PdfAlign.CENTER
                )
            )
        )
    }

    blocks += PdfExporter.PdfBlock.SectionTitle("تحليل طرق الدفع", band)
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    val methodGroups = revenueRows.groupBy { translateMethod(it.paymentMethod).ifBlank { "أخرى" } }
        .map { (method, rows) -> Triple(method, rows.sumOf { it.amount }, rows.size) }
        .sortedByDescending { it.second }
    blocks += PdfExporter.PdfBlock.Table(
        PdfExporter.PdfTable(
            headers = listOf("طريقة الدفع", "المبلغ", "العدد", "النسبة"),
            rows = methodGroups.map {
                listOf(it.first, fmt(it.second), "${it.third}", percentText(it.second, totalIncome))
            },
            totalRow = listOf("الإجمالي", fmt(totalIncome), "${revenueRows.size}", "100%"),
            columnWeights = listOf(1.5f, 1.2f, 0.8f, 0.8f),
            alignments = listOf(
                PdfExporter.PdfAlign.RIGHT, PdfExporter.PdfAlign.CENTER,
                PdfExporter.PdfAlign.CENTER, PdfExporter.PdfAlign.CENTER
            )
        )
    )

    blocks += PdfExporter.PdfBlock.SectionTitle("تفاصيل المصروفات", band)
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    if (expenseRows.isEmpty()) {
        blocks += PdfExporter.PdfBlock.EmptyNote("لا توجد مصروفات في الفترة المحددة")
    } else {
        blocks += PdfExporter.PdfBlock.Table(
            PdfExporter.PdfTable(
                headers = listOf("#", "التاريخ", "النوع", "الوصف", "المبلغ"),
                rows = expenseRows.mapIndexed { i, e ->
                    listOf(
                        "${i + 1}", e.dateKey.replace('-', '/'),
                        if (e.isSalary) "رواتب" else e.revenueType.ifBlank { "-" },
                        e.description.ifBlank { "-" }, fmt(e.amount)
                    )
                },
                columnWeights = listOf(0.55f, 1.15f, 1.35f, 2.35f, 1.05f),
                alignments = listOf(
                    PdfExporter.PdfAlign.CENTER, PdfExporter.PdfAlign.CENTER,
                    PdfExporter.PdfAlign.RIGHT, PdfExporter.PdfAlign.RIGHT,
                    PdfExporter.PdfAlign.CENTER
                )
            )
        )
    }

    blocks += PdfExporter.PdfBlock.SectionTitle("تحليل المصروفات حسب الفئة", band)
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    val categoryGroups = expenseRows
        .groupBy { if (it.isSalary) "رواتب" else it.revenueType.ifBlank { "أخرى" } }
        .map { (category, rows) -> category to rows.sumOf { it.amount } }
        .sortedByDescending { it.second }
    blocks += PdfExporter.PdfBlock.Table(
        PdfExporter.PdfTable(
            headers = listOf("الفئة", "المبلغ", "النسبة من الإيرادات", "النسبة من المصروفات"),
            rows = categoryGroups.map {
                listOf(
                    it.first, fmt(it.second),
                    percentText(it.second, totalIncome),
                    percentText(it.second, totalExpenses)
                )
            },
            totalRow = listOf(
                "الإجمالي", fmt(totalExpenses),
                percentText(totalExpenses, totalIncome), "100%"
            ),
            columnWeights = listOf(1.5f, 1.2f, 1.15f, 1.15f),
            alignments = listOf(
                PdfExporter.PdfAlign.RIGHT, PdfExporter.PdfAlign.CENTER,
                PdfExporter.PdfAlign.CENTER, PdfExporter.PdfAlign.CENTER
            )
        )
    )

    blocks += PdfExporter.PdfBlock.SectionTitle("تكاليف الموارد البشرية", band)
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    blocks += PdfExporter.PdfBlock.Table(
        PdfExporter.PdfTable(
            headers = listOf("البند", "المبلغ"),
            rows = listOf(
                listOf("إجمالي الرواتب", fmt(state.salaryTotal)),
                listOf("عدد الموظفين النشطين", "${state.activeEmployees}"),
                listOf("موظفون منتهي خدمتهم", "${state.terminatedEmployees}"),
                listOf("إجمالي الالتزام بالرواتب", fmt(state.totalSalaryObligation)),
                listOf(
                    "متوسط الراتب الشهري",
                    fmt(
                        if (state.activeEmployees > 0) {
                            state.totalSalaryObligation / state.activeEmployees
                        } else 0.0
                    )
                ),
                listOf("النسبة من الإيرادات", percentText(state.salaryTotal, totalIncome)),
                listOf("النسبة من المصروفات", percentText(state.salaryTotal, totalExpenses))
            ),
            columnWeights = listOf(1.6f, 1.2f),
            alignments = listOf(PdfExporter.PdfAlign.RIGHT, PdfExporter.PdfAlign.CENTER)
        )
    )

    blocks += PdfExporter.PdfBlock.SectionTitle("إحصائيات الحجوزات والإشغال", band)
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    blocks += PdfExporter.PdfBlock.Table(
        PdfExporter.PdfTable(
            headers = listOf("البند", "القيمة"),
            rows = listOf(
                listOf("حجوزات الفترة", "${state.bookingsInPeriod}"),
                listOf("حجوزات نشطة", "${state.activeBookings}"),
                listOf("حجوزات منتهية", "${state.checkoutBookings}"),
                listOf("عدد المعاملات", "${state.entries.size}")
            ),
            columnWeights = listOf(1.6f, 1.2f),
            alignments = listOf(PdfExporter.PdfAlign.RIGHT, PdfExporter.PdfAlign.CENTER)
        )
    )

    blocks += PdfExporter.PdfBlock.SectionTitle("المؤشرات المالية الرئيسية", band)
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    fun evaluate(value: Double, good: Double, fair: Double, higherBetter: Boolean): String =
        if (higherBetter) {
            when {
                value >= good -> "جيد"
                value >= fair -> "متوسط"
                else -> "يحتاج تحسين"
            }
        } else {
            when {
                value <= good -> "جيد"
                value <= fair -> "متوسط"
                else -> "يحتاج تحسين"
            }
        }
    blocks += PdfExporter.PdfBlock.Table(
        PdfExporter.PdfTable(
            headers = listOf("المؤشر", "القيمة", "التقييم"),
            rows = listOf(
                listOf(
                    "هامش الربح",
                    CurrencyFormatter.formatPercent(margin),
                    evaluate(margin, 30.0, 10.0, true)
                ),
                listOf(
                    "نسبة المصروفات إلى الإيرادات",
                    CurrencyFormatter.formatPercent(state.expenseRatio),
                    evaluate(state.expenseRatio, 60.0, 80.0, false)
                ),
                listOf(
                    "نسبة الرواتب إلى الإيرادات",
                    CurrencyFormatter.formatPercent(state.salaryExpenseRatio),
                    evaluate(state.salaryExpenseRatio, 30.0, 40.0, false)
                ),
                listOf(
                    "تغطية الديون",
                    CurrencyFormatter.formatRatio(state.debtCoverage),
                    evaluate(state.debtCoverage, 1.0, 0.5, true)
                )
            ),
            columnWeights = listOf(1.8f, 1.0f, 1.0f),
            alignments = listOf(
                PdfExporter.PdfAlign.RIGHT, PdfExporter.PdfAlign.CENTER,
                PdfExporter.PdfAlign.CENTER
            )
        )
    )

    blocks += PdfExporter.PdfBlock.SectionTitle("الملخص المحاسبي الشامل", band)
    blocks += PdfExporter.PdfBlock.Spacer(6f)
    blocks += PdfExporter.PdfBlock.Table(
        PdfExporter.PdfTable(
            headers = listOf("البند", "المبلغ"),
            rows = listOf(
                listOf("إيرادات الغرف", fmt(roomIncome)),
                listOf("إيرادات أخرى", fmt(otherIncome)),
                listOf("إجمالي الإيرادات", fmt(totalIncome)),
                listOf("مصروفات تشغيلية", fmt(operationalTotal)),
                listOf("رواتب الموظفين", fmt(state.salaryTotal)),
                listOf("إجمالي المصروفات", fmt(totalExpenses)),
                listOf(
                    if (netProfit >= 0) "صافي الربح" else "صافي الخسارة",
                    fmt(kotlin.math.abs(netProfit))
                )
            ),
            columnWeights = listOf(1.6f, 1.2f),
            alignments = listOf(PdfExporter.PdfAlign.RIGHT, PdfExporter.PdfAlign.CENTER)
        )
    )

    return PdfExporter.buildReport(
        context = context,
        reportTitle = "تقرير الدخل والمصروفات الشامل",
        periodText = "الفترة من تاريخ ${state.range.fromHotelDayKey} إلى تاريخ ${state.range.toHotelDayKey}",
        blocks = blocks,
        fileName = PdfExporter.generateFileName("تقرير الدخل والمصروفات الشامل")
    )
}
