package com.marina.marina.domain.usecase.ai

import com.marina.marina.domain.model.AiAssistantResult
import com.marina.marina.domain.repository.AiAssistantRepository
import javax.inject.Inject

class ChatWithAssistantUseCase @Inject constructor(
    private val assistant: AiAssistantRepository
) {
    suspend operator fun invoke(prompt: String): Result<AiAssistantResult> =
        assistant.ask(prompt)
}

class ConfirmAiPlanUseCase @Inject constructor(
    private val assistant: AiAssistantRepository
) {
    suspend operator fun invoke(planJson: String): Result<AiAssistantResult> =
        assistant.confirm(planJson)
}
