package com.marina.marina.data.local

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.google.gson.JsonParser
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.di.DatabaseModule
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * ترحيل 81→82: القيد الفريد الجزئي (booking_uuid_cache, hotel_day_key)
 * على الليالي الحية ذات المفاتيح غير الفارغة — نظير فهرس D1 في 0019.
 *
 * قاعدة 81 حقيقية: مخطط 80.json المصدَّر + MIGRATION_80_81 يدوياً
 * (نفس نمط FinancialMigrationTest)، ثم بذور عند 81 وفتح Room
 * بـMIGRATION_81_82 + callback الفهرس الجزئي — فتح Room يشغّل تحقق
 * المخطط الكامل، فيثبت أن الفهرس الجزئي بنفس الاسم/الأعمدة يجتاز
 * تحقق Room (TableInfo.Index يقارن الاسم/unique/الأعمدة فقط).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class Migration81To82Test {
    private val context = ApplicationProvider.getApplicationContext<Context>()

    /** قاعدة v80 حقيقية من مخطط 80.json المصدَّر (نفس نمط Migration80To81Test). */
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

    /** يرفع قاعدة 80 إلى 81 يدوياً حتى تُبذر الصفوف عند 81 فعلاً. */
    private fun upgradeTo81(name: String) {
        val helper = FrameworkSQLiteOpenHelperFactory().create(
            SupportSQLiteOpenHelper.Configuration.builder(context).name(name)
                .callback(object : SupportSQLiteOpenHelper.Callback(81) {
                    override fun onCreate(db: SupportSQLiteDatabase) = Unit
                    override fun onUpgrade(
                        db: SupportSQLiteDatabase,
                        oldVersion: Int,
                        newVersion: Int
                    ) {
                        DatabaseModule.MIGRATION_80_81.migrate(db)
                    }
                }).build()
        )
        helper.writableDatabase
        helper.close()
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

    private fun seedNight(
        db: SQLiteDatabase,
        localUuid: String,
        bookingLocalId: Long,
        cache: String?,
        day: String,
        updatedAt: Long = 100L,
        version: Int = 1,
        deletedAt: Long? = null
    ) {
        insertRow(
            db, "booking_nights",
            mapOf(
                "local_uuid" to localUuid,
                "booking_local_id" to bookingLocalId,
                "booking_uuid_cache" to cache,
                "hotel_day_key" to day,
                "updated_at" to updatedAt,
                "version" to version,
                "deleted_at" to deletedAt
            )
        )
    }

    /** إدراج خام بعد الترحيل لاختبار القيد نفسه. */
    private fun insertNightSql(
        db: SupportSQLiteDatabase,
        localUuid: String,
        cache: String?,
        day: String,
        deletedAt: Long?
    ) {
        db.execSQL(
            "INSERT INTO booking_nights (booking_local_id, hotel_day_key, night_start, " +
                "night_end, nightly_rate, sequence, is_processed_by_auto_fix, base_rate, " +
                "adjustment, final_rate, booking_uuid_cache, local_uuid, created_at, " +
                "updated_at, deleted_at, last_modified, created_at_epoch, " +
                "last_modified_epoch, version, origin, vector_clock, device_id, " +
                "sync_timestamp) VALUES (1, ?, 's', 'e', 0, 0, 0, 0, 0, 0, ?, ?, " +
                "0, 0, ?, 0, 0, 0, 1, 'local', '{}', '', 0)",
            arrayOf<Any?>(day, cache, localUuid, deletedAt)
        )
    }

    @Test
    fun migrate81To82BackfillsDedupesAndCreatesPartialUniqueIndex() {
        val name = "migration-81-82.db"
        createV80(name)
        upgradeTo81(name)
        SQLiteDatabase.openDatabase(
            context.getDatabasePath(name).path, null, SQLiteDatabase.OPEN_READWRITE
        ).use { db ->
            insertRow(db, "bookings", mapOf("id" to 1L, "local_uuid" to "booking-uuid-1"))
            insertRow(db, "bookings", mapOf("id" to 2L, "local_uuid" to "booking-uuid-2"))

            // مكرر حي: الأحدث updated_at يفوز ولو كان version الخاسر أعلى.
            seedNight(db, "night-winner", 1L, "booking-uuid-1", "2026-01-01", updatedAt = 200L)
            seedNight(
                db, "night-loser", 1L, "booking-uuid-1", "2026-01-01",
                updatedAt = 100L, version = 9
            )
            // قبر لنفس المفتاح: يبقى كما هو ولا يدخل dedupe.
            seedNight(
                db, "night-tomb", 1L, "booking-uuid-1", "2026-01-01",
                updatedAt = 50L, deletedAt = 50L
            )
            // تعادل updated_at/version: local_uuid الأصغر يفوز (بلا id).
            seedNight(
                db, "night-tie-b", 2L, "booking-uuid-2", "2026-01-02",
                updatedAt = 300L, version = 2
            )
            seedNight(
                db, "night-tie-a", 2L, "booking-uuid-2", "2026-01-02",
                updatedAt = 300L, version = 2
            )
            // ذاكرة فارغة تُردم من الحجز ثم تُدمج كمكرر حي.
            seedNight(db, "night-backfill-loser", 1L, "", "2026-01-03", updatedAt = 150L)
            seedNight(
                db, "night-backfill-winner", 1L, "booking-uuid-1", "2026-01-03",
                updatedAt = 160L
            )
            // ذاكرة NULL تُردم وتبقى حية وحيدة.
            seedNight(db, "night-backfill-only", 2L, null, "2026-01-04", updatedAt = 170L)
            // بلا مفتاح (حجز غائب محلياً): خارج القيد، لا فقد ولا دمج.
            seedNight(db, "night-nocache-1", 999L, null, "2026-01-05")
            seedNight(db, "night-nocache-2", 998L, "", "2026-01-05")
            // يوم فارغ: خارج القيد ولو تشابهت الذاكرة.
            seedNight(db, "night-noday-1", 1L, "booking-uuid-1", "")
            seedNight(db, "night-noday-2", 1L, "booking-uuid-1", "")
            // ذاكرة بيضاء صرفة (حجز غائب فلا تُردم): داخلة في القيد
            // بلا TRIM في predicate، فيدمج dedupe مكررها الحي.
            seedNight(db, "night-space-winner", 999L, " ", "2026-01-06", updatedAt = 210L)
            seedNight(db, "night-space-loser", 998L, " ", "2026-01-06", updatedAt = 205L)
        }
        try {
            val room = Room.databaseBuilder(context, AppDatabase::class.java, name)
                .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
                .addMigrations(DatabaseModule.MIGRATION_81_82, DatabaseModule.MIGRATION_82_83, DatabaseModule.MIGRATION_83_84, DatabaseModule.MIGRATION_84_85)
                .allowMainThreadQueries().build()
            try {
                val db = room.openHelper.writableDatabase
                assertEquals(85, db.version)

                // الفهرس جزئي فريد فعلاً.
                db.query(
                    "SELECT sql FROM sqlite_master WHERE type='index' " +
                        "AND name='idx_booking_nights_booking_uuid_day'"
                ).use {
                    assertTrue(it.moveToFirst())
                    val sql = it.getString(0)
                    assertTrue(sql, sql.contains("UNIQUE"))
                    assertTrue(sql, sql.contains("WHERE"))
                    assertTrue(sql, sql.contains("deleted_at IS NULL"))
                    // بلا دوال في WHERE: SQLite يمنعها في الفهرس الجزئي.
                    assertTrue(sql, !sql.contains("TRIM(", ignoreCase = true))
                }

                fun nightState(localUuid: String): Pair<String?, Long?> {
                    db.query(
                        "SELECT booking_uuid_cache, deleted_at FROM booking_nights " +
                            "WHERE local_uuid = ?",
                        arrayOf<Any>(localUuid)
                    ).use {
                        assertTrue(localUuid, it.moveToFirst())
                        val cache = if (it.isNull(0)) null else it.getString(0)
                        val deleted = if (it.isNull(1)) null else it.getLong(1)
                        return cache to deleted
                    }
                }

                // حي واحد باقٍ لكل مفتاح، والزائد مدفون لا محذوف صلباً.
                assertEquals(null, nightState("night-winner").second)
                assertTrue(nightState("night-loser").second != null)
                assertEquals(null, nightState("night-tie-a").second)
                assertTrue(nightState("night-tie-b").second != null)
                // القبر الأصلي لم يُمس.
                assertEquals(50L, nightState("night-tomb").second)
                // الردم ثم الدمج: الذاكرة مُلئت والزائد دُفن.
                assertEquals("booking-uuid-1", nightState("night-backfill-loser").first)
                assertTrue(nightState("night-backfill-loser").second != null)
                assertEquals(null, nightState("night-backfill-winner").second)
                assertEquals("booking-uuid-2", nightState("night-backfill-only").first)
                assertEquals(null, nightState("night-backfill-only").second)
                // البيضاء الصرفة: حي واحد باقٍ والزائد مدفون.
                assertEquals(null, nightState("night-space-winner").second)
                assertTrue(nightState("night-space-loser").second != null)
                // بلا مفتاح/بلا يوم: كلها حية باقية.
                for (uuid in listOf(
                    "night-nocache-1", "night-nocache-2", "night-noday-1", "night-noday-2"
                )) {
                    assertEquals(uuid, null, nightState(uuid).second)
                }
                // لا فقد صلب: كل الصفوف المزروعة باقية.
                db.query("SELECT COUNT(*) FROM booking_nights").use {
                    assertTrue(it.moveToFirst())
                    assertEquals(14, it.getInt(0))
                }

                // إدراج مكرر حي لنفس (ذاكرة، يوم) يفشل بالقيد.
                assertTrue(
                    runCatching {
                        insertNightSql(db, "night-dup-live", "booking-uuid-1", "2026-01-01", null)
                    }.isFailure
                )
                // قبر + حي لنفس المفتاح ينجح (جزئي لا كلي).
                insertNightSql(db, "night-extra-tomb", "booking-uuid-1", "2026-01-01", 400L)
                // ذاكرة NULL مكررة خارج القيد تنجح.
                insertNightSql(db, "night-nullcache-a", null, "2026-01-01", null)
                insertNightSql(db, "night-nullcache-b", null, "2026-01-01", null)
            } finally {
                room.close()
            }
        } finally {
            context.deleteDatabase(name)
        }
    }

    @Test
    fun freshInstallIndexIsPartialNotStricter() = runBlocking {
        // تثبيت جديد: Room ينشئ الفهرس من @Index بلا WHERE، والـcallback
        // يستبدله بالجزئي — قبر+حي وصفوف بمفاتيح فارغة يجب أن تنجح،
        // والمكرر الحي وحده يُرفض.
        val room = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .addCallback(DatabaseModule.BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            .allowMainThreadQueries().build()
        try {
            val dao = room.bookingNightsDao()
            fun night(uuid: String, cache: String?, day: String, deletedAt: Long? = null) =
                BookingNightEntity(
                    bookingLocalId = 1L, hotelDayKey = day,
                    nightStart = "s", nightEnd = "e",
                    localUuid = uuid, bookingUuidCache = cache, deletedAt = deletedAt
                )
            dao.insert(night("fresh-live", "booking-uuid-1", "2026-01-01"))
            dao.insert(night("fresh-tomb", "booking-uuid-1", "2026-01-01", deletedAt = 10L))
            dao.insert(night("fresh-empty-cache-a", "", "2026-01-01"))
            dao.insert(night("fresh-empty-cache-b", "", "2026-01-01"))
            dao.insert(night("fresh-empty-day-a", "booking-uuid-1", ""))
            dao.insert(night("fresh-empty-day-b", "booking-uuid-1", ""))
            assertTrue(
                runCatching {
                    dao.insert(night("fresh-dup-live", "booking-uuid-1", "2026-01-01"))
                }.isFailure
            )
            // البيضاء الصرفة داخلة في القيد (بلا TRIM في predicate):
            // مكررها الحي بنفس القيمة حرفياً يُرفض في الذاكرة واليوم.
            dao.insert(night("fresh-space-cache", " ", "2026-01-01"))
            assertTrue(
                runCatching {
                    dao.insert(night("fresh-space-cache-dup", " ", "2026-01-01"))
                }.isFailure
            )
            dao.insert(night("fresh-space-day", "booking-uuid-1", " "))
            assertTrue(
                runCatching {
                    dao.insert(night("fresh-space-day-dup", "booking-uuid-1", " "))
                }.isFailure
            )
        } finally {
            room.close()
        }
    }
}
