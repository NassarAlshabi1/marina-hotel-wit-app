package com.marina.marina.data.remote

import com.google.gson.JsonParser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.URI

/**
 * عقد مساعد Cloudflare AI على السلك (نظير Dart
 * `cloudflare_ai_service`): `{prompt}` وحده للطلب، و
 * `{plan, confirm:true}` وحده للتنفيذ — الحقول الغائبة لا تخرج
 * null رغم serializeNulls العام — والخطة تعود خاماً كما أرسلها
 * الخادم، وصفوف الاستعلام تُدمج في الجواب.
 */
class CloudflareAiContractTest {

    private val gson = workerWireGson()

    @Test
    fun `ask request carries prompt only`() {
        val json = gson.toJson(WorkerAiRequest(prompt = "ما هي الغرف الشاغرة؟"))
        val obj = JsonParser.parseString(json).asJsonObject
        assertEquals("ما هي الغرف الشاغرة؟", obj.get("prompt").asString)
        assertFalse(obj.has("plan"))
        assertFalse(obj.has("confirm"))
    }

    @Test
    fun `confirm request carries the plan verbatim and confirm true`() {
        val plan = JsonParser.parseString(
            """{"kind":"record_payment","amount":50000,"roomNumber":"101"}"""
        )
        val json = gson.toJson(WorkerAiRequest(plan = plan, confirm = true))
        val obj = JsonParser.parseString(json).asJsonObject
        assertFalse(obj.has("prompt"))
        assertTrue(obj.get("confirm").asBoolean)
        assertEquals(plan, obj.get("plan"))
    }

    @Test
    fun `pending write response keeps raw plan and confirmation flag`() {
        val response = gson.fromJson(
            """{"answer":"راجع ثم أكد","plan":{"kind":"add_expense","amountPerDay":40000},""" +
                """"requires_confirmation":true,"rows":[]}""",
            WorkerAiResponse::class.java
        )
        val result = with(CloudflareAiService) { response.toResult() }
        assertTrue(result.requiresConfirmation)
        assertEquals(
            "add_expense",
            JsonParser.parseString(result.planJson).asJsonObject.get("kind").asString
        )
        assertEquals("راجع ثم أكد", result.answer)
    }

    @Test
    fun `query rows merge into the answer with whole numbers`() {
        val response = WorkerAiResponse(
            answer = "الغرف الشاغرة:",
            requiresConfirmation = false,
            rows = listOf(
                mapOf("room_number" to "104", "price" to 18000.0),
                mapOf("room_number" to "205", "price" to 15000.0)
            )
        )
        val result = with(CloudflareAiService) { response.toResult() }
        assertFalse(result.requiresConfirmation)
        assertNull(result.planJson)
        assertTrue(result.answer.contains("room_number: 104 | price: 18000"))
        assertTrue(result.answer.contains("room_number: 205 | price: 15000"))
    }

    @Test
    fun `ai query is never retried on the fallback endpoint`() {
        // تأكيد كتابة AI غير idempotent: إعادة الإرسال بعد انقطاع
        // ردّ تنفيذ تمّ قد تكرر العملية، فمحاولة واحدة فقط.
        val candidates = listOf(
            URI("https://api.adenmarina.dpdns.org"),
            URI("https://marina-hotel-api.adenmarina2.workers.dev")
        )
        assertEquals(
            candidates.take(1),
            WorkerFailoverInterceptor.attemptCandidates("POST", "/api/ai/query", candidates)
        )
        assertEquals(
            candidates,
            WorkerFailoverInterceptor.attemptCandidates("POST", "/api/sync/push", candidates)
        )
        // كتابات غير idempotent أخرى محاولة واحدة، والآمنة تدور.
        assertEquals(
            candidates.take(1),
            WorkerFailoverInterceptor.attemptCandidates("PUT", "/api/telegram-config", candidates)
        )
        assertEquals(
            candidates.take(1),
            WorkerFailoverInterceptor.attemptCandidates("DELETE", "/api/telegram-config", candidates)
        )
        assertEquals(
            candidates.take(1),
            WorkerFailoverInterceptor.attemptCandidates("POST", "/api/unknown-write", candidates)
        )
        assertEquals(
            candidates,
            WorkerFailoverInterceptor.attemptCandidates("GET", "/api/sync/pull", candidates)
        )
        assertEquals(
            candidates,
            WorkerFailoverInterceptor.attemptCandidates("POST", "/api/auth/login", candidates)
        )
        assertEquals(
            candidates,
            WorkerFailoverInterceptor.attemptCandidates("POST", "/api/devices/register", candidates)
        )
    }

    @Test
    fun `worker error message is extracted for display`() {
        assertEquals(
            "صلاحية المدير مطلوبة لهذا الإجراء",
            CloudflareAiService.parseError("""{"error":"صلاحية المدير مطلوبة لهذا الإجراء"}""")
        )
        assertNull(CloudflareAiService.parseError(null))
        assertNull(CloudflareAiService.parseError("not json"))
        assertNull(CloudflareAiService.parseError("""{"error":""}"""))
    }
}
