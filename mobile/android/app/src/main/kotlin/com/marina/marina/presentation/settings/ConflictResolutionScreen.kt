package com.marina.marina.presentation.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import com.marina.marina.ui.components.MarinaSnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.MarinaToolbarActionButton
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.data.remote.SyncErrorRecord
import com.marina.marina.data.sync.ConflictReport
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.presentation.common.CollectUiEvents

private enum class ConflictAction { ADOPT_LOCAL, ADOPT_SERVER, DISMISS }

/**
 * شاشة معالجة التعارضات: كل تعارضات المزامنة وأخطائها والصفوف
 * المدفونة في مكان واحد، بفروق الحقول وإجراءات حسم لكل تعارض
 * (اعتماد المحلي/الخادم/تجاهل)، وزر «نسخ كل الأخطاء» ينسخ تقريراً
 * نصياً كاملاً واحداً، ونسخ منفرد لكل عنصر.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConflictResolutionScreen(
    onBack: () -> Unit = {},
    viewModel: ConflictResolutionViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val deadLetter by viewModel.deadLetter.collectAsStateWithLifecycle()
    val clipboard = LocalClipboardManager.current
    val snackbar = remember { SnackbarHostState() }
    var pending by remember { mutableStateOf<Pair<SyncConflictEntity, ConflictAction>?>(null) }
    var pendingDiscard by remember { mutableStateOf<OutboxEntity?>(null) }

    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        snackbar.showSnackbar(event.text)
    }

    val total = state.conflicts.size + state.errors.size + deadLetter.size

    Scaffold(
        containerColor = AppColors.BackgroundColor,
        snackbarHost = { MarinaSnackbarHost(snackbar) },
        topBar = {
            MarinaTopAppBar(
                title = { Text("معالجة التعارضات", style = MaterialTheme.typography.titleLarge) },
                navigationIcon = { MarinaBackButton(onClick = onBack) },
                actions = {
                    MarinaToolbarActionButton(onClick = viewModel::refreshErrors) {
                        Icon(Icons.Default.Refresh, contentDescription = "تحديث")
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
            contentPadding = PaddingValues(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            item {
                MarinaCard(modifier = Modifier.fillMaxWidth(), variant = MarinaCardVariant.Section) {
                    Column(
                        modifier = Modifier.padding(16.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Icon(
                                Icons.Default.ErrorOutline,
                                contentDescription = null,
                                tint = if (total == 0) AppColors.SuccessColor else AppColors.WarningColor,
                                modifier = Modifier.size(22.dp)
                            )
                            Spacer(Modifier.width(8.dp))
                            Text(
                                if (total == 0) "لا تعارضات أو أخطاء محفوظة"
                                else "التعارضات: ${state.conflicts.size} · الأخطاء: ${state.errors.size} · المدفونة: ${deadLetter.size}",
                                fontWeight = FontWeight.Bold,
                                color = AppColors.TextPrimary
                            )
                        }
                        Text(
                            "اعتماد المحلي يعيد رفع اللقطة المحلية بطوابع طازجة، واعتماد الخادم يطبّق نسخة الخادم محلياً، " +
                                "والتجاهل يحذف سجل التعارض فقط. التقرير المنسوخ يتضمن الحمولات كاملة؛ راجعه قبل مشاركته.",
                            style = MaterialTheme.typography.bodySmall,
                            color = AppColors.TextSecondary
                        )
                        Button(
                            onClick = {
                                clipboard.setText(AnnotatedString(viewModel.fullReport(deadLetter)))
                            },
                            enabled = total > 0,
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Icon(Icons.Default.ContentCopy, contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(8.dp))
                            Text("نسخ كل الأخطاء")
                        }
                    }
                }
            }

            if (total == 0) {
                item {
                    MarinaCard(modifier = Modifier.fillMaxWidth(), variant = MarinaCardVariant.Section) {
                        Box(
                            modifier = Modifier.fillMaxWidth().padding(28.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            Text("لا توجد تعارضات أو أخطاء مزامنة محفوظة حالياً.", color = AppColors.TextSecondary)
                        }
                    }
                }
            }

            if (state.conflicts.isNotEmpty()) {
                item { SectionTitle("تعارضات المزامنة") }
                items(state.conflicts, key = { "conflict-${it.id}" }) { entry ->
                    ConflictCard(
                        entry = entry,
                        busy = state.busyConflictId == entry.id,
                        onCopy = { clipboard.setText(AnnotatedString(ConflictReport.conflictText(entry))) },
                        onAction = { pending = entry to it }
                    )
                }
            }

            if (deadLetter.isNotEmpty()) {
                item { SectionTitle("الصفوف المدفونة") }
                items(deadLetter, key = { "dead-${it.id}" }) { row ->
                    DeadLetterCard(
                        row = row,
                        onCopy = { clipboard.setText(AnnotatedString(ConflictReport.deadLetterText(row))) },
                        onRetry = { viewModel.retryDeadLetter(row) },
                        onDiscard = { pendingDiscard = row }
                    )
                }
            }

            if (state.errors.isNotEmpty()) {
                item { SectionTitle("أخطاء المزامنة") }
                items(state.errors, key = { it.id.ifBlank { "${it.occurredAtMillis}-${it.operation}" } }) { entry ->
                    ErrorCard(
                        entry = entry,
                        onCopy = { clipboard.setText(AnnotatedString(ConflictReport.errorText(entry))) }
                    )
                }
            }
        }
    }

    pending?.let { (entry, action) ->
        val (title, body) = when (action) {
            ConflictAction.ADOPT_LOCAL -> "اعتماد النسخة المحلية؟" to
                "ستُعاد إدراج اللقطة المحلية لـ${entry.targetTable} للرفع بطوابع طازجة فتحسم على الخادم، ويُحذف سجل التعارض."
            ConflictAction.ADOPT_SERVER -> "اعتماد نسخة الخادم؟" to
                "ستُطبَّق نسخة الخادم لـ${entry.targetTable} محلياً مكان القيم الحالية، ويُحذف سجل التعارض."
            ConflictAction.DISMISS -> "تجاهل التعارض؟" to
                "سيُحذف سجل التعارض فقط دون تغيير أي بيانات محلية أو خادمية."
        }
        AlertDialog(
            onDismissRequest = { pending = null },
            title = { Text(title) },
            text = { Text(body) },
            confirmButton = {
                Button(onClick = {
                    when (action) {
                        ConflictAction.ADOPT_LOCAL -> viewModel.adoptLocal(entry)
                        ConflictAction.ADOPT_SERVER -> viewModel.adoptServer(entry)
                        ConflictAction.DISMISS -> viewModel.dismiss(entry)
                    }
                    pending = null
                }) { Text("تنفيذ") }
            },
            dismissButton = {
                TextButton(onClick = { pending = null }) { Text("إلغاء") }
            }
        )
    }

    pendingDiscard?.let { row ->
        AlertDialog(
            onDismissRequest = { pendingDiscard = null },
            title = { Text("تجاهل الصف المدفون؟") },
            text = {
                Text("سيُحذف صف ${row.entity} المدفون نهائياً ولن يُرفع. التعديل المحلي يبقى كما هو دون وصوله الخادم.")
            },
            confirmButton = {
                Button(onClick = {
                    viewModel.discardDeadLetter(row)
                    pendingDiscard = null
                }) { Text("تجاهل نهائياً") }
            },
            dismissButton = {
                TextButton(onClick = { pendingDiscard = null }) { Text("إلغاء") }
            }
        )
    }
}

@Composable
private fun SectionTitle(text: String) {
    Text(
        text = text,
        style = MaterialTheme.typography.titleMedium,
        color = AppColors.TextPrimary,
        modifier = Modifier.padding(top = 4.dp)
    )
}

@Composable
private fun ConflictCard(
    entry: SyncConflictEntity,
    busy: Boolean,
    onCopy: () -> Unit,
    onAction: (ConflictAction) -> Unit
) {
    val diffs = remember(entry.id, entry.localPayload, entry.remotePayload) {
        ConflictReport.fieldDiffs(entry.localPayload, entry.remotePayload)
    }
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        variant = MarinaCardVariant.List,
        borderColor = AppColors.WarningColor.copy(alpha = 0.45f)
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Text(
                text = "${entry.targetTable} · ${entry.resolution}",
                fontWeight = FontWeight.Bold,
                color = AppColors.WarningColor,
                style = MaterialTheme.typography.bodyMedium
            )
            SelectionContainer {
                Text("UUID: ${entry.uuid}", color = AppColors.TextPrimary, style = MaterialTheme.typography.bodySmall)
            }
            Text(
                "وقت التسجيل: ${entry.createdAt}",
                color = AppColors.TextSecondary,
                fontSize = 10.sp,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            if (diffs.isNotEmpty()) {
                Text("الحقول المختلفة (محلي ← خادم):", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodySmall, color = AppColors.TextPrimary)
                diffs.forEach { diff ->
                    SelectionContainer {
                        Text(
                            "${diff.field}: ${diff.localValue} ← ${diff.serverValue}",
                            style = MaterialTheme.typography.bodySmall,
                            color = AppColors.TextPrimary
                        )
                    }
                }
            } else {
                Text(
                    "لا فروق حقول قابلة للعرض بين اللقطتين (قد تكون الحمولة الخادمية نص خطأ). انسخ التفاصيل للاطلاع الكامل.",
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.TextSecondary
                )
            }
            if (busy) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(8.dp))
                    Text("جارٍ تنفيذ المعالجة…", style = MaterialTheme.typography.bodySmall, color = AppColors.TextSecondary)
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Button(
                    onClick = { onAction(ConflictAction.ADOPT_LOCAL) },
                    enabled = !busy,
                    modifier = Modifier.weight(1f)
                ) { Text("اعتماد المحلي", style = MaterialTheme.typography.bodySmall) }
                OutlinedButton(
                    onClick = { onAction(ConflictAction.ADOPT_SERVER) },
                    enabled = !busy,
                    modifier = Modifier.weight(1f)
                ) { Text("اعتماد الخادم", style = MaterialTheme.typography.bodySmall) }
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.End
            ) {
                TextButton(onClick = { onAction(ConflictAction.DISMISS) }, enabled = !busy) {
                    Text("تجاهل", style = MaterialTheme.typography.bodySmall)
                }
                TextButton(onClick = onCopy) {
                    Icon(Icons.Default.ContentCopy, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("نسخ", style = MaterialTheme.typography.bodySmall)
                }
            }
        }
    }
}

@Composable
private fun DeadLetterCard(
    row: OutboxEntity,
    onCopy: () -> Unit,
    onRetry: () -> Unit,
    onDiscard: () -> Unit
) {
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        variant = MarinaCardVariant.List,
        borderColor = AppColors.DangerColor.copy(alpha = 0.35f)
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Text(
                "${row.entity} · ${row.op} · محاولات ${row.primaryAttempts}",
                fontWeight = FontWeight.Bold,
                color = AppColors.DangerColor,
                style = MaterialTheme.typography.bodyMedium
            )
            SelectionContainer {
                Text("UUID: ${row.localUuid}", color = AppColors.TextPrimary, style = MaterialTheme.typography.bodySmall)
            }
            (row.primaryLastError ?: row.lastError)?.takeIf { it.isNotBlank() }?.let { error ->
                SelectionContainer {
                    Text(error, color = AppColors.TextPrimary, style = MaterialTheme.typography.bodySmall, lineHeight = 17.sp)
                }
            }
            Text(
                "وقت الإدراج: ${ConflictReport.formatTime(row.clientTs)}",
                color = AppColors.TextSecondary,
                fontSize = 10.sp
            )
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.End
            ) {
                TextButton(onClick = onRetry) { Text("إعادة المحاولة", style = MaterialTheme.typography.bodySmall) }
                TextButton(onClick = onDiscard) { Text("تجاهل", style = MaterialTheme.typography.bodySmall) }
                TextButton(onClick = onCopy) {
                    Icon(Icons.Default.ContentCopy, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("نسخ", style = MaterialTheme.typography.bodySmall)
                }
            }
        }
    }
}

@Composable
private fun ErrorCard(entry: SyncErrorRecord, onCopy: () -> Unit) {
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        variant = MarinaCardVariant.List,
        borderColor = AppColors.DangerColor.copy(alpha = 0.35f)
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Text(
                entry.operation,
                fontWeight = FontWeight.Bold,
                color = AppColors.DangerColor,
                style = MaterialTheme.typography.bodyMedium
            )
            Text(
                ConflictReport.formatTime(entry.occurredAtMillis) +
                    if (entry.repeatCount > 1) " · تكرر ${entry.repeatCount} مرة" else "",
                color = AppColors.TextSecondary,
                fontSize = 11.sp
            )
            SelectionContainer {
                Text(entry.message, color = AppColors.TextPrimary, fontSize = 13.sp, lineHeight = 19.sp)
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.End
            ) {
                TextButton(onClick = onCopy) {
                    Icon(Icons.Default.ContentCopy, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("نسخ", style = MaterialTheme.typography.bodySmall)
                }
            }
        }
    }
}
