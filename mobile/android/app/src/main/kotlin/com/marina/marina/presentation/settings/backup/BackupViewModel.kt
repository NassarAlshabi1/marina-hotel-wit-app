package com.marina.marina.presentation.settings.backup

import android.net.Uri
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.data.backup.BackupFormat
import com.marina.marina.data.backup.BackupState
import com.marina.marina.data.backup.BackupStatus
import com.marina.marina.data.backup.FileSizeFormatter
import com.marina.marina.data.backup.FullDatabaseExportService
import com.marina.marina.data.backup.LocalBackupService
import com.marina.marina.data.backup.RestoreFixService
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import javax.inject.Inject

/** حدث سناك-بار بلون حاوية صريح — نظير SnackBars في Dart. */
data class BackupSnackbar(val text: String, val containerColorArgb: Long?)

/**
 * نظير BackupStatusNotifier في backup_provider.dart — ViewModel
 * شاشة النسخ الاحتياطي المحلي واستعادته بنفس العقد والرسائل.
 */
@HiltViewModel
class BackupViewModel @Inject constructor(
    private val localBackupService: LocalBackupService,
    private val restoreFixService: RestoreFixService,
    private val exportService: FullDatabaseExportService
) : ViewModel() {

    private val _state = MutableStateFlow(BackupState())
    val state: StateFlow<BackupState> = _state.asStateFlow()

    /**
     * أحداث عابرة بطابور بهوية (UiEventQueue كالبقية): حدث يصل أثناء
     * غياب المجمّع (تدوير/مغادرة مؤقتة) يبقى منتظرًا ولا يضيع كما في
     * SharedFlow بلا replay، والاستهلاك بالهوية لا يمسح حدثًا أحدث.
     */
    private val _snackbars = MutableStateFlow(UiEventQueue<BackupSnackbar>())
    val snackbars: StateFlow<UiEventQueue<BackupSnackbar>> = _snackbars

    private fun enqueueSnackbar(event: BackupSnackbar) {
        _snackbars.update { it.enqueue(event) }
    }

    /** استهلاك بالهوية عند بدء المعالجة؛ لا يمسح حدثًا أحدث. */
    fun consumeSnackbar(id: Long): Boolean {
        var consumed = false
        _snackbars.update { current ->
            if (current.pending.any { it.id == id }) {
                consumed = true
                current.consume(id)
            } else {
                consumed = false
                current
            }
        }
        return consumed
    }

    init {
        // نظير _initialize: أذونات + قائمة النسخ + آخر نسخة + حجم القاعدة
        checkStoragePermissions()
        viewModelScope.launch {
            _state.update {
                it.copy(
                    lastLocalBackupTime = localBackupService.getLastLocalBackupTime(),
                    databaseSizeBytes = localBackupService.estimateDatabaseSize()
                )
            }
        }
    }

    /** نظير checkStoragePermissions. */
    fun checkStoragePermissions() {
        viewModelScope.launch {
            _state.update {
                it.copy(
                    status = BackupStatus.CHECKING_PERMISSIONS,
                    message = "التحقق من أذونات التخزين..."
                )
            }
            try {
                val hasPermission = localBackupService.checkPermissions()
                if (hasPermission) {
                    val folderInfo = localBackupService.getBackupFolderInfo()
                    val localBackups = localBackupService.listLocalBackups()
                    _state.update {
                        it.copy(
                            status = BackupStatus.SUCCESS,
                            message = "تم الحصول على أذونات التخزين",
                            hasStoragePermission = hasPermission,
                            backupFolderPath = folderInfo.path,
                            backupsCount = folderInfo.backupsCount,
                            totalSizeMb = folderInfo.totalSizeMb,
                            localBackups = localBackups
                        )
                    }
                } else {
                    _state.update {
                        it.copy(
                            status = BackupStatus.ERROR,
                            message = "لا توجد أذونات للوصول للتخزين المحلي",
                            hasStoragePermission = false
                        )
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        status = BackupStatus.ERROR,
                        message = "خطأ في التحقق من الأذونات: $e",
                        hasStoragePermission = false
                    )
                }
            }
        }
    }

    /** نظير createLocalBackup + سناك-بار النتيجة. */
    fun createLocalBackup() {
        viewModelScope.launch {
            if (!_state.value.hasStoragePermission) {
                _state.update {
                    it.copy(
                        status = BackupStatus.ERROR,
                        message = "لا توجد أذونات للوصول للتخزين المحلي"
                    )
                }
                enqueueSnackbar(
                    BackupSnackbar("لا توجد أذونات للوصول للتخزين المحلي", GREEN)
                )
                return@launch
            }
            _state.update {
                it.copy(
                    status = BackupStatus.UPLOADING,
                    message = "إنشاء نسخة احتياطية محلية...",
                    progress = 0.0
                )
            }
            try {
                val backupPath = localBackupService.createLocalBackup(BackupFormat.JSON)
                _state.update { it.copy(message = "تحديث قائمة النسخ...", progress = 0.8) }
                refreshList()

                _state.update {
                    it.copy(
                        status = BackupStatus.SUCCESS,
                        message = "تم إنشاء النسخة الاحتياطية المحلية بنجاح في: $backupPath",
                        progress = 1.0
                    )
                }
                enqueueSnackbar(BackupSnackbar("تم إنشاء النسخة", GREEN))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        status = BackupStatus.ERROR,
                        message = "خطأ في إنشاء النسخة الاحتياطية المحلية: $e"
                    )
                }
                enqueueSnackbar(BackupSnackbar("حدث خطأ", RED))
            }
        }
    }

    /** نظير restoreFromLocalBackup + الإصلاح التلقائي بعدها. */
    fun restoreFromLocalBackup(filePath: String) {
        viewModelScope.launch {
            _state.update {
                it.copy(
                    status = BackupStatus.RESTORING,
                    message = "استعادة النسخة الاحتياطية المحلية...",
                    progress = 0.0
                )
            }
            try {
                val outcome = localBackupService.restoreFromLocalBackup(filePath)

                // تشغيل الإصلاح التلقائي — نظير RestoreFixService.runAutoFixAfterRestore
                _state.update {
                    it.copy(
                        status = BackupStatus.RESTORING,
                        message = "تشغيل عملية الإصلاح التلقائي...",
                        progress = 0.5
                    )
                }
                restoreFixService.runAutoFixAfterRestore().requireSuccess()

                // بند 11: جزئية أو بصمة غير متحققة تُعلن صراحة —
                // لا «نجاح كامل» لنسخة ناقصة المفاتيح/البصمة.
                val declaration = buildString {
                    if (outcome.isPartial) {
                        append(
                            "استعادة جزئية: مفاتيح غائبة لم تُمس جداولها " +
                                "(${outcome.missingKeys.joinToString("، ")}). "
                        )
                    }
                    if (!outcome.hashVerified) {
                        append("بصمة البيانات غير متحققة (نسخة قديمة الصيغة أو بلا بصمة). ")
                    }
                }
                _state.update {
                    it.copy(
                        status = BackupStatus.SUCCESS,
                        message = declaration +
                            "تمت الاستعادة؛ المزامنة التلقائية موقوفة. راجع البيانات قبل إعادة تفعيلها من الإعدادات.",
                        progress = 1.0
                    )
                }
                enqueueSnackbar(
                    BackupSnackbar(
                        if (declaration.isEmpty()) {
                            "تمت الاستعادة بنجاح - سيتم تحديث البيانات"
                        } else {
                            "تمت الاستعادة مع تنبيه: $declaration"
                        },
                        GREEN
                    )
                )
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        status = BackupStatus.ERROR,
                        message = "خطأ في استعادة البيانات: $e"
                    )
                }
                enqueueSnackbar(BackupSnackbar("فشلت الاستعادة", RED))
            }
        }
    }

    /** نظير shareLocalBackup. */
    fun shareLocalBackup(filePath: String) {
        viewModelScope.launch {
            try {
                localBackupService.shareBackup(filePath)
                _state.update {
                    it.copy(
                        status = BackupStatus.SUCCESS,
                        message = "تم مشاركة النسخة الاحتياطية"
                    )
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        status = BackupStatus.ERROR,
                        message = "خطأ في مشاركة النسخة الاحتياطية: $e"
                    )
                }
                enqueueSnackbar(BackupSnackbar("حدث خطأ", RED))
            }
        }
    }

    /** نظير importBackupFromFile — من منتقي ملفات النظام. */
    fun importBackupFromFile(uri: Uri) {
        viewModelScope.launch {
            _state.update {
                it.copy(
                    status = BackupStatus.IMPORTING_FILE,
                    message = "استيراد ملف النسخة الاحتياطية...",
                    progress = 0.0
                )
            }
            try {
                val importedPath = localBackupService.importBackupFromFile(uri)
                _state.update { it.copy(message = "تحديث قائمة النسخ...", progress = 0.8) }
                refreshList()
                _state.update {
                    it.copy(
                        status = BackupStatus.SUCCESS,
                        message = "تم استيراد النسخة الاحتياطية من: $importedPath",
                        progress = 1.0
                    )
                }
                enqueueSnackbar(BackupSnackbar("تم الاستيراد", GREEN))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        status = BackupStatus.ERROR,
                        message = "خطأ في استيراد النسخة: $e"
                    )
                }
                enqueueSnackbar(BackupSnackbar("حدث خطأ", RED))
            }
        }
    }

    /** حفظ نسخة خارج الجهاز عبر SAF باختيار المستخدم (بند 11). */
    fun exportBackupToUri(uri: Uri, filePath: String) {
        viewModelScope.launch {
            try {
                localBackupService.copyBackupToUri(filePath, uri)
                _state.update {
                    it.copy(
                        status = BackupStatus.SUCCESS,
                        message = "تم حفظ النسخة في الوجهة المختارة"
                    )
                }
                enqueueSnackbar(BackupSnackbar("تم الحفظ خارج الجهاز", GREEN))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                _state.update {
                    it.copy(
                        status = BackupStatus.ERROR,
                        message = "خطأ في حفظ النسخة خارج الجهاز: $e"
                    )
                }
                enqueueSnackbar(BackupSnackbar("حدث خطأ", RED))
            }
        }
    }

    /** نظير _deleteBackup في التبويب — برسالة برتقالية ثابتة. */
    fun deleteLocalBackup(filePath: String) {
        viewModelScope.launch {
            localBackupService.deleteLocalBackup(filePath)
            refreshList()
            enqueueSnackbar(BackupSnackbar("تم حذف النسخة الاحتياطية", ORANGE))
        }
    }

    /**
     * نظير _exportDatabaseToExcel — تصدير كامل ثم مشاركة برسالة
     * «تم إنشاء الملف: … — اختر مكان المشاركة».
     */
    fun exportDatabaseToExcel() {
        viewModelScope.launch {
            _state.update { it.copy(isExportingExcel = true) }
            try {
                val file = exportService.exportFullDatabase()
                enqueueSnackbar(
                    BackupSnackbar(
                        "تم إنشاء الملف: ${file.name} — اختر مكان المشاركة",
                        GREEN
                    )
                )
                exportService.shareFile(file, subject = "قاعدة بيانات فندق مارينا")
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                enqueueSnackbar(BackupSnackbar("فشل التصدير: $e", RED))
            } finally {
                _state.update { it.copy(isExportingExcel = false) }
            }
        }
    }

    private suspend fun refreshList() {
        val localBackups = localBackupService.listLocalBackups()
        val folderInfo = localBackupService.getBackupFolderInfo()
        val lastTime = localBackupService.getLastLocalBackupTime()
        _state.update {
            it.copy(
                localBackups = localBackups,
                backupFolderPath = folderInfo.path,
                backupsCount = folderInfo.backupsCount,
                totalSizeMb = folderInfo.totalSizeMb,
                lastLocalBackupTime = lastTime
            )
        }
    }

    /** تنسيق وقت نسبي للبطاقة الأخيرة — نفس نصوص Dart. */
    fun relativeTime(lastBackupTime: Long): String {
        val diff = System.currentTimeMillis() - lastBackupTime
        val minutes = diff / 60000
        val hours = diff / 3600000
        val days = diff / 86400000
        return when {
            minutes < 1 -> "الآن"
            minutes < 60 -> "منذ $minutes دقيقة"
            hours < 24 -> "منذ $hours ساعة"
            else -> "منذ $days يوم"
        }
    }

    fun formatSize(bytes: Long): String = FileSizeFormatter.formatBytes(bytes)

    companion object {
        // Marina semantic tones: white snackbar text stays >=4.5:1
        // (success 5.00, danger 5.82, warning 6.05; old Flutter tones
        // were 2.78 / 3.68 / 2.16).
        const val GREEN = 0xFF2E7D5BL
        const val RED = 0xFFAF3E49L
        const val ORANGE = 0xFF875918L
    }
}
