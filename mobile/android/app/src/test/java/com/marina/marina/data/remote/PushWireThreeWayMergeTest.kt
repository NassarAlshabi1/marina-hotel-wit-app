package com.marina.marina.data.remote

import com.google.gson.Gson
import com.marina.marina.data.local.entity.OutboxEntity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * ✅ الدمج الثلاثي (2026-12-16): لقطة base المحفوظة داخل حمولة
 * outbox بمفتاح محجوز تخرج إلى حقل `base` في عملية الدفع — مطبَّعة
 * بصيغة السلك، للتحديث فقط، ولا تتسرب داخل data أبداً.
 */
class PushWireThreeWayMergeTest {

    private val gson = Gson()

    private fun outboxRow(
        entity: String = "rooms",
        op: String = "update",
        payload: Map<String, Any>
    ) = OutboxEntity(
        entity = entity,
        op = op,
        localUuid = "uuid-1",
        payload = gson.toJson(payload),
        clientTs = 1_700_000_000_000L,
        idempotencyKey = "rooms_update_uuid-1"
    )

    @Test
    fun `base snapshot is extracted to the operation and never leaks into data`() {
        val operation = PushWireContract.buildOperation(
            outboxRow(
                payload = mapOf(
                    "local_uuid" to "uuid-1",
                    "price" to 250,
                    "status" to "available",
                    PushWireContract.BASE_PAYLOAD_KEY to mapOf(
                        "local_uuid" to "uuid-1",
                        "price" to 100,
                        "status" to "available"
                    )
                )
            ),
            deviceId = "device-A"
        )
        assertEquals(250.0, (operation.data["price"] as Number).toDouble(), 0.0)
        assertFalse(operation.data.containsKey(PushWireContract.BASE_PAYLOAD_KEY))
        assertEquals(100.0, (operation.base!!["price"] as Number).toDouble(), 0.0)
        assertEquals("available", operation.base!!["status"])
    }

    @Test
    fun `base is wire-normalized like the payload (snake_case, bool to int, aliases)`() {
        val operation = PushWireContract.buildOperation(
            outboxRow(
                entity = "inventory_items",
                payload = mapOf(
                    "local_uuid" to "uuid-1",
                    "currentQuantity" to 7,
                    PushWireContract.BASE_PAYLOAD_KEY to mapOf(
                        "currentQuantity" to 10,
                        "isActive" to true
                    )
                )
            ),
            deviceId = "device-A"
        )
        // مرآة الاسم المحلي → عمود D1 في الطرفين حتى تصح المقارنة.
        assertEquals(7.0, (operation.data["quantity"] as Number).toDouble(), 0.0)
        assertEquals(10.0, (operation.base!!["quantity"] as Number).toDouble(), 0.0)
        assertEquals(1, operation.base!!["is_active"])
        assertFalse(operation.base!!.containsKey("current_quantity"))
    }

    @Test
    fun `computed booking fields and numeric identity are stripped from base`() {
        val operation = PushWireContract.buildOperation(
            outboxRow(
                entity = "bookings",
                payload = mapOf(
                    "local_uuid" to "uuid-1",
                    "guest_name" to "new",
                    PushWireContract.BASE_PAYLOAD_KEY to mapOf(
                        "id" to 42,
                        "server_id" to 9,
                        "guest_name" to "old",
                        "total_paid_cached" to 5000
                    )
                )
            ),
            deviceId = "device-A"
        )
        assertEquals("old", operation.base!!["guest_name"])
        assertFalse(operation.base!!.containsKey("id"))
        assertFalse(operation.base!!.containsKey("server_id"))
        assertFalse(operation.base!!.containsKey("total_paid_cached"))
    }

    @Test
    fun `no base in payload means null base (legacy LWW contract)`() {
        val operation = PushWireContract.buildOperation(
            outboxRow(payload = mapOf("local_uuid" to "uuid-1", "price" to 250)),
            deviceId = "device-A"
        )
        assertNull(operation.base)
    }

    @Test
    fun `base is dropped for create and delete operations`() {
        val payload = mapOf(
            "local_uuid" to "uuid-1",
            "price" to 250,
            PushWireContract.BASE_PAYLOAD_KEY to mapOf("price" to 100)
        )
        val create = PushWireContract.buildOperation(
            outboxRow(op = "insert", payload = payload), deviceId = "device-A"
        )
        val delete = PushWireContract.buildOperation(
            outboxRow(op = "delete", payload = payload), deviceId = "device-A"
        )
        assertNull(create.base)
        assertNull(delete.base)
        assertFalse(create.data.containsKey(PushWireContract.BASE_PAYLOAD_KEY))
        assertFalse(delete.data.containsKey(PushWireContract.BASE_PAYLOAD_KEY))
    }

    @Test
    fun `wire gson omits absent base and deviceId but keeps explicit data nulls`() {
        // دفعة غرفة 103 (2026-12-19): serializeNulls أخرج "base":null
        // فرفضها Worker ودُفنت. الغائب يُحذف، ومسح data يبقى.
        val create = WorkerPushOperation(
            idempotencyKey = "payments_insert_pay-1",
            entity = "payments",
            operation = "create",
            data = mapOf(
                "local_uuid" to "pay-1",
                "amount" to 12250,
                "notes" to com.google.gson.JsonNull.INSTANCE
            ),
            vectorClock = "{}",
            updatedAt = 1_700_000_000L,
            deviceId = null,
            base = null
        )
        val json = workerWireGson().toJson(WorkerPushRequest(listOf(create)))
        assertFalse(json.contains("\"base\""))
        assertFalse(json.contains("\"deviceId\""))
        assertFalse(json.contains("null,\"base\""))
        org.junit.Assert.assertTrue(json.contains("\"notes\":null"))
    }

    @Test
    fun `wire gson keeps present base object`() {
        val update = PushWireContract.buildOperation(
            outboxRow(
                payload = mapOf(
                    "local_uuid" to "uuid-1",
                    "price" to 250,
                    PushWireContract.BASE_PAYLOAD_KEY to mapOf("price" to 100)
                )
            ),
            deviceId = "device-A"
        )
        val json = workerWireGson().toJson(WorkerPushRequest(listOf(update)))
        org.junit.Assert.assertTrue(json.contains("\"base\":{"))
        org.junit.Assert.assertTrue(json.contains("\"deviceId\":\"device-A\""))
    }
}
