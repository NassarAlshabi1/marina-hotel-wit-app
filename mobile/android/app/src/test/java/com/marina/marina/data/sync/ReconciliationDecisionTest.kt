package com.marina.marina.data.sync

import com.marina.marina.data.remote.PushWireContract
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * P0-15: Reconciliation decision logic tests.
 *
 * These tests verify the core decision matrix used when the server rejects
 * a push with validation_error or conflict. The decision is based on vector
 * clock comparison between local payload and server record:
 * - LOCAL_ADOPT: local vector clock dominates server -> re-push with bumped VC
 * - SERVER_ADOPT: server vector clock dominates local -> adopt server version
 * - MANUAL: concurrent (neither dominates) or unparseable -> manual review
 */
class ReconciliationDecisionTest {

    private val EMPTY_VC = "{}"

    @Test
    fun testLocalDominatesServer_LocalAdopt() {
        // Local has higher counter for devA, server has lower
        val localVc = "{\"devA\":3,\"devB\":1}"
        val serverVc = "{\"devA\":2,\"devB\":1}"

        assertTrue("local should dominate server", VectorClock.dominates(localVc, serverVc))
        assertFalse("server should not dominate local", VectorClock.dominates(serverVc, localVc))
        assertFalse("should not be concurrent", VectorClock.isConcurrent(localVc, serverVc))
    }

    @Test
    fun testServerDominatesLocal_ServerAdopt() {
        // Server has higher counter for devA
        val localVc = "{\"devA\":2,\"devB\":1}"
        val serverVc = "{\"devA\":3,\"devB\":1}"

        assertFalse("local should not dominate server", VectorClock.dominates(localVc, serverVc))
        assertTrue("server should dominate local", VectorClock.dominates(serverVc, localVc))
        assertFalse("should not be concurrent", VectorClock.isConcurrent(localVc, serverVc))
    }

    @Test
    fun testConcurrentEdits_Manual() {
        // Each device has a counter the other doesn't have
        val localVc = "{\"devA\":2,\"devB\":1}"
        val serverVc = "{\"devA\":1,\"devB\":2}"

        assertFalse("local should not dominate", VectorClock.dominates(localVc, serverVc))
        assertFalse("server should not dominate", VectorClock.dominates(serverVc, localVc))
        assertTrue("should be concurrent", VectorClock.isConcurrent(localVc, serverVc))
    }

    @Test
    fun testEqualClocks_ManualSafeDefault() {
        val localVc = "{\"devA\":2,\"devB\":1}"
        val serverVc = "{\"devA\":2,\"devB\":1}"

        assertFalse("local should not dominate equal", VectorClock.dominates(localVc, serverVc))
        assertFalse("server should not dominate equal", VectorClock.dominates(serverVc, localVc))
        assertFalse("equal clocks are not concurrent", VectorClock.isConcurrent(localVc, serverVc))
    }

    @Test
    fun testEmptyLocalClockWithServerData_ServerAdopt() {
        val localVc = EMPTY_VC
        val serverVc = "{\"devA\":1}"

        assertFalse(VectorClock.dominates(localVc, serverVc))
        assertTrue(VectorClock.dominates(serverVc, localVc))
        assertFalse(VectorClock.isConcurrent(localVc, serverVc))
    }

    @Test
    fun testLocalClockWithEmptyServer_LocalAdopt() {
        val localVc = "{\"devA\":1}"
        val serverVc = EMPTY_VC

        assertTrue(VectorClock.dominates(localVc, serverVc))
        assertFalse(VectorClock.dominates(serverVc, localVc))
        assertFalse(VectorClock.isConcurrent(localVc, serverVc))
    }

    @Test
    fun testBothEmpty_Manual() {
        val localVc = EMPTY_VC
        val serverVc = EMPTY_VC

        assertFalse(VectorClock.dominates(localVc, serverVc))
        assertFalse(VectorClock.dominates(serverVc, localVc))
        assertFalse(VectorClock.isConcurrent(localVc, serverVc))
    }

    @Test
    fun testMalformedLocalClockDegradesGracefully() {
        // Malformed JSON degrades to empty clock
        val localVc = "not-json"
        val serverVc = "{\"devA\":1}"

        // VectorClock.dominates parses both, malformed becomes empty
        assertFalse(VectorClock.dominates(localVc, serverVc))
        assertTrue(VectorClock.dominates(serverVc, localVc))
    }

    @Test
    fun testZeroedLocalClockAdoptsServerAutomatically() {
        // ساعة محلية مصفّرة: اعتماد الخادم حتى لو الطابع المحلي أحدث.
        assertEquals(
            ReconciliationAction.SERVER_ADOPT,
            SyncReconciliation.decide(
                localLastModifiedSec = 2_000L,
                localVersion = 9,
                remoteLastModifiedSec = 1_000L,
                remoteVersion = 2,
                localVectorClock = "{\"cf_dev\":1}",
                remoteVectorClock = "{\"dartA\":5,\"dartB\":2}"
            )
        )
    }

    @Test
    fun testDecodePayloadExtractsVectorClock() {
        val payload = mapOf(
            "local_uuid" to "test-uuid",
            "vector_clock" to "{\"devA\":2}",
            "amount" to 100.0
        )
        val json = com.google.gson.Gson().toJson(payload)
        val decoded = PushWireContract.decodePayload(json)

        assertEquals("test-uuid", decoded["local_uuid"])
        assertEquals("{\"devA\":2}", decoded["vector_clock"])
        // الرقم الصحيح يعود Long لا Double (SyncJsonValues بلا فقدان دقة).
        assertEquals(100.0, (decoded["amount"] as Number).toDouble(), 0.0)
    }

    @Test
    fun testDecodePayloadHandlesMissingVectorClock() {
        val payload = mapOf(
            "local_uuid" to "test-uuid",
            "amount" to 100.0
        )
        val json = com.google.gson.Gson().toJson(payload)
        val decoded = PushWireContract.decodePayload(json)

        assertEquals("test-uuid", decoded["local_uuid"])
        assertTrue(decoded["vector_clock"] is String) // defaults to "{}"
        assertEquals("{}", decoded["vector_clock"])
    }
}
