package com.marina.marina.data.remote

import com.google.gson.JsonNull
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.sync.SyncJsonValues
import java.math.BigDecimal
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * اختبارات بنود أخطاء المزامنة الخفية في العميل (2026-12-19):
 * idempotency لكل حمولة، حمولة تالفة لا عملية فارغة، عابر خادمي
 * لا يُدفن، حقول مسقطة تُعتمد، دقة أرقام/null صريح، مضيف عام،
 * لا تسجيل جهاز في اختبار، ودور مميّز لنطاق السحب.
 */
class SyncHiddenErrorsClientTest {

    private fun row(
        payload: String,
        clientTs: Long = 1_700_000_000_000L,
        idempotencyKey: String? = "rooms_update_uuid-1"
    ) = OutboxEntity(
        entity = "rooms",
        op = "update",
        localUuid = "uuid-1",
        payload = payload,
        clientTs = clientTs,
        idempotencyKey = idempotencyKey
    )

    @Test
    fun `legacy idempotency key differs per payload and is stable on retry`() {
        val first = row("""{"name":"أ"}""")
        val second = row("""{"name":"ب"}""", clientTs = 1_700_000_060_000L)
        assertNotEquals(
            PushWireContract.idempotencyKeyFor(first),
            PushWireContract.idempotencyKeyFor(second)
        )
        assertEquals(
            PushWireContract.idempotencyKeyFor(first),
            PushWireContract.idempotencyKeyFor(first.copy())
        )
        assertNotEquals(
            "rooms_update_uuid-1",
            PushWireContract.idempotencyKeyFor(first)
        )
    }

    @Test
    fun `stored random idempotency key is preserved`() {
        val stored = row("""{"name":"أ"}""", idempotencyKey = "rooms_update_uuid-1:random")
        assertEquals(
            "rooms_update_uuid-1:random",
            PushWireContract.idempotencyKeyFor(stored)
        )
    }

    @Test
    fun `corrupt outbox payload throws instead of near-empty operation`() {
        for (bad in listOf("", "   ", "{not json", "[1,2]", "\"text\"", "42")) {
            assertThrows(SyncJsonValues.PayloadCorruptException::class.java) {
                PushWireContract.decodePayload(bad)
            }
        }
    }

    @Test
    fun `transient server failures never count toward burial`() {
        for (status in listOf(null, 400, 401, 403, 404, 405, 408, 409, 422, 429, 500, 503)) {
            assertFalse(
                "HTTP $status must not be countable",
                PushFailureException.isCountableHttpStatus(status)
            )
            assertTrue(PushFailureException(status, "x").isTransient)
        }
        assertTrue(PushFailureException.isCountableHttpStatus(200))
        assertTrue(OutboxRepository.isTransientOpStatus("internal_error"))
        assertTrue(OutboxRepository.isTransientOpStatus(null))
        assertTrue(OutboxRepository.isTransientOpStatus("unknown_status"))
        assertFalse(OutboxRepository.isTransientOpStatus("validation_error"))
        assertFalse(OutboxRepository.isTransientOpStatus("conflict"))
    }

    @Test
    fun `dropped fields alone require server record adoption`() {
        val result = WorkerPushResult(
            idempotencyKey = "k",
            success = true,
            entity = "rooms",
            entityId = "uuid-1",
            error = null,
            skipped = false,
            status = "applied",
            droppedFields = listOf("nonexistent_field")
        )
        assertTrue(OutboxRepository.needsServerWinnerAdoption(result))
        assertTrue(OutboxRepository.isSupersededOutcome(result))
    }

    @Test
    fun `internal control key dropped alone is clean applied`() {
        // إسقاط علامة التحكم الداخلية وحده: لا اعتماد فائز، ولا
        // يُحسب متجاوزاً — تطبيق نظيف.
        val result = WorkerPushResult(
            idempotencyKey = "k",
            success = true,
            entity = "booking_nights",
            entityId = "night-1",
            error = null,
            skipped = false,
            status = "applied",
            droppedFields = listOf("__upload_booking_totals")
        )
        assertFalse(OutboxRepository.needsServerWinnerAdoption(result))
        assertFalse(OutboxRepository.isSupersededOutcome(result))
    }

    @Test
    fun `wire map preserves explicit null and integer precision beyond 2^53`() {
        val type = object : TypeToken<Map<String, Any>>() {}.type
        val map: Map<String, Any> = workerWireGson().fromJson(
            """{"cleared":null,"big":9007199254740993,"money":767000,"ratio":1.5}""",
            type
        )
        assertTrue(map.containsKey("cleared"))
        assertEquals(JsonNull.INSTANCE, map["cleared"])
        assertEquals(9007199254740993L, map["big"])
        assertEquals(767000L, map["money"])
        assertEquals(BigDecimal("1.5"), map["ratio"])
    }

    @Test
    fun `public hostname validation rejects internal and ip hosts`() {
        assertTrue(WorkerEndpoints.isValidPublicHostname("sync.natak.com"))
        assertTrue(WorkerEndpoints.isValidPublicHostname("example.com"))
        assertFalse(WorkerEndpoints.isValidPublicHostname("localhost"))
        assertFalse(WorkerEndpoints.isValidPublicHostname("127.0.0.1"))
        assertFalse(WorkerEndpoints.isValidPublicHostname("192.168.1.10"))
        assertFalse(WorkerEndpoints.isValidPublicHostname("server.local"))
        assertFalse(WorkerEndpoints.isValidPublicHostname("server.internal"))
        assertFalse(WorkerEndpoints.isValidPublicHostname("-bad.example.com"))
        assertFalse(WorkerEndpoints.isValidPublicHostname("bad_.example.com"))
        assertFalse(WorkerEndpoints.isValidPublicHostname("example"))
    }

    @Test
    fun `test runtime detection blocks device registration in robolectric`() {
        assertTrue(
            CloudflareSyncService.isTestRuntime(
                fingerprint = "robolectric",
                model = "sdk",
                robolectricPresent = false
            )
        )
        assertTrue(
            CloudflareSyncService.isTestRuntime(
                fingerprint = "samsung/a54",
                model = "SM-A546E",
                robolectricPresent = true
            )
        )
        assertFalse(
            CloudflareSyncService.isTestRuntime(
                fingerprint = "samsung/a54",
                model = "SM-A546E",
                robolectricPresent = false
            )
        )
    }

    @Test
    fun `privileged pull scope roles are explicit`() {
        assertEquals(true, CloudflareSyncService.isPrivilegedRole("admin"))
        assertEquals(true, CloudflareSyncService.isPrivilegedRole("manager"))
        assertEquals(true, CloudflareSyncService.isPrivilegedRole("supervisor"))
        assertEquals(false, CloudflareSyncService.isPrivilegedRole("reception"))
        assertEquals(null, CloudflareSyncService.isPrivilegedRole(null))
        assertEquals(null, CloudflareSyncService.isPrivilegedRole(""))
    }
}
