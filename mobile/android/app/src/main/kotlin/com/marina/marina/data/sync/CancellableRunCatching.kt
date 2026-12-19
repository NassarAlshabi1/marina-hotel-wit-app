package com.marina.marina.data.sync

import kotlinx.coroutines.CancellationException

/**
 * `runCatching` آمن للإلغاء (تدقيق 2026-12-20 بند 19): القياسي
 * يبتلع [CancellationException] فيستمر العمل الملغى كأن شيئاً لم
 * يكن — دورة دفع تُلغى فتكمل اعتماد صفوف، وبحث يُلغى فيعرض
 * نتيجة جزئية. هنا الإلغاء يُعاد رميه دائماً، وبقية الأخطاء
 * تعود [Result.failure] كما في runCatching.
 */
suspend inline fun <T> runCatchingCancellable(
    block: suspend () -> T
): Result<T> = try {
    Result.success(block())
} catch (cancelled: CancellationException) {
    throw cancelled
} catch (failure: Exception) {
    Result.failure(failure)
}
