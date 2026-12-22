package com.marina.marina.presentation.aichat

import com.marina.marina.domain.model.AiAssistantResult
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.repository.AiAssistantRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.usecase.ai.ChatWithAssistantUseCase
import com.marina.marina.domain.usecase.ai.ConfirmAiPlanUseCase
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * مساعد Cloudflare AI: خطة الكتابة تبقى معلّقة حتى تأكيد صريح،
 * والتأكيد للمدير (admin/manager) فقط، ولا تنفيذ مزدوج بعد
 * النجاح أو الإلغاء — نظير عقد Dart/الـWorker.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class AIChatViewModelTest {

    private val dispatcher = StandardTestDispatcher()

    private class FakeRepository : AiAssistantRepository {
        var askCount = 0
        var confirmCount = 0
        var lastConfirmedPlan: String? = null
        var confirmFails = false

        override suspend fun ask(prompt: String): Result<AiAssistantResult> {
            askCount++
            return Result.success(
                AiAssistantResult(
                    answer = "سأسجل دفعة. راجع التفاصيل ثم أكد التنفيذ.",
                    planJson = """{"kind":"record_payment","amount":50000}""",
                    requiresConfirmation = true
                )
            )
        }

        override suspend fun confirm(planJson: String): Result<AiAssistantResult> {
            confirmCount++
            lastConfirmedPlan = planJson
            return if (confirmFails) {
                Result.failure(IllegalStateException("صلاحية المدير مطلوبة لهذا الإجراء"))
            } else {
                Result.success(AiAssistantResult(answer = "تم تسجيل الدفعة."))
            }
        }
    }

    @Before
    fun setUp() {
        Dispatchers.setMain(dispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    private fun viewModel(
        repository: FakeRepository,
        userType: String
    ): AIChatViewModel {
        val session = UserSessionManager()
        session.startSession(
            AuthUser(id = 1, username = "u", userType = userType, cloudUserId = "u-1")
        )
        return AIChatViewModel(
            ChatWithAssistantUseCase(repository),
            ConfirmAiPlanUseCase(repository),
            session
        )
    }

    @Test
    fun `write plan stays pending until manager confirms exactly once`() = runTest(dispatcher) {
        val repository = FakeRepository()
        val vm = viewModel(repository, "manager")

        vm.send("سجل دفعة 50 ألف للغرفة 101")
        advanceUntilIdle()

        val pending = vm.state.value.messages.last()
        assertTrue(pending.planJson != null)
        assertEquals(0, repository.confirmCount)

        vm.confirmPlan(pending.id)
        advanceUntilIdle()

        assertEquals(1, repository.confirmCount)
        assertEquals(pending.planJson, repository.lastConfirmedPlan)
        val executed = vm.state.value.messages.last()
        assertNull(executed.planJson)
        assertTrue(executed.executed)
        assertTrue(executed.text.contains("تم تسجيل الدفعة"))

        // تأكيد ثانٍ على الرسالة نفسها لا ينفذ مجدداً.
        vm.confirmPlan(pending.id)
        advanceUntilIdle()
        assertEquals(1, repository.confirmCount)
    }

    @Test
    fun `employee and supervisor cannot confirm a pending plan`() = runTest(dispatcher) {
        for (type in listOf("employee", "supervisor")) {
            val repository = FakeRepository()
            val vm = viewModel(repository, type)
            assertFalse("$type canConfirmWrites", vm.state.value.canConfirmWrites)

            vm.send("سجل دفعة")
            advanceUntilIdle()
            val pending = vm.state.value.messages.last()
            vm.confirmPlan(pending.id)
            advanceUntilIdle()

            assertEquals("$type confirmCount", 0, repository.confirmCount)
            assertTrue(vm.state.value.messages.last().text.contains("صلاحية المدير مطلوبة"))
        }
    }

    @Test
    fun `cancel clears the plan without any network confirm`() = runTest(dispatcher) {
        val repository = FakeRepository()
        val vm = viewModel(repository, "admin")

        vm.send("سجل دفعة")
        advanceUntilIdle()
        val pending = vm.state.value.messages.last()
        vm.cancelPlan(pending.id)
        advanceUntilIdle()

        assertEquals(0, repository.confirmCount)
        assertNull(vm.state.value.messages.last().planJson)
        assertTrue(vm.state.value.messages.last().text.contains("تم الإلغاء"))
    }

    @Test
    fun `failed confirm keeps the plan pending for retry`() = runTest(dispatcher) {
        val repository = FakeRepository().apply { confirmFails = true }
        val vm = viewModel(repository, "admin")

        vm.send("سجل دفعة")
        advanceUntilIdle()
        val pending = vm.state.value.messages.last()
        vm.confirmPlan(pending.id)
        advanceUntilIdle()

        val after = vm.state.value.messages.last()
        assertEquals(1, repository.confirmCount)
        assertEquals(pending.planJson, after.planJson)
        assertFalse(after.executed)
    }
}
