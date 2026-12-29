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
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * ✅ ترحيل 84→85 (مراجعة UUID والمزامنة 2026-12-30 — S14): فهرس
 * ancestor_cache(entity, localUuid). قاعدة 80 حقيقية من مخطط 80.json
 * المصدَّر (نفس نمط Migration83To84Test) تُبذر بصفوف ancestor_cache ثم
 * تُفتح بـRoom عبر السلسلة 80→85 — فتح Room يشغّل تحقق المخطط الكامل،
 * ومنه مطابقة اسم الفهرس لما يتوقعه `@Index`.
 *
 * المثبت: الصفوف تبقى كما هي بلا حذف ولا تغيير (الترحيل فهرس فقط)،
 * والفهرس موجود، واستعلام الهوية يجد الصف الصحيح.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Migration84To85Test {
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

    private fun seedAncestor(db: SQLiteDatabase, entity: String, uuid: String, json: String, capturedAt: Long) {
        val values = ContentValues().apply {
            put("entity", entity)
            put("localUuid", uuid)
            put("dataJson", json)
            put("capturedAt", capturedAt)
        }
        db.insertOrThrow("ancestor_cache", null, values)
    }

    @Test
    fun migrationAddsTheIdentityIndexAndKeepsEveryCachedRow() {
        val name = "migration-84-85.db"
        createV80(name)
        SQLiteDatabase.openDatabase(
            context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE
        ).use { db ->
            seedAncestor(db, "bookings", "booking-1", """{"a":1}""", 100L)
            seedAncestor(db, "bookings", "booking-2", """{"a":2}""", 200L)
            seedAncestor(db, "payments", "payment-1", """{"a":3}""", 300L)
        }
        val room = Room.databaseBuilder(context, AppDatabase::class.java, name)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .addMigrations(
                DatabaseModule.MIGRATION_80_81, DatabaseModule.MIGRATION_81_82,
                DatabaseModule.MIGRATION_82_83, DatabaseModule.MIGRATION_83_84,
                DatabaseModule.MIGRATION_84_85
            )
            .allowMainThreadQueries().build()
        try {
            assertEquals(85, room.openHelper.writableDatabase.version)
            val indexes = mutableListOf<String>()
            room.openHelper.readableDatabase.query(
                "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'ancestor_cache'"
            ).use { c -> while (c.moveToNext()) indexes.add(c.getString(0)) }
            assertTrue(
                "expected the identity index, got $indexes",
                "index_ancestor_cache_entity_localUuid" in indexes
            )
            runBlocking {
                // كل الصفوف الثلاثة باقية كما بُذرت
                assertEquals(3, room.ancestorCacheDao().getAllOnce().size)
                val latest = room.ancestorCacheDao().getByIdentity("bookings", "booking-2")
                assertEquals("""{"a":2}""", latest!!.dataJson)
                assertEquals(300L, room.ancestorCacheDao().getByIdentity("payments", "payment-1")!!.capturedAt)
                // حذف الهوية يمسّ صفّه وحده
                room.ancestorCacheDao().deleteByIdentity("bookings", "booking-1")
                assertEquals(2, room.ancestorCacheDao().getAllOnce().size)
            }
        } finally {
            room.close()
        }
    }

    @Test
    fun migrationIsIdempotentAgainstADatabaseThatAlreadyHasTheIndex() {
        val name = "migration-84-85-idempotent.db"
        createV80(name)
        // قاعدة أنشأت الفهرس خارجه (أمر يدوي سابق مثلاً)
        SQLiteDatabase.openDatabase(
            context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE
        ).use { db ->
            seedAncestor(db, "rooms", "room-1", "{}", 1L)
            db.execSQL("CREATE INDEX `index_ancestor_cache_entity_localUuid` ON `ancestor_cache` (`entity`, `localUuid`)")
        }
        val room = Room.databaseBuilder(context, AppDatabase::class.java, name)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .addMigrations(
                DatabaseModule.MIGRATION_80_81, DatabaseModule.MIGRATION_81_82,
                DatabaseModule.MIGRATION_82_83, DatabaseModule.MIGRATION_83_84,
                DatabaseModule.MIGRATION_84_85
            )
            .allowMainThreadQueries().build()
        try {
            assertEquals(85, room.openHelper.writableDatabase.version)
            runBlocking { assertEquals(1, room.ancestorCacheDao().getAllOnce().size) }
        } finally {
            room.close()
        }
    }
}
