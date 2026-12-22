package com.marina.marina.domain.repository

import com.marina.marina.domain.model.AiAssistantResult

/**
 * مساعد الفندق عبر Cloudflare Workers AI — بلا مفتاح API على
 * الجهاز (أُلغي مفتاح Gemini بقرار المالك 2026-12-22): المصادقة
 * بتوكن الـWorker نفسه الذي تستخدمه المزامنة.
 */
interface AiAssistantRepository {
    /** استعلام/طلب بلغة طبيعية؛ الكتابات تعود خطة معلّقة لا تنفيذاً. */
    suspend fun ask(prompt: String): Result<AiAssistantResult>

    /** تنفيذ خطة معلّقة بعد تأكيد المستخدم الصريح. */
    suspend fun confirm(planJson: String): Result<AiAssistantResult>
}
