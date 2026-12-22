package com.marina.marina.domain.model

/**
 * نتيجة مساعد Cloudflare AI (`POST /api/ai/query`، نظير
 * `CloudflareAiResult` في Dart): جواب نصي (صفوف الاستعلام مدمجة
 * فيه)، وخطة كتابة معلّقة بصيغة JSON خام عند
 * [requiresConfirmation] — تُعاد للخادم كما هي مع `confirm=true`
 * بعد تأكيد المستخدم، فلا يعيد العميل تفسيرها أو تعديلها.
 */
data class AiAssistantResult(
    val answer: String,
    val planJson: String? = null,
    val requiresConfirmation: Boolean = false
)
