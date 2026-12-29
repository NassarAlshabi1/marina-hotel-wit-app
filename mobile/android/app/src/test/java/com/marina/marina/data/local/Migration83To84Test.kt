package com.marina.marina.data.local

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.google.gson.JsonParser
import com.marina.marina.di.DatabaseModule
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * ترحيل 83→84: `sync_conflicts.hidden_at` وإخفاء تاريخي بلا حذف.
 * قاعدة 80 حقيقية من مخطط 80.json المصدَّر (نفس نمط
 * MigrationChain80To82Test) تُبذر بصفوف تعارض ثم تُفتح بـRoom
 * عبر السلسلة 80→85 — فتح Room يشغّل تحقق المخطط الكامل.
 *
 * المثبت: صف `dropped_fields:__upload_booking_totals` بالضبط
 * يُخفى ويبقى محفوظاً للتصدير؛ صف بحقل مجهول مرافق وصف
 * `adoption_failed:merged` يبقيان ظاهرين بعد الترحيل (الثاني لا
 * يُخفى إلا بتحقق لاحق عبر DAO لنفس الكيان/UUID حصراً).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Migration83To84Test {
    private val context = ApplicationProvider.getApplicationContext<Context>()

    private fun createV80(name: String) {
        context.deleteDatabase(name)
        val stream = requireNotNull(
            javaClass.classLoader!!.getResourceAsStream(
                "com.marina.marina.data.local.AppDatabase/80.json"
            )
        )
        val schema = stream.bufferedReader().use { JsonParser.parseReader(it).asJsonObject }
            .getAsJsonObject("database")
        val file = context.getDatabasePath(name)
        file.parentFile!!.mkdirs()
        SQLiteDatabase.openOrCreateDatabase(file, null).use { db ->
            schema.getAsJsonArray("entities").forEach { value ->
                val entity = value.asJsonObject
                val table = entity["tableName"].asString
                fun expand(sql: String) = sql.replace("\${TABLE_NAME}", table)
                db.execSQL(expand(entity["createSql"].asString))
                entity.getAsJsonArray("indices").forEach {
                    db.execSQL(expand(it.asJsonObject["createSql"].asString))
                }
            }
            schema.getAsJsonArray("setupQueries").forEach { db.execSQL(it.asString) }
            db.version = 80
        }
    }

    private fun seedConflict(
        db: SQLiteDatabase,
        targetTable: String,
        uuid: String,
        resolution: String
    ) {
        val values = ContentValues().apply {
            put("logId", 0L)
            put("targetTable", targetTable)
            put("uuid", uuid)
            put("resolution", resolution)
            put("localPayload", "{}")
            put("remotePayload", "error")
            put("createdAt", "2026-12-28T00:00:00Z")
        }
        db.insertOrThrow("sync_conflicts", null, values)
    }

    @Test
    fun migrationHidesExactInternalFlagRowsOnlyAndKeepsThemExportable() {
        val name = "migration-83-84.db"
        createV80(name)
        SQLiteDatabase.openDatabase(
            context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE
        ).use { db ->
            seedConflict(
                db, "booking_nights", "night-1",
                "dropped_fields:__upload_booking_totals"
            )
            seedConflict(
                db, "booking_nights", "night-2",
                "dropped_fields:__upload_booking_totals,mystery_field"
            )
            seedConflict(db, "bookings", "booking-1", "adoption_failed:merged")
            seedConflict(db, "bookings", "booking-2", "adoption_failed:merged")
            seedConflict(db, "rooms", "room-1", "lost_race:optimistic_guard")
        }
        val room = Room.databaseBuilder(context, AppDatabase::class.java, name)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .addMigrations(
                DatabaseModule.MIGRATION_80_81, DatabaseModule.MIGRATION_81_82,
                DatabaseModule.MIGRATION_82_83, DatabaseModule.MIGRATION_83_84, DatabaseModule.MIGRATION_84_85
            )
            .allowMainThreadQueries().build()
        try {
            assertEquals(85, room.openHelper.writableDatabase.version)
            val dao = room.syncConflictsDao()
            runBlocking {
                // لا حذف: الكل محفوظ للتصدير.
                val all = dao.getAllOnceIncludingHidden()
                assertEquals(5, all.size)
                val exact = all.single { it.uuid == "night-1" }
                assertNotNull(exact.hiddenAt)
                // المجهول المرافق وadoption_failed وغيرهما ظاهرون.
                val visible = dao.getAllOnce()
                assertEquals(
                    setOf("night-2", "booking-1", "booking-2", "room-1"),
                    visible.map { it.uuid }.toSet()
                )
                assertTrue(visible.all { it.hiddenAt == null })

                // إخفاء adoption بعد تحقق: نفس الكيان/UUID حصراً.
                assertEquals(
                    1,
                    dao.hideAdoptionFailedMerged("bookings", "booking-1", 123_456L)
                )
                // تكراره لا يمس شيئاً، وكيان مختلف لا يخفي booking-2.
                assertEquals(
                    0,
                    dao.hideAdoptionFailedMerged("bookings", "booking-1", 999L)
                )
                assertEquals(
                    0,
                    dao.hideAdoptionFailedMerged("booking_nights", "booking-2", 999L)
                )
                val after = dao.getAllOnceIncludingHidden()
                assertEquals(5, after.size)
                assertEquals(
                    123_456L,
                    after.single { it.uuid == "booking-1" }.hiddenAt
                )
                assertNull(after.single { it.uuid == "booking-2" }.hiddenAt)
                assertEquals(
                    setOf("night-2", "booking-2", "room-1"),
                    dao.getAllOnce().map { it.uuid }.toSet()
                )
            }
        } finally {
            room.close()
        }
    }
}
