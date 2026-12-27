package com.marina.marina.presentation.settings.backup

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Backup
import androidx.compose.material.icons.outlined.Backup
import androidx.compose.material.icons.filled.DataUsage
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.FileDownload
import androidx.compose.material.icons.filled.FilePresent
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.GridOn
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material.icons.filled.LockOpen
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.PhoneAndroid
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Restore
import androidx.compose.material.icons.filled.SdStorage
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ElevatedButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.data.backup.BackupFormat
import com.marina.marina.data.backup.BackupState
import com.marina.marina.data.backup.LocalBackupFile
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone
/**
 * تبويب النسخ المحلية — نقل LocalBackupsTab (local_backups_tab.dart)
 * 1:1: بطاقة معلومات التخزين، أزرار الإجراءات السريعة (نسخ الآن /
 * استيراد نسخة / تصدير Excel)، بطاقة آخر نسخة، قائمة النسخ مع قائمة
 * منبثقة (استعادة/مشاركة/حذف)، وطبقة التقدم السفلية.
 */
@Composable
fun LocalBackupsTab(
    viewModel: BackupViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val busy = state.isWorking || state.isExportingExcel
    var restoreTarget by remember { mutableStateOf<LocalBackupFile?>(null) }
    var deleteTarget by remember { mutableStateOf<LocalBackupFile?>(null) }

    // منتقي الملفات للاستيراد — نظير file_picker في Dart
    val importLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.OpenDocument()
    ) { uri ->
        if (uri != null) viewModel.importBackupFromFile(uri)
    }

    // حفظ خارج الجهاز عبر SAF (بند 11): النسخ تُكتب في الخاص
    // أولاً، والخروج لمجلد عام باختيار المستخدم الصريح هنا فقط.
    var exportTarget by remember { mutableStateOf<LocalBackupFile?>(null) }
    val exportLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.CreateDocument("application/octet-stream")
    ) { uri ->
        val target = exportTarget
        exportTarget = null
        if (uri != null && target != null) {
            viewModel.exportBackupToUri(uri, target.filePath)
        }
    }

    Box(Modifier.fillMaxSize()) {
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = androidx.compose.foundation.layout.PaddingValues(
                BackupUi.spacingMD.dp
            ),
            verticalArrangement = Arrangement.spacedBy(BackupUi.spacingSM.dp)
        ) {
            item {
                MarinaCard(modifier = Modifier.fillMaxWidth(), variant = MarinaCardVariant.Section) {
                    Text(
                        "نسخ محلية دون الحاجة إلى رفع سحابي\n\n" +
                            "أنشئ نسخة JSON.gz أو استورد ملف JSON / JSON.gz من نسخ التطبيق، ثم اختر استعادة من قائمة الملف. الاستيراد وحده لا يستعيد البيانات.\n\n" +
                            "هذه نسخة لجداول البيانات المدعومة وليست صورة SQLite كاملة. استعادة SQLite موقوفة؛ ملفات Excel ونسخ حقول الصيانة ليست بدائل عنها.\n\n" +
                            "احتفظ بنسخة حديثة خارج الجهاز عبر المشاركة، وأبقِ الشاشة مفتوحة حتى انتهاء العملية.",
                        modifier = Modifier.padding(16.dp),
                        style = MaterialTheme.typography.bodyMedium
                    )
                }
            }
            // معلومات التخزين
            item { StorageInfoCard(state, viewModel) }
            item { Spacer(Modifier.height(BackupUi.spacingLG.dp - 8.dp)) }

            // أزرار الإجراءات السريعة
            item { QuickActionsRow(state, viewModel, importLauncher) }
            item { Spacer(Modifier.height(BackupUi.spacingLG.dp - 8.dp)) }

            // آخر نسخة محلية
            state.lastLocalBackupTime?.let { lastBackupTime ->
                item { LastBackupCard(lastBackupTime, viewModel) }
                item { Spacer(Modifier.height(BackupUi.spacingLG.dp - 8.dp)) }
            }

            // قائمة النسخ المحلية
            item {
                BackupSectionHeader(
                    title = "النسخ المحلية (${state.localBackups.size})",
                    icon = Icons.Filled.PhoneAndroid,
                    action = {
                        IconButton(
                            onClick = { viewModel.checkStoragePermissions() },
                            enabled = !busy
                        ) {
                            Icon(Icons.Filled.Refresh, contentDescription = "تحديث")
                        }
                    }
                )
            }

            if (state.localBackups.isEmpty()) {
                item { EmptyBackupsCard() }
            } else {
                items(state.localBackups.size) { index ->
                    val backup = state.localBackups[index]
                    BackupItem(
                        backup = backup,
                        enabled = !busy,
                        onRestore = { restoreTarget = backup },
                        onShare = { viewModel.shareLocalBackup(backup.filePath) },
                        onExport = {
                            exportTarget = backup
                            exportLauncher.launch(backup.fileName)
                        },
                        onDelete = { deleteTarget = backup }
                    )
                }
            }

            item { Spacer(Modifier.height(80.dp)) }
        }

        // شريط التقدم السفلي — نظير _buildProgressOverlay
        if (state.isWorking && state.progress != null) {
            Column(
                Modifier
                    .align(Alignment.BottomCenter)
                    .fillMaxWidth()
                    // ✅ (2026-09-25) surface من الثيم بدل أبيض صلب — كان يكسر الوضع الداكن.
                    .background(MaterialTheme.colorScheme.surface)
                    .padding(16.dp)
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(20.dp),
                        strokeWidth = 2.dp
                    )
                    Spacer(Modifier.width(12.dp))
                    Text(
                        state.message ?: "جاري المعالجة...",
                        fontSize = 13.sp,
                        modifier = Modifier.weight(1f)
                    )
                }
                Spacer(Modifier.height(8.dp))
                LinearProgressIndicator(
                    progress = { (state.progress ?: 0.0).toFloat() },
                    trackColor = AppColors.LightGray,
                    color = BackupUi.backupColor,
                    modifier = Modifier.fillMaxWidth()
                )
            }
        }
    }

    // حوار تأكيد الاستعادة — نفس نصوص Dart
    restoreTarget?.let { backup ->
        AlertDialog(
            onDismissRequest = { restoreTarget = null },
            title = { Text("تأكيد الاستعادة") },
            text = {
                Text(
                    "سيتم استبدال بيانات الجداول الموجودة في النسخة، وليس دمجها. أنشئ نسخة حديثة أولاً.\n\n" +
                        "بعد الاستيراد تُشغّل المعالجة الحالية لما بعد الاستعادة؛ فشل هذه المعالجة لا يعني التراجع عن البيانات المستوردة.\n\n" +
                        "الملف: ${backup.fileName}\n" +
                        "التاريخ: ${formatDateTime(backup.createdTime)}\n" +
                        "الحجم: ${viewModel.formatSize(backup.sizeBytes)}"
                )
            },
            dismissButton = {
                TextButton(onClick = { restoreTarget = null }) { Text("إلغاء") }
            },
            confirmButton = {
                Button(
                    enabled = !busy,
                    onClick = {
                        restoreTarget = null
                        viewModel.restoreFromLocalBackup(backup.filePath)
                    },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = AppColors.WarningActionColor,
                        contentColor = Color.White
                    )
                ) { Text("استعادة") }
            }
        )
    }

    // حوار تأكيد الحذف — نفس نصوص Dart
    deleteTarget?.let { backup ->
        AlertDialog(
            onDismissRequest = { deleteTarget = null },
            title = { Text("حذف نسخة احتياطية") },
            text = {
                Text(
                    "هل أنت متأكد من حذف:\n${backup.fileName}؟\n\n" +
                        "لا يمكن التراجع عن هذا الإجراء."
                )
            },
            dismissButton = {
                TextButton(onClick = { deleteTarget = null }) { Text("إلغاء") }
            },
            confirmButton = {
                Button(
                    enabled = !busy,
                    onClick = {
                        deleteTarget = null
                        viewModel.deleteLocalBackup(backup.filePath)
                    },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = AppColors.DangerActionColor,
                        contentColor = Color.White
                    )
                ) { Text("حذف") }
            }
        )
    }
}

/** بطاقة معلومات التخزين — نظير _buildStorageInfoCard. */
@Composable
private fun StorageInfoCard(state: BackupState, viewModel: BackupViewModel) {
    MarinaCard(variant = MarinaCardVariant.Section) {
        Column(Modifier.padding(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(
                    Icons.Filled.SdStorage,
                    contentDescription = null,
                    tint = if (state.hasStoragePermission) AppColors.SuccessColor else AppColors.DangerColor,
                    modifier = Modifier.size(BackupUi.iconSizeMD.dp)
                )
                Spacer(Modifier.width(BackupUi.spacingSM.dp))
                Text("تخزين الجهاز", style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.Bold)
                Spacer(Modifier.weight(1f))
                if (!state.hasStoragePermission) {
                    TextButton(onClick = { viewModel.checkStoragePermissions() }) {
                        Icon(
                            Icons.Filled.LockOpen,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp)
                        )
                        Spacer(Modifier.width(4.dp))
                        Text("منح الأذونات", color = AppColors.DangerColor)
                    }
                }
            }
            Spacer(Modifier.height(BackupUi.spacingMD.dp))
            InfoRow("المسار", state.backupFolderPath ?: "جاري التحميل...", Icons.Filled.Folder)
            InfoRow("عدد النسخ", "${state.backupsCount} نسخة", Icons.Filled.Layers)
            InfoRow(
                "المساحة المستخدمة",
                "${state.totalSizeMb} ميجابايت",
                Icons.Filled.DataUsage
            )
        }
    }
}

/** أزرار الإجراءات السريعة — نظير _buildQuickActionsRow. */
@Composable
private fun QuickActionsRow(
    state: BackupState,
    viewModel: BackupViewModel,
    importLauncher: androidx.activity.compose.ManagedActivityResultLauncher<Array<String>, android.net.Uri?>
) {
    val busy = state.isWorking || state.isExportingExcel
    Column {
        Row {
            ElevatedButton(
                onClick = { viewModel.createLocalBackup() },
                enabled = !busy,
                modifier = Modifier.weight(1f),
                colors = ButtonDefaults.elevatedButtonColors(
                    containerColor = AppColors.SuccessActionColor,
                    contentColor = Color.White
                )
            ) {
                if (state.isWorking) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(16.dp),
                        strokeWidth = 2.dp,
                        color = Color.White
                    )
                } else {
                    Icon(Icons.Filled.Backup, contentDescription = null)
                }
                Spacer(Modifier.width(8.dp))
                Text("نسخ الآن")
            }
            Spacer(Modifier.width(BackupUi.spacingMD.dp))
            OutlinedButton(
                onClick = { importLauncher.launch(arrayOf("*/*")) },
                enabled = !busy,
                modifier = Modifier.weight(1f)
            ) {
                Icon(Icons.Filled.FileDownload, contentDescription = null)
                Spacer(Modifier.width(8.dp))
                Text("استيراد نسخة")
            }
        }
        Spacer(Modifier.height(BackupUi.spacingMD.dp))
        OutlinedButton(
            onClick = { viewModel.exportDatabaseToExcel() },
            enabled = !busy,
            modifier = Modifier.fillMaxWidth()
        ) {
            if (state.isExportingExcel) {
                CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
            } else {
                Icon(Icons.Filled.GridOn, contentDescription = null)
            }
            Spacer(Modifier.width(8.dp))
            Text(if (state.isExportingExcel) "جاري التصدير..." else "تصدير قاعدة البيانات إلى Excel")
        }
    }
}

/** بطاقة آخر نسخة محلية — نظير _buildLastBackupCard. */
@Composable
private fun LastBackupCard(lastBackupTime: Long, viewModel: BackupViewModel) {
    MarinaCard(variant = MarinaCardVariant.List) {
        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(
                Icons.Filled.History,
                contentDescription = null,
                tint = AppColors.PrimaryColor,
                modifier = Modifier.size(BackupUi.iconSizeMD.dp)
            )
            Spacer(Modifier.width(BackupUi.spacingSM.dp))
            Column {
                Text("آخر نسخة محلية", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodyMedium)
                Spacer(Modifier.height(2.dp))
                Text(
                    "${viewModel.relativeTime(lastBackupTime)} - ${formatDateTime(lastBackupTime)}",
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.TextSecondary
                )
            }
        }
    }
}

/** حالة فارغة — نظير _buildEmptyState. */
@Composable
private fun EmptyBackupsCard() {
    MarinaCard(variant = MarinaCardVariant.Section) {
        Column(
            Modifier
                .fillMaxWidth()
                .padding(32.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            Icon(
                Icons.Outlined.Backup,
                contentDescription = null,
                tint = AppColors.TextSecondary,
                modifier = Modifier.size(48.dp)
            )
            Spacer(Modifier.height(BackupUi.spacingMD.dp))
            Text(
                "لا توجد نسخ احتياطية محلية",
                style = MaterialTheme.typography.bodyLarge,
                fontWeight = FontWeight.Bold,
                color = AppColors.TextPrimary
            )
            Spacer(Modifier.height(BackupUi.spacingSM.dp))
            Text(
                "اضغط \"نسخ الآن\" لإنشاء أول نسخة احتياطية",
                fontSize = 13.sp,
                color = AppColors.TextSecondary,
                textAlign = TextAlign.Center
            )
        }
    }
}

/** عنصر نسخة في القائمة — نظير _buildBackupItem. */
@Composable
private fun BackupItem(
    backup: LocalBackupFile,
    enabled: Boolean,
    onRestore: () -> Unit,
    onShare: () -> Unit,
    onExport: () -> Unit,
    onDelete: () -> Unit
) {
    var menuOpen by remember { mutableStateOf(false) }
    val formatLabel = if (backup.format == BackupFormat.SQLITE) "SQLite" else "JSON"

    MarinaCard(
        modifier = Modifier
            .fillMaxWidth()
            .padding(bottom = BackupUi.spacingSM.dp),
        variant = MarinaCardVariant.List
    ) {
        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
            // leading — أيقونة الملف على خلفية خضراء شفافة
            Box(
                Modifier
                    .background(AppColors.SuccessColor.copy(alpha = 0.10f), RoundedCornerShape(8.dp))
                    .padding(BackupUi.spacingSM.dp)
            ) {
                Icon(Icons.Filled.FilePresent, contentDescription = null, tint = AppColors.SuccessColor)
            }
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        backup.metadata?.deviceInfo ?: "نسخة محلية",
                        fontWeight = FontWeight.Bold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false)
                    )
                    Spacer(Modifier.width(8.dp))
                    MarinaStatusChip(text = formatLabel, tone = MarinaTone.Primary)
                }
                Spacer(Modifier.height(4.dp))
                Text(formatDateTime(backup.createdTime), style = MaterialTheme.typography.bodySmall)
                Row {
                    Text(formatSize(backup.sizeBytes), fontSize = 11.sp)
                    backup.metadata?.let { meta ->
                        Spacer(Modifier.width(8.dp))
                        Text("${meta.totalRecords} سجل", fontSize = 11.sp)
                        Spacer(Modifier.width(8.dp))
                        Text(
                            "v${meta.databaseVersion}",
                            fontSize = 11.sp,
                            color = AppColors.TextSecondary
                        )
                    }
                }
            }
            // قائمة منبثقة (استعادة/مشاركة/حذف) — نظير PopupMenuButton
            Box {
                IconButton(onClick = { menuOpen = true }, enabled = enabled) {
                    Icon(Icons.Filled.MoreVert, contentDescription = "خيارات")
                }
                androidx.compose.material3.DropdownMenu(
                    expanded = menuOpen && enabled,
                    onDismissRequest = { menuOpen = false }
                ) {
                    androidx.compose.material3.DropdownMenuItem(
                        text = { Text("استعادة") },
                        enabled = enabled && backup.format != BackupFormat.SQLITE,
                        leadingIcon = { Icon(Icons.Filled.Restore, null, modifier = Modifier.size(20.dp)) },
                        onClick = { menuOpen = false; onRestore() }
                    )
                    androidx.compose.material3.DropdownMenuItem(
                        text = { Text("مشاركة") },
                        leadingIcon = { Icon(Icons.Filled.Share, null, modifier = Modifier.size(20.dp)) },
                        onClick = { menuOpen = false; onShare() }
                    )
                    androidx.compose.material3.DropdownMenuItem(
                        text = { Text("حفظ خارج الجهاز") },
                        leadingIcon = { Icon(Icons.Filled.FileDownload, null, modifier = Modifier.size(20.dp)) },
                        onClick = { menuOpen = false; onExport() }
                    )
                    androidx.compose.material3.DropdownMenuItem(
                        text = { Text("حذف", color = AppColors.DangerColor) },
                        leadingIcon = {
                            Icon(
                                Icons.Filled.Delete,
                                null,
                                modifier = Modifier.size(20.dp),
                                tint = AppColors.DangerColor
                            )
                        },
                        onClick = { menuOpen = false; onDelete() }
                    )
                }
            }
        }
    }
}

/** formatDateTime — نظير DateTimeFormatter.formatDateTime في Dart. */
internal fun formatDateTime(millis: Long): String =
    SimpleDateFormat("yyyy-MM-dd HH:mm", Locale.getDefault()).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }.format(Date(millis))

private fun formatSize(bytes: Long): String =
    com.marina.marina.data.backup.FileSizeFormatter.formatBytes(bytes)
