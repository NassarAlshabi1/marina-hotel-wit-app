package com.marina.marina.presentation.dashboard

import com.marina.marina.domain.model.PullOutcome
import com.marina.marina.domain.model.PushOutcome
import com.marina.marina.domain.model.SyncUiState
import com.marina.marina.domain.repository.SyncRepository
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class DashboardDirectionalSyncTest {
    private class FakeSync(
        var undelivered: Int = 0,
        var result: Int = 4,
        var deadLetters: Int = 0,
        var pushOutcome: PushOutcome? = null,
        var pullOutcome: PullOutcome? = null
    ) : SyncRepository {
        override val syncState = MutableStateFlow(SyncUiState())
        var pushes = 0
        var pulls = 0
        override fun pendingCount() = flowOf(0) // stale/insufficient pending-only badge
        override fun undeliveredCount() = flowOf(undelivered)
        override fun deadLetterCount() = flowOf(deadLetters)
        override suspend fun pushOnly(silent: Boolean): Int { pushes++; return result }
        override suspend fun pullOnly(silent: Boolean): Int { pulls++; return result }
        override suspend fun pushOnlyOutcome(onAccepted: () -> Unit, silent: Boolean): PushOutcome {
            pushes++
            val outcome = pushOutcome ?: PushOutcome(appliedCount = result)
            if (!outcome.busy) onAccepted()
            return outcome
        }
        override suspend fun pullOnlyOutcome(onAccepted: () -> Unit, silent: Boolean): PullOutcome {
            pulls++
            val outcome = pullOutcome ?: PullOutcome(pulledCount = result)
            if (!outcome.busy) onAccepted()
            return outcome
        }
        override suspend fun fullPull(): Int = error("Must not reset the pull cursor")
        override suspend fun syncNow(silent: Boolean): SyncUiState = error("Must not combine directions")
    }

    @Test fun localUndeliveredRowsBlockPullEvenWhenPendingBadgeIsZero() = runTest {
        val sync = FakeSync(undelivered = 3)
        assertTrue(runDashboardDirectionalSync(sync, false) is DashboardEvent.Error)
        assertEquals(0, sync.pulls)
        assertEquals(0, sync.pushes)
    }

    @Test fun pushAndPullRemainSeparateAndReportActualCounts() = runTest {
        val sync = FakeSync(undelivered = 3, deadLetters = 2)
        // الرفع يُبلّغ الباقي غير المسلَّم وdead-letter منفصلين بجانب النجاح.
        assertEquals(
            DashboardEvent.SyncCompleted(4, 0, remainingCount = 3, isPush = true, deadLetterCount = 2),
            runDashboardDirectionalSync(sync, true)
        )
        sync.undelivered = 0
        assertEquals(DashboardEvent.SyncCompleted(0, 4), runDashboardDirectionalSync(sync, false))
        assertEquals(1, sync.pushes)
        assertEquals(1, sync.pulls)
    }

    @Test fun zeroPendingPushReportsExplicitlyAndStillChecksDeadLetters() = runTest {
        val sync = FakeSync(
            undelivered = 0, deadLetters = 1,
            pushOutcome = PushOutcome()
        )
        assertEquals(
            DashboardEvent.SyncCompleted(0, 0, remainingCount = 0, isPush = true, deadLetterCount = 1),
            runDashboardDirectionalSync(sync, true)
        )
        assertEquals(1, sync.pushes)
        val message = dashboardSyncMessage(
            DashboardEvent.SyncCompleted(0, 0, isPush = true, deadLetterCount = 1),
            canOpenConflicts = false
        )
        assertTrue(message.text.contains("لا تغييرات معلّقة"))
        assertTrue(message.text.contains("أبلغ المدير"))
        assertTrue(message.isWarning)
    }

    @Test fun transientNetworkFailureIsNamedFailureNeverZeroSuccess() = runTest {
        val sync = FakeSync(
            undelivered = 5,
            pushOutcome = PushOutcome(
                transientFailure = true,
                failureMessage = "فشل الرفع: تعذر الاتصال بالخادم (شبكة) — بقيت التغييرات معلّقة"
            )
        )
        val event = runDashboardDirectionalSync(sync, true)
        assertTrue(event is DashboardEvent.SyncFailed)
        assertTrue((event as DashboardEvent.SyncFailed).message.contains("شبكة"))
    }

    @Test fun supersededRowsAreNotCountedAsPushed() = runTest {
        val sync = FakeSync(
            undelivered = 0,
            pushOutcome = PushOutcome(appliedCount = 1, supersededCount = 3)
        )
        val event = runDashboardDirectionalSync(sync, true)
        assertEquals(
            DashboardEvent.SyncCompleted(
                1, 0, remainingCount = 0, isPush = true, supersededCount = 3
            ),
            event
        )
        val message = dashboardSyncMessage(event, canOpenConflicts = true)
        assertTrue(message.text.contains("تم رفع 1"))
        assertTrue(message.text.contains("3 لم تُطبَّق"))
        assertTrue(message.isWarning)
    }

    @Test fun partialTransientPushWarnsAndReportsRemainingAsNotYetPushed() = runTest {
        val sync = FakeSync(
            undelivered = 2,
            pushOutcome = PushOutcome(appliedCount = 2, transientFailure = true)
        )
        val event = runDashboardDirectionalSync(sync, true)
        assertTrue(event is DashboardEvent.SyncCompleted)
        val message = dashboardSyncMessage(event, canOpenConflicts = true)
        assertTrue(message.text.contains("تعذر رفع الباقي"))
        assertTrue(message.text.contains("تبقّى 2 لم تُرفع بعد"))
        assertTrue(message.isWarning)
    }

    @Test fun busyOutcomeUsesFixedMessageAndNeverFiresAccepted() = runTest {
        // lastMessage نجاح قديم لا يجوز أن يظهر كسبب فشل (#6).
        val sync = FakeSync(
            pushOutcome = PushOutcome(busy = true),
            pullOutcome = PullOutcome(busy = true)
        )
        sync.syncState.value = SyncUiState(lastMessage = "تم رفع 9 تغيير")
        var accepted = 0
        val pushEvent = runDashboardDirectionalSync(sync, true) { accepted++ }
        assertEquals(DashboardEvent.Error(DASHBOARD_SYNC_BUSY_MESSAGE), pushEvent)
        val pullEvent = runDashboardDirectionalSync(sync, false) { accepted++ }
        assertEquals(DashboardEvent.Error(DASHBOARD_SYNC_BUSY_MESSAGE), pullEvent)
        assertEquals(0, accepted)
    }

    @Test fun acceptedCallbackFiresOnlyForAcceptedDirection() = runTest {
        val sync = FakeSync()
        var accepted = 0
        runDashboardDirectionalSync(sync, true) { accepted++ }
        assertEquals(1, accepted)
    }

    @Test fun failureAndBusyResultsNeverBecomeSuccess() = runTest {
        val sync = FakeSync(
            pushOutcome = PushOutcome(failureMessage = "تعذر الرفع")
        )
        assertTrue(runDashboardDirectionalSync(sync, true) is DashboardEvent.SyncFailed)
        sync.syncState.value = SyncUiState(isSyncing = true)
        assertTrue(runDashboardDirectionalSync(sync, false) is DashboardEvent.Error)
        assertEquals(0, sync.pulls)
    }
}
