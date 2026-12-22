package com.marina.marina.data.ai

import com.marina.marina.data.remote.CloudflareAiService
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.domain.model.AiAssistantResult
import com.marina.marina.domain.repository.AiAssistantRepository
import javax.inject.Inject
import javax.inject.Singleton

@Singleton
class AiAssistantRepositoryImpl @Inject constructor(
    private val cloudflareAi: CloudflareAiService,
    preferences: EncryptedSharedPreferencesManager
) : AiAssistantRepository {

    init {
        // أُلغي مفتاح Gemini (قرار المالك 2026-12-22): أي مفتاح
        // محفوظ من إصدار سابق يُمسح عند أول فتح للمساعد، فلا يبقى
        // سرّ بلا مستهلك على الجهاز.
        preferences.removeString(LEGACY_GEMINI_KEY)
    }

    override suspend fun ask(prompt: String): Result<AiAssistantResult> =
        cloudflareAi.ask(prompt)

    override suspend fun confirm(planJson: String): Result<AiAssistantResult> =
        cloudflareAi.confirm(planJson)

    private companion object {
        const val LEGACY_GEMINI_KEY = "gemini_api_key"
    }
}
