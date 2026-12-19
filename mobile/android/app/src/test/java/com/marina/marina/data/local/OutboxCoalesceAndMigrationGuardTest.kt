package com.marina.marina.data.local

import android.content.Context
import androidx.room.Room
import androidx.sqlite.db.SupportSQLiteDatabase
import androidx.sqlite.db.SupportSQLiteOpenHelper
import androidx.sqlite.db.framework.FrameworkSQLiteOpenHelperFactory
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.di.DatabaseModule
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * تجميع outbox بلا تغيير دلالة/ترتيب، وإضافة عمود ترحيل محروسة
 * ضد إعادة التشغيل (عمود موجود لا يعلق الترقية للأبد).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OutboxCoalesceAndMigrationGuardTest {

    private val context = ApplicationProvider.getApplicationContext<Context>()

    private fun row(op: String, clientTs: Long) = OutboxEntity(
        entity = "rooms",
        op = op,
        localUuid = "room-uuid-1",
        payload = """{"name":"x"}""",
        clientTs = clientTs,
        idempotencyKey = "key-$op-$clientTs"
    )

    @Test
    fun coalesceKeepsUpdateSemanticsAndOriginalOrder() = runBlocking {
        val db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        try {
            val dao = db.outboxDao()
            val parentId = dao.insert(row("update", clientTs = 1_000L))
            // ابن أُدرج بعد الأب: تجميع الأب لاحقاً لا يعيد ترتيبه خلفه.
            dao.insert(
                row("insert", clientTs = 2_000L).copy(
                    entity = "booking_nights",
                    localUuid = "night-uuid-1"
                )
            )
            // تحديث ثم «إنشاء» يبقى تحديثاً (لا اصطدام create خادمياً).
            val coalesced = dao.coalescePending(
                entity = "rooms",
                localUuid = "room-uuid-1",
                op = "insert",
                payload = """{"name":"y"}""",
                clientTs = 3_000L
            )
            assertEquals(parentId, coalesced)
            val pending = dao.getPendingPrimary().first()
            assertEquals("rooms", pending.first().entity)
            assertEquals("update", pending.first().op)
            assertEquals(1_000L, pending.first().clientTs)
        } finally {
            db.close()
        }
    }

    @Test
    fun coalesceDeleteThenUpdateBecomesUpdate() = runBlocking {
        val db = Room.inMemoryDatabaseBuilder(context, AppDatabase::class.java)
            .allowMainThreadQueries()
            .build()
        try {
            val dao = db.outboxDao()
            dao.insert(row("delete", clientTs = 1_000L))
            dao.coalescePending(
                entity = "rooms",
                localUuid = "room-uuid-1",
                op = "update",
                payload = """{"name":"y"}""",
                clientTs = 2_000L
            )
            assertEquals("update", dao.getPendingPrimary().first().single().op)
        } finally {
            db.close()
        }
    }

    @Test
    fun addColumnIfMissingIsIdempotent() {
        val name = "migration-guard-test.db"
        context.deleteDatabase(name)
        val helper = FrameworkSQLiteOpenHelperFactory().create(
            SupportSQLiteOpenHelper.Configuration.builder(context).name(name)
                .callback(object : SupportSQLiteOpenHelper.Callback(1) {
                    override fun onCreate(db: SupportSQLiteDatabase) {
                        db.execSQL("CREATE TABLE t (id INTEGER PRIMARY KEY)")
                    }

                    override fun onUpgrade(
                        db: SupportSQLiteDatabase,
                        oldVersion: Int,
                        newVersion: Int
                    ) = Unit
                }).build()
        )
        try {
            val db = helper.writableDatabase
            DatabaseModule.addColumnIfMissing(db, "t", "extra", "TEXT")
            // إعادة تشغيل الترحيل بعد فشل لاحق لا تفشل بـduplicate column.
            DatabaseModule.addColumnIfMissing(db, "t", "extra", "TEXT")
            val columns = db.query("PRAGMA table_info(t)").use { cursor ->
                val names = mutableListOf<String>()
                val index = cursor.getColumnIndex("name")
                while (cursor.moveToNext()) names += cursor.getString(index)
                names
            }
            assertEquals(listOf("id", "extra"), columns)
        } finally {
            helper.close()
            context.deleteDatabase(name)
        }
    }
}
