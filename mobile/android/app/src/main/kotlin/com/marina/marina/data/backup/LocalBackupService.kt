package com.marina.marina.data.backup

import android.content.Context
import android.net.Uri
import android.os.Environment
import androidx.room.withTransaction
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.local.AppDatabase
import dagger.hilt.android.qualifiers.ApplicationContext
import java.io.IOException
import kotlinx.coroutines.CancellationException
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
 *  • مجلد النسخ: مجلد التطبيق الخاص أولاً (تدقيق 2026-12-20
 *    بند 11 — نسخة خام بلا تشفير بقرار المالك لا تُكتب في مجلد
 *    عام يقرؤه كل تطبيق)؛ الخروج للعام عبر SAF باختيار المستخدم
 *    (copyBackupToUri) أو المشاركة. نسخ المجلد العام القديمة
 *    (Documents/MarinaHotelBackups) تبقى مدرجة للاستعادة فقط.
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

        /**
         * مفاتيح مغلف النسخة JSON — نفس ترتيب Dart buildBackupDataMap،
         * وapp_users/custom_list_items في الذيل: كانا خارج النسخة
         * فتضيع حسابات المستخدمين وصلاحياتهم والقوائم المخصصة عند
         * الاستعادة على جهاز جديد رغم بقية البيانات. إلحاقهما آخراً
         * يبقي ترتيب مفاتيح النسخ القديمة كما هو لبصمتها القديمة،
         * وغيابهما من نسخة قديمة يُعلن جزئية ولا يمسّ جدوليها
         * الحاليين. devices خارج النسخة عمداً بقرار المالك (لا سحب
         * devices)، والنسخة غير مشفرة بقراره أيضاً.
         */
        val BACKUP_TABLE_KEYS = listOf(
            "rooms", "bookings", "booking_notes", "booking_nights",
            "hotel_day_ledger", "shift_notes", "employees", "expenses",
            "cash_transactions", "payments", "debts", "salary_cycles",
            "salary_payments", "price_adjustments", "booking_price_adjustments",
            "audit_logs", "payment_voids", "guest_infos", "salary_withdrawals",
            "salary_carry_over_logs", "inventory_items", "inventory_transactions",
            "app_users", "custom_list_items"
        )

        /** مفاتيح نسخة كاملة: جداول البيانات + القائمة السوداء + حالة المزامنة. */
        val REQUIRED_BACKUP_KEYS = BACKUP_TABLE_KEYS + listOf("blacklist", "sync_state")

        /**
         * سقوف حجم (بند 11): ملف مضغوط/مستورد أكبر من هذا يُرفض قبل
         * القراءة، وفك الضغط متدفق بسقف ثانٍ ضد قنبلة gzip — القراءة
         * الكاملة بلا سقف كانت OOM بملف واحد خبيث/تالف.
         */
        const val MAX_BACKUP_FILE_BYTES = 128L * 1024 * 1024
        const val MAX_BACKUP_DECOMPRESSED_BYTES = 256L * 1024 * 1024

        /** صيغة data_hash القانونية القابلة للتحقق عند الاستعادة. */
        const val HASH_FORMAT_CANONICAL_V1 = "canonical-v1"

        /**
         * بصمة محتوى الجداول بصيغة قانونية ثابتة (بند 11): مفاتيح
         * مرتبة في كل مستوى وأرقام مطبّعة (5 و5.0 صورة واحدة) —
         * فتُعاد البصمة نفسها بعد تحليل JSON حيث تتحول الأعداد
         * الصحيحة إلى Double، بخلاف بصمة Gson الخام القديمة التي
         * لا تُستعاد من المحلَّل. تُحسب على مفاتيح الجداول الحاضرة
         * بترتيب REQUIRED_BACKUP_KEYS.
         */
        internal fun canonicalBackupHash(tables: Map<String, Any?>): String {
            val sb = StringBuilder()
            appendCanonical(sb, tables)
            return java.security.MessageDigest.getInstance("SHA-256")
                .digest(sb.toString().toByteArray(Charsets.UTF_8))
                .joinToString("") { String.format(Locale.ROOT, "%02x", it) }
        }

        private fun appendCanonical(sb: StringBuilder, value: Any?) {
            when (value) {
                null -> sb.append("null")
                is Boolean -> sb.append(value)
                is Number -> sb.append(canonicalNumber(value))
                is String -> sb.append(Gson().toJson(value))
                is ByteArray -> appendCanonical(sb, value.map { it.toInt() })
                is Map<*, *> -> {
                    sb.append('{')
                    // مفاتيح null تُحذف عند كتابة Gson للملف، فغيابها
                    // وحضورها بصمة واحدة وإلا اختلفت بصمة الإنشاء
                    // عن بصمة ما بعد التحليل لأي صف فيه عمود فارغ.
                    value.entries
                        .filter { it.value != null && it.value !is com.google.gson.JsonNull }
                        .sortedBy { it.key.toString() }
                        .forEachIndexed { index, entry ->
                            if (index > 0) sb.append(',')
                            sb.append(Gson().toJson(entry.key.toString())).append(':')
                            appendCanonical(sb, entry.value)
                        }
                    sb.append('}')
                }
                is Iterable<*> -> {
                    sb.append('[')
                    value.forEachIndexed { index, item ->
                        if (index > 0) sb.append(',')
                        appendCanonical(sb, item)
                    }
                    sb.append(']')
                }
                else -> sb.append(Gson().toJson(value.toString()))
            }
        }

        private fun canonicalNumber(value: Number): String {
            val asDouble = value.toDouble()
            if (!asDouble.isFinite()) return asDouble.toString()
            return if (asDouble == Math.floor(asDouble) &&
                Math.abs(asDouble) <= 9.007199254740992E15
            ) {
                asDouble.toLong().toString()
            } else {
                java.math.BigDecimal.valueOf(asDouble)
                    .stripTrailingZeros().toPlainString()
            }
        }

        /**
         * مطابقة data_hash المخزن: الصيغة القانونية أولاً، ثم
         * بصمة Gson الخام لنسخ ما قبل بند 11 بصورتَي المحلَّل
         * (Double كما هي، والصحيحة منها Long) — نسخة قديمة سليمة
         * لا تُرفض، ومعدّلة/مقتطعة لا تطابق أي صورة فتُرفض.
         */
        internal fun backupHashMatches(
            storedHash: String,
            tables: Map<String, Any?>
        ): Boolean {
            val stored = storedHash.trim().lowercase(Locale.ROOT)
            if (stored.isEmpty()) return false
            if (canonicalBackupHash(tables) == stored) return true
            val gson = Gson()
            fun legacyHash(transform: (Any?) -> Any?): String {
                val ordered = linkedMapOf<String, Any?>()
                for (key in REQUIRED_BACKUP_KEYS) {
                    if (tables.containsKey(key)) ordered[key] = transform(tables[key])
                }
                return java.security.MessageDigest.getInstance("SHA-256")
                    .digest(gson.toJson(ordered).toByteArray(Charsets.UTF_8))
                    .joinToString("") { String.format(Locale.ROOT, "%02x", it) }
            }
            if (legacyHash { it } == stored) return true
            fun integralToLong(value: Any?): Any? = when (value) {
                is Double ->
                    if (value.isFinite() && value == Math.floor(value) &&
                        Math.abs(value) <= 9.007199254740992E15
                    ) value.toLong() else value
                is Map<*, *> -> value.mapValues { integralToLong(it.value) }
                is List<*> -> value.map { integralToLong(it) }
                else -> value
            }
            return legacyHash { integralToLong(it) } == stored
        }

        /**
         * تنقية اسم ملف مستورد (بند 11): اسم العرض من منتقي
         * الملفات قد يحمل `../` أو فواصل مسار فيكتب خارج مجلد
         * النسخ. يُؤخذ آخر مقطع فقط وتُستبدل رموز المسار/التحكم،
         * والنقاط البادئة تُزال فلا ملف مخفي ولا `..`.
         */
        internal fun sanitizeImportedFileName(pickedName: String?): String? {
            if (pickedName.isNullOrBlank()) return null
            val lastSegment = pickedName
                .substringAfterLast('/')
                .substringAfterLast('\\')
            val cleaned = lastSegment
                .map { ch ->
                    if (ch == '/' || ch == '\\' || ch.code < 0x20) '_' else ch
                }
                .joinToString("")
                .trim()
                .trimStart('.')
                .trim()
            return cleaned.ifBlank { null }
        }

        /** الجداول الداخلية المستبعدة من قائمة جداول المستخدم. */
        private val INTERNAL_TABLES = setOf(
            "android_metadata", "room_master_table", "outbox", "devices",
            "sync_remote_meta", "sync_state", "sync_log", "sync_queue",
            "sync_conflicts", "ancestor_cache", "app_sessions", "sync_quarantine",
            "integrity_violations", "auto_fix_runs", "restore_fix_log"
        )
    }

    private val gson = Gson()

    // ─── مجلد النسخ والأذونات ────────────────────────────────────

    /** إمكانية الكتابة في مجلد النسخ الخاص — لا إذن تخزين يلزم. */
    suspend fun checkPermissions(): Boolean = withContext(Dispatchers.IO) {
        try {
            val dir = appPrivateBackupDirectory()
            if (!dir.exists()) dir.mkdirs()
            val probe = File(dir, ".perm_probe")
            probe.writeText("ok")
            probe.delete()
            true
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            android.util.Log.w("LocalBackup", "تعذرت الكتابة في مجلد النسخ الخاص", e)
            false
        }
    }

    private fun appPrivateBackupDirectory(): File {
        val external = context.getExternalFilesDir(null)
        val base = external ?: context.filesDir
        return File(base, BACKUP_FOLDER_NAME)
    }

    /**
     * مجلد الكتابة: الخاص أولاً دائماً (بند 11). كان العام
     * Documents/MarinaHotelBackups أولاً فتُكتب نسخة خام كاملة
     * (نزلاء/مالية، بلا تشفير بقرار المالك) حيث يقرؤها أي تطبيق
     * بإذن تخزين. الخروج للعام الآن SAF/مشاركة باختيار المستخدم.
     */
    fun resolveBackupDirectory(): File = appPrivateBackupDirectory()

    /** المجلد العام القديم — إدراج/استعادة فقط، لا كتابة جديدة فيه. */
    private fun legacyPublicBackupDirectory(): File? {
        val publicDocs = Environment.getExternalStoragePublicDirectory(
            Environment.DIRECTORY_DOCUMENTS
        ) ?: return null
        return File(publicDocs, BACKUP_FOLDER_NAME)
    }

    suspend fun getBackupDirectory(): File = withContext(Dispatchers.IO) {
        val dir = appPrivateBackupDirectory()
        if (!dir.exists()) dir.mkdirs()
        dir
    }

    /** نظير getBackupFolderInfo: المسار + عدد النسخ + الحجم بالميجابايت. */
    suspend fun getBackupFolderInfo(): BackupFolderInfo = withContext(Dispatchers.IO) {
        val dir = getBackupDirectory()
        val files = listLocalBackups()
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
            val dayIso = SimpleDateFormat("yyyy-MM-dd", Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }.format(Date(now))
            val baseName = "$BACKUP_FILE_PREFIX${dayIso}_$now"
            val deviceLabel = "Android Local"

            val path = when (format) {
                BackupFormat.JSON -> {
                    val envelope = db.withTransaction {
                        buildJsonBackupEnvelope(deviceLabel, now)
                    }
                    val file = File(backupDir, "$baseName.json.gz")
                    // كتابة متدفقة (بند 11): لا نسخة byte[] كاملة
                    // من JSON فوق المغلف المقيم في الذاكرة أصلاً.
                    GZIPOutputStream(FileOutputStream(file)).use { out ->
                        java.io.OutputStreamWriter(out, Charsets.UTF_8).use { writer ->
                            gson.toJson(envelope, writer)
                            writer.flush()
                        }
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

    /**
     * نظير listLocalBackups: المجلد الخاص + العام القديم (نسخ ما
     * قبل بند 11 لا تختفي من القائمة فتتعذر استعادتها) بلا تكرار
     * مسار، مرتبة بالأحدث.
     */
    suspend fun listLocalBackups(): List<LocalBackupFile> = withContext(Dispatchers.IO) {
        val privateDir = getBackupDirectory()
        val files = listBackupFiles(privateDir).toMutableList()
        val legacy = legacyPublicBackupDirectory()
        if (legacy != null &&
            legacy.canonicalPath != privateDir.canonicalPath && legacy.exists()
        ) {
            val known = files.map { it.filePath }.toSet()
            files += listBackupFiles(legacy).filter { it.filePath !in known }
        }
        files.sortedByDescending { it.createdTime }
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
                    // بسقف حجم (بند 11): إدراج القائمة لا يقرأ ملفاً
                    // عملاقاً كاملاً لكل صف فيها.
                    if (file.length() > MAX_BACKUP_FILE_BYTES) {
                        android.util.Log.w(
                            "LocalBackup",
                            "تخطي ميتاداتا نسخة تتجاوز سقف الحجم: ${file.name}"
                        )
                        return null
                    }
                    val json = readTextCapped(
                        file,
                        gzip = file.name.endsWith(".gz"),
                        capBytes = MAX_BACKUP_DECOMPRESSED_BYTES
                    ) ?: return null
                    val map = gson.fromJson<Map<String, Any>>(
                        json,
                        object : TypeToken<Map<String, Any>>() {}.type
                    )
                    gson.fromJson(gson.toJson(map["metadata"]), BackupMetadata::class.java)
                }
                BackupFormat.SQLITE -> {
                    val sidecar = File(file.parentFile, removeExt(file.name) + ".metadata.json")
                    if (sidecar.exists() && sidecar.length() <= 1024 * 1024) {
                        gson.fromJson(sidecar.readText(), BackupMetadata::class.java)
                    } else null
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            android.util.Log.w("LocalBackup", "تعذرت قراءة ميتاداتا ${file.name}", e)
            null
        }
    }

    /** قراءة نص متدفقة بسقف؛ تجاوزه null مع تسجيل لا OOM. */
    private fun readTextCapped(file: File, gzip: Boolean, capBytes: Long): String? {
        val raw: java.io.InputStream = FileInputStream(file)
        val input: java.io.InputStream = if (gzip) GZIPInputStream(raw) else raw
        return input.use { stream ->
            val out = java.io.ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                val read = stream.read(buffer)
                if (read < 0) break
                total += read
                if (total > capBytes) {
                    android.util.Log.w(
                        "LocalBackup",
                        "تجاوزت ${file.name} سقف القراءة؛ تخطي الميتاداتا"
                    )
                    return null
                }
                out.write(buffer, 0, read)
            }
            out.toString(Charsets.UTF_8.name())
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
        // بصمة قانونية قابلة لإعادة الحساب عند الاستعادة (بند 11)؛
        // hash_format يميّزها عن بصمة Gson الخام القديمة التي لا
        // تُستعاد من JSON المحلَّل (int وreal الصحيح يختلطان Double).
        val digest = canonicalBackupHash(envelope)

        val metadata = linkedMapOf<String, Any>(
            "app_version" to "1.2.0+3",
            "database_version" to sq.version,
            "backup_timestamp" to isoTimestamp(now),
            "total_records" to total,
            "device_info" to deviceLabel,
            "data_hash" to digest,
            "hash_format" to HASH_FORMAT_CANONICAL_V1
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
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS", Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }.format(Date(millis))

    // ─── الاستعادة ───────────────────────────────────────────────

    /**
     * نظير restoreFromLocalBackup — يتفرع حسب امتداد الملف:
     * .sqlite/.db مرفوضة قبل لمس البيانات؛ .json/.gz استعادة بيانات.
     * يعيد [RestoreOutcome]: جزئية/غير متحققة البصمة تُعلن لا تُخفى.
     */
    suspend fun restoreFromLocalBackup(filePath: String): RestoreOutcome =
        withContext(Dispatchers.IO) {
            val backupFile = requireBackupFile(filePath)
            val name = backupFile.name
            if (name.endsWith(".sqlite") || name.endsWith(".db")) {
                error("استعادة SQLite موقوفة مؤقتًا لحماية البيانات؛ يلزم مسار استعادة آمن لقاعدة مغلقة")
            } else {
                syncRunner.withExclusiveLocalRestore {
                    restoreFromJsonBackup(backupFile.absolutePath)
                }
            }
        }

    /**
     * قراءة متدفقة بسقف (بند 11): حجم الملف أولاً، ثم فك الضغط
     * مقطعاً مقطعاً مع إيقاف عند تجاوز سقف المفكوك — قنبلة gzip
     * أو ملف عملاق لا يبتلع الذاكرة قبل أي تحقق.
     */
    private suspend fun readBackupJsonCapped(filePath: String): String {
        val file = File(filePath)
        require(file.isFile) { "ملف النسخة غير موجود" }
        require(file.length() <= MAX_BACKUP_FILE_BYTES) {
            "حجم ملف النسخة يتجاوز السقف المسموح (${MAX_BACKUP_FILE_BYTES / (1024 * 1024)}MB)"
        }
        val raw: java.io.InputStream = FileInputStream(file)
        val input: java.io.InputStream =
            if (filePath.endsWith(".gz")) GZIPInputStream(raw) else raw
        val cap = if (filePath.endsWith(".gz")) {
            MAX_BACKUP_DECOMPRESSED_BYTES
        } else {
            MAX_BACKUP_FILE_BYTES
        }
        return input.use { stream ->
            val out = java.io.ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            var total = 0L
            while (true) {
                currentCoroutineContext().ensureActive()
                val read = stream.read(buffer)
                if (read < 0) break
                total += read
                require(total <= cap) {
                    "حجم النسخة بعد فك الضغط يتجاوز السقف المسموح (${cap / (1024 * 1024)}MB)"
                }
                out.write(buffer, 0, read)
            }
            out.toString(Charsets.UTF_8.name())
        }
    }

    /** استعادة بيانات JSON: مسح ثم إدراج داخل معاملة واحدة. */
    private suspend fun restoreFromJsonBackup(filePath: String): RestoreOutcome {
        val json = readBackupJsonCapped(filePath)
        val data = gson.fromJson<Map<String, Any>>(
            json, object : TypeToken<Map<String, Any>>() {}.type
        ) ?: throw IOException("ملف النسخة غير صالح")

        // Reject reports / maintenance field preimages before mutation or post-restore repair.
        require(data.keys.any { it in BACKUP_TABLE_KEYS || it == "blacklist" }) {
            "الملف ليس نسخة بيانات مدعومة؛ لا يمكن استعادة التقارير أو نسخ حقول الصيانة"
        }

        // Validate even compatibility fields we intentionally do not restore.
        // Ignoring sync_state must not make a malformed backup look successful.
        for (key in REQUIRED_BACKUP_KEYS) {
            if (data.containsKey(key)) requireBackupRows(key, data[key])
        }

        // بند 11: كل المفاتيح أو إعلان جزئية — غائب يُذكر في
        // الحصيلة والواجهة، وجداوله الحالية لا تُمس أصلاً أدناه.
        val missingKeys = REQUIRED_BACKUP_KEYS.filter { !data.containsKey(it) }

        // بند 11: تحقق data_hash. بصمة قانونية (hash_format) غير
        // مطابقة = محتوى معدّل/مقتطع فتُرفض قبل لمس البيانات.
        // بصمة قديمة/غائبة لا تُستعاد صيغتها من المحلَّل: تُستعاد
        // مع إعلان hashVerified=false لا ادعاء تحقق.
        val metadata = data["metadata"] as? Map<*, *>
        val storedHash = metadata?.get("data_hash")?.toString().orEmpty()
        val hashFormat = metadata?.get("hash_format")?.toString()
        val presentTables = linkedMapOf<String, Any?>()
        for (key in REQUIRED_BACKUP_KEYS) {
            if (data.containsKey(key)) presentTables[key] = data[key]
        }
        val hashVerified = storedHash.isNotBlank() &&
            backupHashMatches(storedHash, presentTables)
        if (hashFormat == HASH_FORMAT_CANONICAL_V1) {
            require(hashVerified) {
                "بصمة بيانات النسخة (data_hash) غير مطابقة لمحتواها؛ " +
                    "الملف معدّل أو تالف ولم تُستعد أي بيانات"
            }
        } else if (storedHash.isNotBlank() && !hashVerified) {
            android.util.Log.w(
                "LocalBackup",
                "data_hash بصيغة قديمة غير قابلة للتحقق من المحلَّل؛ " +
                    "الاستعادة ستُعلن غير متحققة البصمة"
            )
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
        return RestoreOutcome(missingKeys = missingKeys, hashVerified = hashVerified)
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

    /**
     * مسح وإدراج صارم (بند 11): INSERT بلا OR REPLACE — صف مكرر
     * الهوية/القيد في النسخة يُفشل المعاملة كلها ويتراجع كل شيء،
     * بدل حذف صامت لصف سابق بنفس المفتاح. الاستثناء الوحيد
     * الموثق dedupe ليالي ما قبل القيد أدناه.
     */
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
                "INSERT INTO \"$safe\" (${cols.joinToString(",") { "\"$it\"" }}) VALUES ($placeholders)",
                values
            )
        }
    }

    // ─── مشاركة / استيراد / حذف ─────────────────────────────────

    /** مشاركة نسخة عبر FileProvider — نظير shareBackup في Dart. */
    suspend fun shareBackup(filePath: String) = withContext(Dispatchers.IO) {
        val src = requireBackupFile(filePath)
        if (!src.exists()) throw IOException("الملف غير موجود")
        // انسخ إلى cache ليغطيه FileProvider (يغطي cache_path فقط)
        val cacheDir = File(context.cacheDir, "backups").apply { mkdirs() }
        val target = File(
            cacheDir,
            sanitizeImportedFileName(src.name) ?: "backup.json.gz"
        )
        require(target.canonicalFile.parentFile == cacheDir.canonicalFile) {
            "اسم ملف المشاركة غير آمن"
        }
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

    /**
     * نظير importBackupFromFile: نسخ ملف خارجي إلى مجلد النسخ
     * الخاص. اسم العرض منقّى من `../` وفواصل المسار (بند 11)
     * والوجهة محققة داخل المجلد، والنسخ متدفق بسقف حجم مع حذف
     * الجزئي عند التجاوز/الإلغاء فلا ملف مقتطع يبدو نسخة.
     */
    suspend fun importBackupFromFile(uri: Uri): String = withContext(Dispatchers.IO) {
        val dir = getBackupDirectory()
        val stamp = System.currentTimeMillis()
        val pickedName = sanitizeImportedFileName(queryDisplayName(uri))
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
        require(dest.canonicalFile.parentFile == dir.canonicalFile) {
            "اسم ملف الاستيراد غير آمن"
        }
        try {
            val input = context.contentResolver.openInputStream(uri)
                ?: throw IOException("تعذر قراءة الملف المحدد")
            input.use { inp ->
                FileOutputStream(dest).use { out ->
                    copyCapped(inp, out, MAX_BACKUP_FILE_BYTES)
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (failure: Exception) {
            dest.delete()
            throw failure
        }
        dest.absolutePath
    }

    /** نسخ متدفق بسقف: تجاوزه خطأ صريح لا اقتطاع صامت. */
    private suspend fun copyCapped(
        input: java.io.InputStream,
        output: java.io.OutputStream,
        capBytes: Long
    ) {
        val buffer = ByteArray(64 * 1024)
        var total = 0L
        while (true) {
            currentCoroutineContext().ensureActive()
            val read = input.read(buffer)
            if (read < 0) break
            total += read
            require(total <= capBytes) {
                "حجم الملف يتجاوز السقف المسموح (${capBytes / (1024 * 1024)}MB)"
            }
            output.write(buffer, 0, read)
        }
        output.flush()
    }

    /**
     * إخراج نسخة إلى وجهة SAF اختارها المستخدم (بند 11): العام
     * باختياره الصريح فقط، متدفقاً وبسقف حجم النسخة نفسه.
     */
    suspend fun copyBackupToUri(filePath: String, destination: Uri) =
        withContext(Dispatchers.IO) {
            val src = requireBackupFile(filePath)
            require(src.isFile) { "الملف غير موجود" }
            require(src.length() <= MAX_BACKUP_FILE_BYTES) {
                "حجم النسخة يتجاوز سقف الإخراج المسموح"
            }
            val output = context.contentResolver.openOutputStream(destination, "wt")
                ?: throw IOException("تعذر فتح وجهة الحفظ المختارة")
            FileInputStream(src).use { inp ->
                output.use { out -> copyCapped(inp, out, MAX_BACKUP_FILE_BYTES) }
            }
        }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            context.contentResolver.query(uri, null, null, null, null)?.use { c ->
                val idx = c.getColumnIndex(android.provider.OpenableColumns.DISPLAY_NAME)
                if (idx >= 0 && c.moveToFirst()) c.getString(idx) else null
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            android.util.Log.w("LocalBackup", "تعذرت قراءة اسم ملف الاستيراد", e)
            null
        }
    }

    /**
     * مسار نسخة وارد من الواجهة/القائمة لا يُقرأ ولا يُحذف ولا
     * يُشارك إلا داخل مجلد النسخ الخاص أو العام القديم قانونيًا؛
     * `../` أو رابط رمزي هارب يُرفض قبل لمس البيانات الحية.
     */
    private fun requireBackupFile(filePath: String): File {
        val file = File(filePath).canonicalFile
        val allowedParents = listOfNotNull(
            appPrivateBackupDirectory().canonicalFile,
            legacyPublicBackupDirectory()?.canonicalFile,
            // مجلدا التطبيق الخاصان: ملف مستورد/مؤقت داخلهما محتوى
            // بحدود التطبيق نفسه، لا مسار خارجي هارب.
            context.cacheDir.canonicalFile,
            context.filesDir.canonicalFile
        )
        require(file.parentFile?.canonicalFile in allowedParents) {
            "مسار النسخة خارج مجلد النسخ الاحتياطية"
        }
        return file
    }

    /** حذف نسخة (مع ملف الميتاداتا الجانبي إن وجد). */
    suspend fun deleteLocalBackup(filePath: String) = withContext(Dispatchers.IO) {
        val f = requireBackupFile(filePath)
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
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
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
