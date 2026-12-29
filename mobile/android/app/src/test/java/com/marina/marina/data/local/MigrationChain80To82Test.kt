package com.marina.marina.data.local

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.room.Room
import androidx.test.core.app.ApplicationProvider
import com.google.gson.JsonParser
import com.marina.marina.di.DatabaseModule
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * تفاعل الترحيلين في فتحة واحدة من قاعدة 80 قذرة — مسار مستخدم لم يحدّث
 * منذ 80: إصلاح UUID المكرر/الفارغ (80→81) يجب ألا يتعثر بليالٍ حية
 * مكررة، وردم/دمج الليالي (81→82) يعمل على ناتج الإصلاح، وإعادة فتح
 * القاعدة المرحّلة لا تغيّر شيئاً.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class MigrationChain80To82Test {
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

    private fun insertRow(
        db: SQLiteDatabase,
        table: String,
        overrides: Map<String, Any?> = emptyMap()
    ): Long {
        val values = ContentValues()
        db.rawQuery("PRAGMA table_info($table)", null).use { cursor ->
            while (cursor.moveToNext()) {
                val column = cursor.getString(1)
                val type = cursor.getString(2)
                val notNull = cursor.getInt(3) == 1
                if (column != "id" && notNull && column !in overrides) {
                    if (type.contains("TEXT")) values.put(column, "")
                    else values.put(column, 0L)
                }
            }
        }
        overrides.forEach { (column, value) ->
            when (value) {
                null -> values.putNull(column)
                is String -> values.put(column, value)
                is Long -> values.put(column, value)
                is Int -> values.put(column, value)
                is Double -> values.put(column, value)
            }
        }
        return db.insertOrThrow(table, null, values)
    }

    private fun openRoom(name: String) =
        Room.databaseBuilder(context, AppDatabase::class.java, name)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .addMigrations(DatabaseModule.MIGRATION_80_81, DatabaseModule.MIGRATION_81_82, DatabaseModule.MIGRATION_82_83, DatabaseModule.MIGRATION_83_84, DatabaseModule.MIGRATION_84_85)
            .allowMainThreadQueries().build()

    @Test
    fun dirtyV80UpgradesThroughBothMigrationsAndReopensCleanly() {
        val name = "migration-chain-80-82.db"
        createV80(name)
        SQLiteDatabase.openDatabase(
            context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE
        ).use { db ->
            insertRow(db, "bookings", mapOf("id" to 1L, "local_uuid" to "booking-uuid-1"))
            // حجز بلا UUID: يصلحه 80→81.
            insertRow(db, "bookings", mapOf("id" to 2L, "local_uuid" to ""))
            // ليالٍ حية مكررة لنفس (حجز، يوم) عند 80 — إحداها بذاكرة فارغة
            // تُردم في 81→82 ثم تُدمج؛ وقبر لنفس المفتاح يبقى كما هو.
            insertRow(
                db, "booking_nights",
                mapOf(
                    "local_uuid" to "night-winner", "booking_local_id" to 1L,
                    "booking_uuid_cache" to "booking-uuid-1",
                    "hotel_day_key" to "2026-01-01", "updated_at" to 200L
                )
            )
            insertRow(
                db, "booking_nights",
                mapOf(
                    "local_uuid" to "night-loser", "booking_local_id" to 1L,
                    "booking_uuid_cache" to "",
                    "hotel_day_key" to "2026-01-01", "updated_at" to 100L
                )
            )
            insertRow(
                db, "booking_nights",
                mapOf(
                    "local_uuid" to "night-tomb", "booking_local_id" to 1L,
                    "booking_uuid_cache" to "booking-uuid-1",
                    "hotel_day_key" to "2026-01-01", "updated_at" to 50L,
                    "deleted_at" to 50L
                )
            )
            // دفعات بهوية مكررة وفارغة عند 80.
            insertRow(db, "payments", mapOf("local_uuid" to "pay-dup", "amount" to 100.0))
            insertRow(db, "payments", mapOf("local_uuid" to "pay-dup", "amount" to 200.0))
            insertRow(db, "payments", mapOf("local_uuid" to "", "amount" to 300.0))
        }
        try {
            repeat(2) { openIndex ->
                val room = openRoom(name)
                try {
                    val db = room.openHelper.writableDatabase
                    assertEquals("open#$openIndex", 85, db.version)

                    fun nightDeletedAt(localUuid: String): Long? =
                        db.query(
                            "SELECT deleted_at FROM booking_nights WHERE local_uuid = ?",
                            arrayOf<Any>(localUuid)
                        ).use {
                            assertTrue(localUuid, it.moveToFirst())
                            if (it.isNull(0)) null else it.getLong(0)
                        }

                    // حي واحد باقٍ، الزائد مدفون لا محذوف، والقبر الأصلي لم يُمس —
                    // في الفتحة الأولى وبعد إعادة الفتح سواء.
                    assertEquals(null, nightDeletedAt("night-winner"))
                    assertTrue(nightDeletedAt("night-loser") != null)
                    assertEquals(50L, nightDeletedAt("night-tomb"))
                    db.query("SELECT COUNT(*) FROM booking_nights").use {
                        assertTrue(it.moveToFirst())
                        assertEquals(3, it.getInt(0))
                    }
                    // ذاكرة الخاسر رُدمت من الحجز قبل الدمج.
                    db.query(
                        "SELECT booking_uuid_cache FROM booking_nights " +
                            "WHERE local_uuid = 'night-loser'"
                    ).use {
                        assertTrue(it.moveToFirst())
                        assertEquals("booking-uuid-1", it.getString(0))
                    }

                    // لا فقد دفعات وكل الهويات فريدة غير فارغة بعد الإصلاح.
                    val paymentUuids = mutableListOf<String>()
                    db.query("SELECT local_uuid FROM payments ORDER BY amount").use {
                        while (it.moveToNext()) paymentUuids += it.getString(0)
                    }
                    assertEquals(3, paymentUuids.size)
                    assertEquals("pay-dup", paymentUuids[0])
                    assertTrue(paymentUuids.all { it.isNotBlank() })
                    assertEquals(3, paymentUuids.toSet().size)

                    // الحجز الفارغ الهوية حصل على UUID إصلاحي.
                    db.query("SELECT local_uuid FROM bookings WHERE id = 2").use {
                        assertTrue(it.moveToFirst())
                        assertTrue(it.getString(0).isNotBlank())
                    }

                    // القيد الجزئي الفريد قائم بعد السلسلة.
                    db.query(
                        "SELECT sql FROM sqlite_master WHERE type='index' " +
                            "AND name='idx_booking_nights_booking_uuid_day'"
                    ).use {
                        assertTrue(it.moveToFirst())
                        val sql = it.getString(0)
                        assertTrue(sql, sql.contains("UNIQUE"))
                        assertTrue(sql, sql.contains("deleted_at IS NULL"))
                    }
                } finally {
                    room.close()
                }
            }
        } finally {
            context.deleteDatabase(name)
        }
    }
}
