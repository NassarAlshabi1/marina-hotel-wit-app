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
 * ترحيل 80→81 (#15/#14/#23): فهرس فريد local_uuid في 22 جدولاً +
 * custom_list_items، إصلاح الفارغ/المكرر بلا فقد صفوف، رفقاء *_uuid
 * مع backfill، وتوافق NOT NULL في جدولي تعديلات الأسعار.
 * فتح Room بعد الترحيل يشغّل تحقق المخطط الكامل مقابل الكيانات.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Migration80To81Test {
    private val context = ApplicationProvider.getApplicationContext<Context>()

    /** قاعدة v80 حقيقية من مخطط 80.json المصدَّر (نفس نمط createV70). */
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

    /** صف بأعمدة NOT NULL ممتلئة افتراضياً + تجاوزات صريحة. */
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

    @Test
    fun migrate80To81RepairsUuidsAddsUniqueIndexesAndBackfillsCompanions() {
        val name = "migration-80-81.db"
        createV80(name)
        SQLiteDatabase.openDatabase(
            context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE
        ).use { db ->
            // غرف: مكرر + فارغ — يجب ألا يُفقد أي صف.
            insertRow(db, "rooms", mapOf("room_number" to "101", "local_uuid" to "room-dup"))
            insertRow(db, "rooms", mapOf("room_number" to "102", "local_uuid" to "room-dup"))
            insertRow(db, "rooms", mapOf("room_number" to "103", "local_uuid" to ""))
            // قوائم مخصصة: فارغ.
            insertRow(
                db, "custom_list_items",
                mapOf("list_key" to "expense_type", "name" to "صيانة", "local_uuid" to "")
            )
            // رفقاء: مصروف مرتبط رقمياً بحركة صندوق، ودفعة بمستخدم.
            // معرّفات صريحة: لا اعتماد على قيمة إرجاع insertOrThrow
            // (تختلف في محرك Robolectric LEGACY عن SQLite الجهاز).
            insertRow(db, "cash_transactions", mapOf("id" to 1L, "local_uuid" to "cash-uuid"))
            insertRow(
                db, "expenses",
                mapOf("local_uuid" to "expense-uuid", "cash_transaction_id" to 1L)
            )
            insertRow(db, "app_users", mapOf("id" to 1L, "local_uuid" to "user-uuid"))
            insertRow(
                db, "payments",
                mapOf("local_uuid" to "payment-uuid", "received_by_user_id" to 1L)
            )
            // تعديلات أسعار بقيم NULL قديمة يجب أن تُملأ افتراضياً لا أن تفشل.
            insertRow(
                db, "booking_price_adjustments",
                mapOf(
                    "local_uuid" to "adj-uuid", "booking_local_uuid" to "booking-uuid",
                    "adjustment_type" to null, "adjustment_mode" to null
                )
            )
            insertRow(
                db, "price_adjustments",
                mapOf("local_uuid" to "price-adj-uuid", "hotel_day_key" to null)
            )
        }
        try {
            val room = Room.databaseBuilder(context, AppDatabase::class.java, name).addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
                .addMigrations(DatabaseModule.MIGRATION_80_81, DatabaseModule.MIGRATION_81_82, DatabaseModule.MIGRATION_82_83, DatabaseModule.MIGRATION_83_84, DatabaseModule.MIGRATION_84_85)
                .allowMainThreadQueries().build()
            try {
                val db = room.openHelper.writableDatabase
                assertEquals(85, db.version)

                // لا فقد: 3 غرف، أول مكرر يحتفظ بهويته والباقي UUID عشوائي فريد لا repair:.
                val roomUuids = mutableListOf<String>()
                db.query("SELECT local_uuid FROM rooms ORDER BY room_number").use {
                    while (it.moveToNext()) roomUuids += it.getString(0)
                }
                assertEquals(3, roomUuids.size)
                assertEquals("room-dup", roomUuids[0])
                assertTrue(roomUuids[1].isNotBlank() && !roomUuids[1].startsWith("repair:"))
                assertTrue(roomUuids[2].isNotBlank() && !roomUuids[2].startsWith("repair:"))
                assertEquals(3, roomUuids.toSet().size)

                db.query("SELECT local_uuid FROM custom_list_items").use {
                    assertTrue(it.moveToFirst())
                    assertTrue(it.getString(0).isNotBlank() && !it.getString(0).startsWith("repair:"))
                }

                // الفهرس الفريد موجود فعلاً ويمنع تكراراً جديداً.
                db.query(
                    "SELECT sql FROM sqlite_master WHERE type='index' " +
                        "AND name='index_rooms_local_uuid'"
                ).use {
                    assertTrue(it.moveToFirst())
                    assertTrue(it.getString(0).contains("UNIQUE"))
                }
                assertTrue(
                    runCatching {
                        db.execSQL(
                            "UPDATE rooms SET local_uuid='room-dup' WHERE room_number='102'"
                        )
                    }.isFailure
                )

                // backfill الرفقاء من الروابط الرقمية المحلية.
                db.query("SELECT cash_transaction_uuid FROM expenses").use {
                    assertTrue(it.moveToFirst())
                    assertEquals("cash-uuid", it.getString(0))
                }
                db.query("SELECT received_by_user_uuid FROM payments").use {
                    assertTrue(it.moveToFirst())
                    assertEquals("user-uuid", it.getString(0))
                }

                // افتراضيات #23 بعد إعادة البناء.
                db.query(
                    "SELECT adjustment_type, adjustment_mode FROM booking_price_adjustments"
                ).use {
                    assertTrue(it.moveToFirst())
                    assertEquals(0, it.getInt(0))
                    assertEquals("per_night", it.getString(1))
                }
                db.query("SELECT hotel_day_key FROM price_adjustments").use {
                    assertTrue(it.moveToFirst())
                    assertEquals("", it.getString(0))
                }
            } finally {
                room.close()
            }
        } finally {
            context.deleteDatabase(name)
        }
    }
}
