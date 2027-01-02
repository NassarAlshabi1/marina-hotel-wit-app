package com.marina.marina.data.backup

import android.content.Context
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.AppUserEntity
import com.marina.marina.data.local.entity.DeviceInfoEntity
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.util.zip.ZipFile

/**
 * تصدير قاعدة البيانات إلى Excel ملف نصي غير مشفّر يُشارك خارج التطبيق —
 * لذلك لا يخرج فيه هاش كلمة المرور ولا توكن إشعارات الجهاز (بند ب/8 في
 * docs/SECURITY_AUDIT_2027-01-02_AR.md)، وبقية أعمدة الجدولين تبقى كما هي
 * فلا تُفقد بيانات.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class FullDatabaseExportRedactionTest {

    private lateinit var db: AppDatabase

    private val passwordHash = "pbkdf2\$31000\$SECRET-HASH-VALUE"
    private val fcmToken = "fcm:SECRET-TOKEN-VALUE-0123456789"

    @Before
    fun openInMemoryDatabase() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
    }

    @After
    fun closeDatabase() {
        db.close()
    }

    private fun workbookText(file: java.io.File): String = buildString {
        ZipFile(file).use { zip ->
            zip.entries().asSequence().filter { it.name.startsWith("xl/worksheets/sheet") }.forEach { entry ->
                zip.getInputStream(entry).use { append(it.readBytes().toString(Charsets.UTF_8)) }
            }
        }
    }

    @Test
    fun exportOmitsPasswordHashAndFcmToken() = runBlocking {
        db.appUsersDao().insert(AppUserEntity(username = "admin_test", fullName = "مدير الاختبار", userType = "admin", password = passwordHash))
        db.devicesDao().insert(DeviceInfoEntity(deviceName = "جهاز الاستقبال", fcmToken = fcmToken))

        val text = workbookText(FullDatabaseExportService(ApplicationProvider.getApplicationContext(), db).exportFullDatabase())

        assertFalse("هاش كلمة المرور لا يُصدَّر", text.contains(passwordHash))
        assertFalse("توكن الإشعارات لا يُصدَّر", text.contains(fcmToken))
        assertFalse("عمود password بلا عنوان", text.contains(">password<"))
        assertFalse("عمود fcm_token بلا عنوان", text.contains(">fcm_token<"))
    }

    @Test
    fun exportKeepsTheOtherColumnsOfTheSameTables() = runBlocking {
        db.appUsersDao().insert(AppUserEntity(username = "staff_test", fullName = "موظف الاستقبال", userType = "staff", password = passwordHash))
        db.devicesDao().insert(DeviceInfoEntity(deviceName = "جهاز المحاسبة", fcmToken = fcmToken))

        val text = workbookText(FullDatabaseExportService(ApplicationProvider.getApplicationContext(), db).exportFullDatabase())

        assertTrue(text.contains(">full_name<"))
        assertTrue(text.contains(">user_type<"))
        assertTrue(text.contains("موظف الاستقبال"))
        assertTrue(text.contains(">staff<"))
        assertTrue(text.contains(">device_name<"))
        assertTrue(text.contains("جهاز المحاسبة"))
    }

    @Test
    fun exportStillCoversEveryUserTable() = runBlocking {
        val service = FullDatabaseExportService(ApplicationProvider.getApplicationContext(), db)
        val file = service.exportFullDatabase()
        val infrastructureTables = setOf(
            "outbox", "sync_remote_meta", "sync_log", "sync_queue",
            "sync_conflicts", "ancestor_cache", "app_sessions", "sync_quarantine",
            "integrity_violations", "auto_fix_runs", "restore_fix_log"
        )
        val tableNames = mutableListOf<String>()
        db.openHelper.readableDatabase.query(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' " +
                "AND name NOT LIKE 'room_%' AND name != 'android_metadata'"
        ).use { c -> while (c.moveToNext()) tableNames += c.getString(0) }
        val userTables = tableNames.filter { it !in infrastructureTables }
        ZipFile(file).use { zip ->
            val sheets = zip.entries().asSequence().count { it.name.startsWith("xl/worksheets/sheet") }
            // ورقة لكل جدول مستخدم: الاستثناء عمودان، لا جدول كامل.
            assertTrue("أوراق=$sheets جداول مستخدم=${userTables.size}", sheets == userTables.size)
        }
    }
}
