package com.marina.marina.data.remote

import com.google.gson.JsonParser
import com.marina.marina.domain.model.AiAssistantResult
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * مساعد الفندق عبر Cloudflare Workers AI (`POST /api/ai/query`) —
 * نظير `cloudflare_ai_service.dart` في Dart حرفياً في العقد:
 *
 *  • بلا مفتاح API على الجهاز (أُلغي مفتاح Gemini): المصادقة
 *    بتوكن الـWorker الحي نفسه الذي تضيفه [WorkerAuthInterceptor]
 *    لطلبات المزامنة، والتبديل بين النطاق المخصّص وworkers.dev
 *    يمر بـ[WorkerFailoverInterceptor] كما في كل طلبات الـWorker —
 *    فلا مسار شبكي موازٍ ولا مساس بعقد المزامنة.
 *  • قبل الطلب يُضمن دخول الـWorker كسولاً
 *    ([CloudflareSyncService.ensureLoggedIn]، نظير دخول Dart
 *    الكسول عند غياب التوكن)؛ فشله لا يمنع المحاولة، فخطأ
 *    401/الشبكة يظهر في المحادثة كما ينبغي.
 *  • الكتابات لا تنفذ من هنا: [ask] يعيد خطة معلّقة عند
 *    `requires_confirmation`، و[confirm] وحده يرسلها مع
 *    `confirm=true` بعد تأكيد المستخدم — والخادم يقيّد التنفيذ
 *    بدور admin/manager ويعيد تطبيع الخطة والتحقق منها.
 */
@Singleton
class CloudflareAiService internal constructor(
    private val api: CloudflareWorkerApi,
    private val ensureLoggedIn: suspend () -> Boolean
) {
    @Inject
    constructor(
        api: CloudflareWorkerApi,
        syncService: CloudflareSyncService
    ) : this(api, syncService::ensureLoggedIn)

    suspend fun ask(prompt: String): Result<AiAssistantResult> =
        send(WorkerAiRequest(prompt = prompt))

    suspend fun confirm(planJson: String): Result<AiAssistantResult> {
        val plan = try {
            JsonParser.parseString(planJson)
        } catch (_: Exception) {
            return Result.failure(IllegalStateException("خطة التنفيذ غير صالحة"))
        }
        if (!plan.isJsonObject) {
            return Result.failure(IllegalStateException("خطة التنفيذ غير صالحة"))
        }
        return send(WorkerAiRequest(plan = plan, confirm = true))
    }

    private suspend fun send(request: WorkerAiRequest): Result<AiAssistantResult> =
        withContext(Dispatchers.IO) {
            try {
                // دخول كسول واحد عند غياب/انتهاء التوكن — idempotent
                // لأن الإقلاع والمزامنة يستدعيانه أصلاً.
                try {
                    ensureLoggedIn()
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    // فشل الدخول الكسول لا يمنع المحاولة أدناه.
                }
                val response = api.aiQuery(request).execute()
                val body = response.body()
                when {
                    response.isSuccessful && body != null ->
                        Result.success(body.toResult())
                    else -> Result.failure(
                        IllegalStateException(
                            parseError(response.errorBody()?.string())
                                ?: body?.error?.takeIf { it.isNotBlank() }
                                ?: "فشل الطلب: HTTP ${response.code()}"
                        )
                    )
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (e: Exception) {
                Result.failure(e)
            }
        }

    companion object {
        /** تحويل استجابة الخادم: الصفوف تُدمج في الجواب كما في Dart. */
        internal fun WorkerAiResponse.toResult(): AiAssistantResult {
            val base = answer?.takeIf { it.isNotBlank() } ?: "تم استلام الطلب."
            val rowsText = rows.orEmpty()
                .filter { it.isNotEmpty() }
                .joinToString("\n") { row ->
                    row.entries.joinToString(" | ") { (key, value) ->
                        "$key: ${formatRowValue(value)}"
                    }
                }
            return AiAssistantResult(
                answer = if (rowsText.isBlank()) base else "$base\n\n$rowsText",
                planJson = plan?.takeIf { it.isJsonObject }?.toString(),
                requiresConfirmation = requiresConfirmation == true
            )
        }

        private fun formatRowValue(value: Any?): String = when (value) {
            null -> "—"
            is Double ->
                if (value % 1.0 == 0.0 && kotlin.math.abs(value) < 1e15) {
                    value.toLong().toString()
                } else {
                    value.toString()
                }
            else -> value.toString()
        }

        /** رسالة `error` من جسم خطأ الـWorker إن وُجدت. */
        internal fun parseError(errorBody: String?): String? {
            if (errorBody.isNullOrBlank()) return null
            return try {
                JsonParser.parseString(errorBody)
                    .takeIf { it.isJsonObject }
                    ?.asJsonObject
                    ?.get("error")
                    ?.takeIf { it.isJsonPrimitive }
                    ?.asString
                    ?.takeIf { it.isNotBlank() }
            } catch (_: Exception) {
                null
            }
        }
    }
}
