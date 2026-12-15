package com.marina.marina.data.backup

import android.content.Context
import android.net.Uri
import android.os.Environment
import androidx.room.withTransaction
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.local.AppDatabase
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream
import javax.inject.Inject
import javax.inject.Singleton

/**
 * خدمة النسخ الاحتياطي المحلي — نقل LocalBackupService من فرع Flutter
 * (mobile/lib/services/local_backup_service.dart) بنفس السلوك:
 *
 *  • مجلد النسخ: Documents/MarinaHotelBackups مع تراجع لمجلد التطبيق
 *    الخاص عند تعذّر الكتابة (نفس تراجع Dart).
 *  • نسخة JSON مضغوطة gz بنفس مغلف buildBackupDataMap (نفس المفاتيح
 *    الحرفية: metadata / rooms / bookings / ... / sync_state) — فتُقرأ
 *    نسخ Flutter على Kotlin والعكس.
 *  • نسخة SQLite خام (.db) بنسخ ملف قاعدة البيانات بعد wal_checkpoint —
 *    نظير SqliteBackupRestore.backupDatabase.
 *  • استعادة JSON: مسح الجداول ثم إدراج الصفوف داخل معاملة واحدة.
 *  • استعادة SQLite الخام موقوفة: لا يجوز استبدال ملف قاعدة مفتوحة.
 *    يلزم مسار استعادة آمن مستقل قبل إعادة تفعيلها.
 *  • سنة آخر نسخة في prefs بنفس مفتاح Dart (last_local_backup_timestamp).
 */
@Singleton
class LocalBackupService @Inject constructor(
    @ApplicationContext private val context: Context,
    private val db: AppDatabase,
    private val settings: BackupSettingsStore,
    private val syncPreferences: com.marina.marina.data.remote.SyncPreferences,
    private val syncRunner: com.marina.marina.data.sync.SyncOperationRunner
) {
    companion object {
        const val BACKUP_FOLDER_NAME = "MarinaHotelBackups"
        const val BACKUP_FILE_PREFIX = "marina_hotel_backup_"
        const val BACKUP_FILE_PREFIX_IMPORTED = "imported_backup_"
        const val PREFS_LAST_LOCAL_BACKUP_KEY = "last_local_backup_timestamp"
        const val PREFS_LOCAL_BACKUP_PATH_KEY = "local_backup_path"
        const val PREFS_BACKUP_FORMAT_KEY = "local_backup_format"

        /** مفاتيح مغلف النسخة JSON — نفس ترتيب Dart buildBackupDataMap. */
        val BACKUP_TABLE_KEYS = listOf(
            "rooms", "bookings", "booking_notes", "booking_nights",
            "hotel_day_ledger", "shift_notes", "employees", "expenses",
            "cash_transactions", "payments", "debts", "salary_cycles",
            "salary_payments", "price_adjustments", "booking_price_adjustments",
            "audit_logs", "payment_voids", "guest_infos", "salary_withdrawals",
            "salary_carry_over_logs", "inventory_items", "inventory_transactions"
        )

        /** الجداول الداخلية المستبعدة من قائمة جداول المستخدم. */
        private val INTERNAL_TABLES = setOf(
            "android_metadata", "room_master_table", "outbox",
            "sync_remote_meta", "sync_state", "sync_log", "sync_queue",
            "sync_conflicts", "ancestor_cache", "app_sessions", "sync_quarantine",
            "integrity_violations", "auto_fix_runs", "restore_fix_log"
        )
    }

    private val gson = Gson()

    // ─── مجلد النسخ والأذونات ────────────────────────────────────

    /** نظير checkPermissions: إمكانية الكتابة في مجلد النسخ. */
    suspend fun checkPermissions(): Boolean = withContext(Dispatchers.IO) {
        try {
            val dir = resolveBackupDirectory()
            if (!dir.exists()) dir.mkdirs()
            val probe = File(dir, ".perm_probe")
            probe.writeText("ok")
            probe.delete()
            true
        } catch (e: Exception) {
            // نظير Dart: التراجع إلى مجلد التطبيق الخاص يجعل الأذونات متاحة دائماً
            try {
                val fallback = appPrivateBackupDirectory()
                if (!fallback.exists()) fallback.mkdirs()
                true
            } catch (e2: Exception) {
                false
            }
        }
    }

    private fun appPrivateBackupDirectory(): File {
        val external = context.getExternalFilesDir(null)
        val base = external ?: context.filesDir
        return File(base, BACKUP_FOLDER_NAME)
    }

    /**
     * نظير getBackupDirectory في Dart: المسار العام
     * /storage/emulated/0/Documents/MarinaHotelBackups أولاً، وإن تعذّرت
     * الكتابة فمجلد التطبيق الخاص.
     */
    fun resolveBackupDirectory(): File {
        val publicDocs = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_DOCUMENTS
        )
        if (publicDocs != null) {
            val dir = File(publicDocs, BACKUP_FOLDER_NAME)
            return dir
        }
        return appPrivateBackupDirectory()
    }

    suspend fun getBackupDirectory(): File = withContext(Dispatchers.IO) {
        val dir = resolveBackupDirectory()
        try {
            if (!dir.exists()) dir.mkdirs()
            val probe = File(dir, ".perm_probe")
            probe.writeText("ok")
            probe.delete()
            dir
        } catch (e: Exception) {
            val fallback = appPrivateBackupDirectory()
            if (!fallback.exists()) fallback.mkdirs()
            fallback
        }
    }

    /** نظير getBackupFolderInfo: المسار + عدد النسخ + الحجم بالميجابايت. */
    suspend fun getBackupFolderInfo(): BackupFolderInfo = withContext(Dispatchers.IO) {
        val dir = getBackupDirectory()
        val files = listBackupFiles(dir)
        val totalBytes = files.sumOf { it.sizeBytes }
        BackupFolderInfo(
            path = dir.absolutePath,
            backupsCount = files.size,
            totalSizeMb = String.format(Locale.US, "%.1f", totalBytes / (1024.0 * 1024.0))
        )
    }

    // ─── إنشاء النسخ ─────────────────────────────────────────────

    /**
     * نظير createLocalBackup — الافتراضي sqlite (نسخة خام كاملة)،
     * و json نسخة مضغوطة بنفس مغلف Dart. يعيد مسار الملف الناتج.
     */
    suspend fun createLocalBackup(format: BackupFormat = BackupFormat.SQLITE): String =
        withContext(Dispatchers.IO) {
            val backupDir = getBackupDirectory()
            val now = System.currentTimeMillis()
            val dayIso = SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date(now))
            val baseName = "$BACKUP_FILE_PREFIX${dayIso}_$now"
            val deviceLabel = "Android Local"

            val path = when (format) {
                BackupFormat.JSON -> {
                    val envelope = db.withTransaction {
                        buildJsonBackupEnvelope(deviceLabel, now)
                    }
                    val jsonBytes = gson.toJson(envelope).toByteArray(Charsets.UTF_8)
                    val file = File(backupDir, "$baseName.json.gz")
                    GZIPOutputStream(FileOutputStream(file)).use { out ->
                        out.write(jsonBytes)
                    }
                    file.absolutePath
                }
                BackupFormat.SQLITE -> {
                    val file = File(backupDir, "$baseName.db")
                    copySqliteDatabase(file)
                    // نظير Dart: ملف ميتاداتا جانبي للنسخة الخام.
                    val counts = collectRecordCounts()
                    val total = counts.values.sum()
                    val metadata = mapOf(
                        "app_version" to "1.2.0+3",
                        "database_version" to db.openHelper.writableDatabase.version,
                        "backup_timestamp" to isoTimestamp(now),
                        "total_records" to total,
                        "device_info" to deviceLabel
                    )
                    File(backupDir, "$baseName.metadata.json")
                        .writeText(gson.toJson(metadata))
                    file.absolutePath
                }
            }

            settings.setLastBackup(now, path)
            path
        }

    // ─── قائمة النسخ ─────────────────────────────────────────────

    /** نظير listLocalBackups: امسح المجلد واستخرج الميتاداتا. */
    suspend fun listLocalBackups(): List<LocalBackupFile> = withContext(Dispatchers.IO) {
        val dir = getBackupDirectory()
        listBackupFiles(dir)
    }

    private fun listBackupFiles(dir: File): List<LocalBackupFile> {
        if (!dir.exists()) return emptyList()
        val result = mutableListOf<LocalBackupFile>()
        val children = dir.listFiles() ?: return emptyList()
        for (f in children) {
            if (!f.isFile) continue
            val name = f.name
            val isSqlite = name.endsWith(".sqlite") || name.endsWith(".db")
            val isJson = name.endsWith(".json.gz") || name.endsWith(".json")
            if (!isSqlite && !isJson) continue
            if (name.endsWith(".metadata.json")) continue
            val format = if (isSqlite) BackupFormat.SQLITE else BackupFormat.JSON
            val metadata = readMetadata(f, format)
            result.add(
                LocalBackupFile(
                    fileName = name,
                    filePath = f.absolutePath,
                    sizeBytes = f.length(),
                    createdTime = f.lastModified(),
                    format = format,
                    metadata = metadata
                )
            )
        }
        return result.sortedByDescending { it.createdTime }
    }

    private fun readMetadata(file: File, format: BackupFormat): BackupMetadata? {
        return try {
            when (format) {
                BackupFormat.JSON -> {
                    val json = if (file.name.endsWith(".gz")) {
                        GZIPInputStream(FileInputStream(file)).use { inp ->
                            inp.readBytes().toString(Charsets.UTF_8)
                        }
                    } else {
                        file.readText(Charsets.UTF_8)
                    }
                    val map = gson.fromJson<Map<String, Any>>(
                        json,
                        object : TypeToken<Map<String, Any>>() {}.type
                    )
                    gson.fromJson(gson.toJson(map["metadata"]), BackupMetadata::class.java)
                }
                BackupFormat.SQLITE -> {
                    val sidecar = File(file.parentFile, removeExt(file.name) + ".metadata.json")
                    if (sidecar.exists()) {
                        gson.fromJson(sidecar.readText(), BackupMetadata::class.java)
                    } else null
                }
            }
        } catch (e: Exception) {
            null
        }
    }

    private fun removeExt(name: String): String =
        name.substringBeforeLast('.', name)

    // ─── مغلف JSON ───────────────────────────────────────────────

    /**
     * بناء مغلف النسخة بنفس مفاتيح Dart buildBackupDataMap — كل جدول
     * يُفرَّغ كقائمة صفوف (أسماء أعمدة SQLite → قيم).
     */
    private fun buildJsonBackupEnvelope(deviceLabel: String, now: Long): Map<String, Any> {
        val sq = db.openHelper.writableDatabase
        val envelope = linkedMapOf<String, Any>()
        val counts = mutableMapOf<String, Int>()

        for (key in BACKUP_TABLE_KEYS) {
            val rows = dumpTable(key)
            counts[key] = rows.size
            envelope[key] = rows
        }
        // القائمة السوداء — جدولها المحلي في Kotlin (blacklist_entries)
        val blacklistRows = dumpTable("blacklist_entries")
        counts["blacklist"] = blacklistRows.size
        envelope["blacklist"] = blacklistRows
        // حالة المزامنة (صف واحد)
        envelope["sync_state"] = dumpTable("sync_state")

        val total = counts.values.sum()
        val tablesJson = gson.toJson(envelope)
        val digest = java.security.MessageDigest.getInstance("SHA-256")
            .digest(tablesJson.toByteArray(Charsets.UTF_8))
            .joinToString("") { String.format(java.util.Locale.ROOT, "%02x", it) }

        val metadata = linkedMapOf<String, Any>(
            "app_version" to "1.2.0+3",
            "database_version" to sq.version,
            "backup_timestamp" to isoTimestamp(now),
            "total_records" to total,
            "device_info" to deviceLabel,
            "data_hash" to digest
        )
        val result = linkedMapOf<String, Any>()
        result["metadata"] = metadata
        for (e in envelope) result[e.key] = e.value
        return result
    }

    /** قراءة جدول محلي كقائمة صفوف خام (نفس شكل صفوف Dart toJson). */
    fun dumpTable(table: String): List<Map<String, Any?>> {
        val sq = db.openHelper.writableDatabase
        val rows = mutableListOf<Map<String, Any?>>()
        val safe = table.replace("\"", "\"\"")
        sq.query("SELECT * FROM \"$safe\"").use { cursor ->
            while (cursor.moveToNext()) {
                val row = linkedMapOf<String, Any?>()
                for (i in 0 until cursor.columnCount) {
                    row[cursor.getColumnName(i)] = when (cursor.getType(i)) {
                        android.database.Cursor.FIELD_TYPE_NULL -> null
                        android.database.Cursor.FIELD_TYPE_INTEGER -> cursor.getLong(i)
                        android.database.Cursor.FIELD_TYPE_FLOAT -> cursor.getDouble(i)
                        android.database.Cursor.FIELD_TYPE_BLOB -> cursor.getBlob(i)
                        else -> cursor.getString(i)
                    }
                }
                rows.add(row)
            }
        }
        return rows
    }

    /** نسخ ملف قاعدة البيانات الخام — نظير SqliteBackupRestore.backupDatabase. */
    private fun copySqliteDatabase(dest: File) {
        val sq = db.openHelper.writableDatabase
        sq.query("PRAGMA wal_checkpoint(TRUNCATE)").use { it.moveToFirst() }
        val dbPath = sq.path ?: error("Database path is unavailable")
        val src = File(dbPath)
        FileInputStream(src).use { inp -> FileOutputStream(dest).use { out -> inp.copyTo(out) } }
    }

    private fun isoTimestamp(millis: Long): String =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS", Locale.US).format(Date(millis))

    // ─── الاستعادة ───────────────────────────────────────────────

    /**
     * نظير restoreFromLocalBackup — يتفرع حسب امتداد الملف:
     * .sqlite/.db مرفوضة قبل لمس البيانات؛ .json/.gz استعادة بيانات.
     */
    suspend fun restoreFromLocalBackup(filePath: String) = withContext(Dispatchers.IO) {
        val name = filePath.substringAfterLast('/')
        if (name.endsWith(".sqlite") || name.endsWith(".db")) {
            error("استعادة SQLite موقوفة مؤقتًا لحماية البيانات؛ يلزم مسار استعادة آمن لقاعدة مغلقة")
        } else {
            syncRunner.withExclusiveLocalRestore { restoreFromJsonBackup(filePath) }
        }
    }

    /** استعادة بيانات JSON: مسح ثم إدراج داخل معاملة واحدة. */
    private suspend fun restoreFromJsonBackup(filePath: String) {
        val json = if (filePath.endsWith(".gz")) {
            GZIPInputStream(FileInputStream(filePath)).use { inp ->
                inp.readBytes().toString(Charsets.UTF_8)
            }
        } else {
            File(filePath).readText(Charsets.UTF_8)
        }
        val data = gson.fromJson<Map<String, Any>>(
            json, object : TypeToken<Map<String, Any>>() {}.type
        ) ?: throw Exception("ملف النسخة غير صالح")

        // Reject reports / maintenance field preimages before mutation or post-restore repair.
        require(data.keys.any { it in BACKUP_TABLE_KEYS || it == "blacklist" }) {
            "الملف ليس نسخة بيانات مدعومة؛ لا يمكن استعادة التقارير أو نسخ حقول الصيانة"
        }

        // Validate even compatibility fields we intentionally do not restore.
        // Ignoring sync_state must not make a malformed backup look successful.
        for (key in BACKUP_TABLE_KEYS + listOf("blacklist", "sync_state")) {
            if (data.containsKey(key)) requireBackupRows(key, data[key])
        }
        db.withTransaction {
            check(db.outboxDao().undeliveredCount().first() == 0) {
                "توجد تغييرات محلية لم تُرفع؛ الاستعادة موقوفة لحمايتها"
            }
            for (table in listOf("pending_sync_links", "sync_quarantine")) {
                val count = db.openHelper.writableDatabase.query("SELECT COUNT(*) FROM $table").use {
                    it.moveToFirst(); it.getLong(0)
                }
                check(count == 0L) { "توجد سجلات مؤجلة أو معزولة؛ راجعها قبل الاستعادة لحمايتها" }
            }
            // Preferences cannot join SQLite: commit a conservative reset first.
            // Rollback/crash can cause a replay, never advancement past restored data.
            syncPreferences.prepareForLocalRestore()
            for (key in BACKUP_TABLE_KEYS) {
                if (!data.containsKey(key)) continue
                clearAndInsertRows(key, requireBackupRows(key, data[key]))
            }
            // القائمة السوداء → جدولها المحلي
            if (data.containsKey("blacklist")) {
                clearAndInsertRows("blacklist_entries", requireBackupRows("blacklist", data["blacklist"]))
            }
            // Never import another device's sync checkpoints or stale retry payloads.
            for (table in listOf("sync_state", "sync_remote_meta")) {
                db.openHelper.writableDatabase.execSQL("DELETE FROM $table")
            }
            currentCoroutineContext().ensureActive()
        }
    }

    private fun requireBackupRows(table: String, value: Any?): List<*> {
        require(value is List<*>) { "بيانات الجدول $table ليست قائمة صفوف صالحة" }
        require(value.all { it is Map<*, *> && it.isNotEmpty() }) {
            "تحتوي نسخة الجدول $table على صف غير صالح؛ لم تُستكمل الاستعادة"
        }
        return value
    }

    /**
     * نسخة قديمة قد تحمل ليالي حية مكررة لنفس (booking_uuid_cache,
     * hotel_day_key): إدراجها كما هي يصطدم بالقيد الفريد الجزئي، و
     * INSERT OR REPLACE كان سيحذف إحداها صامتاً. تُدفن الزائدة حذفاً
     * ناعماً قبل الإدراج بقاعدة dedupe الحتمية نفسها (updated_at ثم
     * version ثم local_uuid، بلا id) كما في ترحيل 81→82 وD1 0019 —
     * لا فقد، والاستعادة لا تُحجب. صفوف بلا مفتاح خارج القيد كما هي.
     */
    private fun dedupeRestoredNights(rows: List<MutableMap<String, Any?>>) {
        fun number(row: Map<String, Any?>, key: String): Long =
            (row[key] as? Number)?.toLong() ?: 0L
        val live = rows.filter { row ->
            val deleted = row["deleted_at"]
            val cache = row["booking_uuid_cache"]?.toString()?.trim().orEmpty()
            val day = row["hotel_day_key"]?.toString()?.trim().orEmpty()
            (deleted == null || number(row, "deleted_at") == 0L) &&
                cache.isNotEmpty() && day.isNotEmpty()
        }
        val losers = live.groupBy {
            it["booking_uuid_cache"].toString().trim() to
                it["hotel_day_key"].toString().trim()
        }.values.filter { it.size > 1 }.flatMap { group ->
            group.sortedWith(
                compareByDescending<MutableMap<String, Any?>> { number(it, "updated_at") }
                    .thenByDescending { number(it, "version") }
                    .thenBy { it["local_uuid"]?.toString().orEmpty() }
            ).drop(1)
        }.sortedBy { it["local_uuid"]?.toString().orEmpty() }
        if (losers.isEmpty()) return
        val maxUpdated = rows.maxOfOrNull {
            val updated = number(it, "updated_at")
            if (updated > 100_000_000_000L) updated / 1000L else updated
        } ?: 0L
        val base = maxOf(System.currentTimeMillis() / 1000L, maxUpdated)
        losers.forEachIndexed { index, row ->
            val stamp = base + index + 1
            val stampIso = java.time.Instant.ofEpochSecond(stamp).toString()
            row["deleted_at"] = stamp
            row["deleted_at_iso"] = stampIso
            row["updated_at"] = stamp
            row["updated_at_iso"] = stampIso
            row["last_modified"] = stamp
            row["last_modified_epoch"] = stamp
            row["version"] = number(row, "version") + 1
        }
    }

    private suspend fun clearAndInsertRows(table: String, rows: List<*>) {
        currentCoroutineContext().ensureActive()
        val sq = db.openHelper.writableDatabase
        val safe = table.replace("\"", "\"\"")
        sq.execSQL("DELETE FROM \"$safe\"")
        @Suppress("UNCHECKED_CAST")
        val preparedRows = rows.map { (it as Map<String, Any?>).toMutableMap() }
        if (table == "booking_nights") dedupeRestoredNights(preparedRows)
        for (row in preparedRows) {
            currentCoroutineContext().ensureActive()
            if (table == "expenses") {
                val kind = row["expense_kind"]
                row["expense_kind"] = if (kind != null) {
                    require(kind is String) { "Invalid expense_kind" }
                    com.marina.marina.domain.model.ExpenseKind.requireValid(kind)
                } else com.marina.marina.domain.model.ExpenseKind.fromLegacy(
                    row["expense_type"]?.toString().orEmpty(),
                    row["is_auto_generated"] == true || (row["is_auto_generated"] as? Number)?.toInt() == 1,
                    row["description"]?.toString().orEmpty()
                )
            }
            val cols = row.keys.map { it.replace("\"", "\"\"") }
            val placeholders = cols.joinToString(",") { "?" }
            val values = Array(row.size) { idx ->
                val v = row[cols[idx].replace("\"\"", "\"")]
                when (v) {
                    is Boolean -> if (v) 1L else 0L
                    else -> v
                }
            }
            sq.execSQL(
                "INSERT OR REPLACE INTO \"$safe\" (${cols.joinToString(",") { "\"$it\"" }}) VALUES ($placeholders)",
                values
            )
        }
    }

    // ─── مشاركة / استيراد / حذف ─────────────────────────────────

    /** مشاركة نسخة عبر FileProvider — نظير shareBackup في Dart. */
    suspend fun shareBackup(filePath: String) = withContext(Dispatchers.IO) {
        val src = File(filePath)
        if (!src.exists()) throw Exception("الملف غير موجود")
        // انسخ إلى cache ليغطيه FileProvider (يغطي cache_path فقط)
        val cacheDir = File(context.cacheDir, "backups").apply { mkdirs() }
        val target = File(cacheDir, src.name)
        FileInputStream(src).use { inp -> FileOutputStream(target).use { out -> inp.copyTo(out) } }
        val uri = androidx.core.content.FileProvider.getUriForFile(
            context, context.packageName + ".fileprovider", target
        )
        val intent = android.content.Intent(android.content.Intent.ACTION_SEND).apply {
            type = "application/octet-stream"
            putExtra(android.content.Intent.EXTRA_STREAM, uri)
            addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        intent.clipData = android.content.ClipData.newRawUri("backup", uri)
        context.startActivity(
            android.content.Intent.createChooser(intent, "مشاركة النسخة الاحتياطية")
                .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
        )
    }

    /** آخر وقت نسخ محلي — من DataStore (نظير getLastLocalBackupTime). */
    suspend fun getLastLocalBackupTime(): Long? = withContext(Dispatchers.IO) {
        settings.lastBackupTimeOnce()
    }

    /** نظير importBackupFromFile: نسخ ملف خارجي إلى مجلد النسخ. */
    suspend fun importBackupFromFile(uri: Uri): String = withContext(Dispatchers.IO) {
        val dir = getBackupDirectory()
        val stamp = System.currentTimeMillis()
        val pickedName = queryDisplayName(uri)
        val hasValidExt = pickedName != null && (
            pickedName.endsWith(".json.gz") ||
                pickedName.endsWith(".json") ||
                pickedName.endsWith(".sqlite") ||
                pickedName.endsWith(".db")
            )
        val safeName = if (hasValidExt) {
            "imported_backup_" + stamp + "_" + pickedName
        } else {
            "imported_backup_" + stamp + ".json.gz"
        }
        val dest = File(dir, safeName)
        context.contentResolver.openInputStream(uri)?.use { inp ->
            FileOutputStream(dest).use { out -> inp.copyTo(out) }
        } ?: throw Exception("تعذر قراءة الملف المحدد")
        dest.absolutePath
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            context.contentResolver.query(uri, null, null, null, null)?.use { c ->
                val idx = c.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
                if (idx >= 0 && c.moveToFirst()) c.getString(idx) else null
            }
        } catch (e: Exception) {
            null
        }
    }

    /** حذف نسخة (مع ملف الميتاداتا الجانبي إن وجد). */
    suspend fun deleteLocalBackup(filePath: String) = withContext(Dispatchers.IO) {
        val f = File(filePath)
        if (f.exists()) f.delete()
        if (f.name.endsWith(".db") || f.name.endsWith(".sqlite")) {
            val sidecar = File(f.parentFile, removeExt(f.name) + ".metadata.json")
            if (sidecar.exists()) sidecar.delete()
        }
    }

    /** نظير estimateDatabaseSize في BackupDataService. */
    suspend fun estimateDatabaseSize(): Long = withContext(Dispatchers.IO) {
        try {
            val dbPath = db.openHelper.writableDatabase.path ?: return@withContext 0L
            File(dbPath).length()
        } catch (e: Exception) {
            0L
        }
    }

    /** جداول المستخدم الحالية من sqlite_master (للتصدير الشامل). */
    fun userTableNames(): List<String> {
        val names = mutableListOf<String>()
        db.openHelper.writableDatabase
            .query("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'room_%' AND name != 'android_metadata'")
            .use { c -> while (c.moveToNext()) names.add(c.getString(0)) }
        return names.filter { it !in INTERNAL_TABLES }
    }

    /** عدّ سجلات كل جدول — نظير _collectRecordCounts. */
    fun collectRecordCounts(): Map<String, Int> {
        val counts = mutableMapOf<String, Int>()
        for (name in userTableNames()) {
            val safe = name.replace("\"", "\"\"")
            db.openHelper.writableDatabase
                .query("SELECT COUNT(*) AS n FROM \"$safe\"")
                .use { c -> if (c.moveToFirst()) counts[name] = c.getInt(0) }
        }
        return counts
    }
}
