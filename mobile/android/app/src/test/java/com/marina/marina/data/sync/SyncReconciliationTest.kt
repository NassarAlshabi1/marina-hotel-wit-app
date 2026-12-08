package com.marina.marina.data.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * مصفوفة قرار التسوية عند الرفض الدائم — P0.5 من
 * PLAN_SYNC_FIELDS_CALCULATIONS.md §3-DoD:
 * LOCAL_ADOPT (المحلي أحدث بالطابع ثم النسخة ثم هيمنة ساعة المتجهة)،
 * SERVER_ADOPT (عكسها)، MANUAL (تعارض متزامن أو بيانات ناقصة).
 */
class SyncReconciliationTest {

    @Test
    fun localNewerStampWinsLocalAdopt() {
        assertEquals(
            ReconciliationAction.LOCAL_ADOPT,
            SyncReconciliation.decide(localLastModifiedSec = 1000, localVersion = 1, remoteLastModifiedSec = 900, remoteVersion = 1)
        )
    }

    @Test
    fun serverNewerStampWinsServerAdopt() {
        assertEquals(
            ReconciliationAction.SERVER_ADOPT,
            SyncReconciliation.decide(localLastModifiedSec = 900, localVersion = 1, remoteLastModifiedSec = 1000, remoteVersion = 1)
        )
    }

    @Test
    fun equalStampsFallToVersionTiebreak() {
        assertEquals(
            ReconciliationAction.LOCAL_ADOPT,
            SyncReconciliation.decide(1000, 2, 1000, 1)
        )
        assertEquals(
            ReconciliationAction.SERVER_ADOPT,
            SyncReconciliation.decide(1000, 1, 1000, 2)
        )
    }

    @Test
    fun equalStampsAndVersionsFallToVectorClockDominance() {
        val local = """{"devA":3,"devB":1}"""
        val server = """{"devA":2,"devB":1}"""
        assertEquals(
            ReconciliationAction.LOCAL_ADOPT,
            SyncReconciliation.decide(1000, 1, 1000, 1, local, server)
        )
        assertEquals(
            ReconciliationAction.SERVER_ADOPT,
            SyncReconciliation.decide(1000, 1, 1000, 1, server, local)
        )
    }

    @Test
    fun concurrentHistoriesAndMissingDataAreManual() {
        val concurrentLocal = """{"devA":1}"""
        val concurrentServer = """{"devB":1}"""
        assertEquals(
            ReconciliationAction.MANUAL,
            SyncReconciliation.decide(1000, 1, 1000, 1, concurrentLocal, concurrentServer)
        )
        assertEquals(
            ReconciliationAction.MANUAL,
            SyncReconciliation.decide(1000, 1, 1000, 1)
        )
        assertEquals(
            ReconciliationAction.MANUAL,
            SyncReconciliation.decide(null, 1, 900, 1)
        )
        assertEquals(
            ReconciliationAction.MANUAL,
            SyncReconciliation.decide(1000, 1, null, 1)
        )
    }

    @Test
    fun bumpVectorClockIncrementsDeviceAndReconciliationCounters() {
        val bumped = SyncReconciliation.bumpVectorClock("""{"devA":2}""", "devA")
        assertTrue(bumped.contains("\"devA\":3"))
        assertTrue(bumped.contains("\"reconciliation\":1"))

        val twice = SyncReconciliation.bumpVectorClock(bumped, "devA")
        assertTrue(twice.contains("\"reconciliation\":2"))
        assertEquals(2, SyncReconciliation.reconciliationBumps(twice))
    }

    @Test
    fun reconciliationBumpsHandlesMissingOrCorruptClocks() {
        assertEquals(0, SyncReconciliation.reconciliationBumps(null))
        assertEquals(0, SyncReconciliation.reconciliationBumps(""))
        assertEquals(0, SyncReconciliation.reconciliationBumps("not-json"))
        assertEquals(0, SyncReconciliation.reconciliationBumps("{}"))
    }
}
