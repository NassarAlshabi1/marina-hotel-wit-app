package com.marina.marina.data.remote

import com.google.gson.GsonBuilder
import com.google.gson.JsonNull
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.repository.OutboxRepository
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ✅ (فجوة #10) مسح null الصريح عند التحديث: الحقل الممسوح يصل
 * الخادم مفتاحاً حاضراً بقيمة null (الـWorker يطبّق المفاتيح
 * الحاضرة شاملة null الصريح) بدل حذف Gson له وعودة القيمة القديمة
 * عند السحب التالي — مع استثناءات NOT NULL/الهوية/الحذف، ودون
 * كسر الإدراج (null يُجرَّد عند الإنشاء/الحذف).
 */
class PushWireNullClearTest {

    private fun row(entity: String, op: String, payloadJson: String) = OutboxEntity(
        entity = entity,
        op = op,
        localUuid = "uuid-1",
        payload = payloadJson,
        clientTs = 1_700_000_000_000L,
        idempotencyKey = "${entity}_${op}_uuid-1"
    )

    @Test
    fun explicitNullClearsFieldOnUpdateAndSerializesAsJsonNull() {
        val operation = PushWireContract.buildOperation(
            row(
                "bookings", "update",
                """{"local_uuid":"uuid-1","checkout_date":null,"status":"نشط"}"""
            ),
            deviceId = "device-a"
        )
        assertTrue(operation.data["checkout_date"] is JsonNull)
        // حدود التسلسل الإنتاجية مهيأة serializeNulls (Retrofit في
        // AppModule وOutboxRepository)؛ Gson الافتراضي يحذف null
        // حتى بصيغة JsonNull — وهذا كان كسر فجوة #10 على السلك.
        assertTrue(GsonBuilder().serializeNulls().create().toJson(operation)
            .contains(""""checkout_date":null"""))
    }

    @Test
    fun explicitNullStrippedOnCreateAndDelete() {
        val create = PushWireContract.buildOperation(
            row("bookings", "insert", """{"local_uuid":"uuid-1","checkout_date":null}"""),
            deviceId = "device-a"
        )
        assertFalse(create.data.containsKey("checkout_date"))
        val delete = PushWireContract.buildOperation(
            row("bookings", "delete", """{"local_uuid":"uuid-1","checkout_date":null}"""),
            deviceId = "device-a"
        )
        assertFalse(delete.data.containsKey("checkout_date"))
    }

    @Test
    fun neverClearFieldsStrippedEvenOnUpdate() {
        val priceAdjustment = PushWireContract.buildOperation(
            row("price_adjustments", "update", """{"local_uuid":"uuid-1","hotel_day_key":null}"""),
            deviceId = "device-a"
        )
        assertFalse(priceAdjustment.data.containsKey("hotel_day_key"))

        val booking = PushWireContract.buildOperation(
            row("bookings", "update", """{"local_uuid":"uuid-1","deleted_at":null}"""),
            deviceId = "device-a"
        )
        assertFalse(booking.data.containsKey("deleted_at"))

        val expense = PushWireContract.buildOperation(
            row("expenses", "update", """{"local_uuid":"uuid-1","employee_uuid":null,"related_id":null}"""),
            deviceId = "device-a"
        )
        assertFalse(expense.data.containsKey("employee_uuid"))
        assertFalse(expense.data.containsKey("related_id"))
        assertFalse(expense.data.containsKey("clear_employee_link"))
    }

    @Test
    fun wireMirrorClearedWithLocalField() {
        val operation = PushWireContract.buildOperation(
            row("inventory_items", "update", """{"local_uuid":"uuid-1","current_quantity":null}"""),
            deviceId = "device-a"
        )
        // اسم السلك quantity يحمل المسح الصريح نفسه.
        assertTrue(operation.data["quantity"] is JsonNull)
    }

    @Test
    fun explicitNullFieldsExtractedFromSnapshotObject() {
        data class Snapshot(
            val checkoutDate: String? = null,
            val status: String = "نشط",
            @com.google.gson.annotations.SerializedName("void_reason")
            val voidReason: String? = null
        )
        val nulls = OutboxRepository.explicitNullFields(Snapshot(), setOf("status"))
        assertEquals(setOf("checkoutDate", "void_reason"), nulls.keys)
        assertTrue(nulls.values.all { it is JsonNull })
    }

    @Test
    fun decodePayloadPreservesExplicitNullForCoalescingReserialize() {
        // تكامل #10/#17: دمج حمولة سابقة ثم إعادة تسلسلها بتهيئة
        // الإنتاج serializeNulls يُبقي قصد المسح (الافتراضي يحذفه).
        val decoded = PushWireContract.decodePayload(
            """{"local_uuid":"uuid-1","checkout_date":null}"""
        )
        assertTrue(decoded["checkout_date"] is JsonNull)
        assertTrue(GsonBuilder().serializeNulls().create().toJson(decoded)
            .contains(""""checkout_date":null"""))
    }

    @Test
    fun withdrawDateSentAsYyyyMmDdFromMillisSecondsAndIso() {
        // #22: المحلي ميلي/ثوانٍ؛ السلك yyyy-MM-dd بتوقيت عدن.
        val millis = PushWireContract.buildOperation(
            row(
                "salary_withdrawals", "insert",
                """{"local_uuid":"uuid-1","withdraw_date":1766707200000}"""
            ),
            deviceId = "device-a"
        )
        assertEquals("2025-12-26", millis.data["withdraw_date"])

        val seconds = PushWireContract.buildOperation(
            row(
                "salary_withdrawals", "update",
                """{"local_uuid":"uuid-1","withdraw_date":1766707200}"""
            ),
            deviceId = "device-a"
        )
        assertEquals("2025-12-26", seconds.data["withdraw_date"])

        val iso = PushWireContract.buildOperation(
            row(
                "salary_withdrawals", "update",
                """{"local_uuid":"uuid-1","withdraw_date":"2025-12-26T10:00:00"}"""
            ),
            deviceId = "device-a"
        )
        assertEquals("2025-12-26", iso.data["withdraw_date"])

        // مسح withdraw_date (NOT NULL خادمياً) يُجرَّد لا يُرسل.
        val cleared = PushWireContract.buildOperation(
            row(
                "salary_withdrawals", "update",
                """{"local_uuid":"uuid-1","withdraw_date":null}"""
            ),
            deviceId = "device-a"
        )
        assertFalse(cleared.data.containsKey("withdraw_date"))
    }

    @Test
    fun droppedFieldsParsedFromWorkerResult() {
        val result = GsonBuilder().create().fromJson(
            """{"success":true,"status":"ok","dropped_fields":["foo","bar"]}""",
            WorkerPushResult::class.java
        )
        assertEquals(listOf("foo", "bar"), result.droppedFields)
    }

    @Test
    fun numericIdentityStrippedAndBlacklistCanonicalized() {
        val operation = PushWireContract.buildOperation(
            row(
                "blacklist_entries", "update",
                """{"id":42,"server_id":7,"local_uuid":"uuid-1","name":"نزيل"}"""
            ),
            deviceId = "device-a"
        )
        assertEquals("blacklist", operation.entity)
        assertFalse(operation.data.containsKey("id"))
        assertFalse(operation.data.containsKey("server_id"))
        assertEquals("uuid-1", operation.data["local_uuid"])
    }
}
