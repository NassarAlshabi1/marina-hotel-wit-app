package com.marina.marina.data.telegram

import java.net.HttpURLConnection
import java.net.URL
import javax.inject.Inject
import javax.inject.Singleton

/** نتيجة إرسال لا تحمل التوكن أو Chat ID أو جسم رد Telegram. */
data class TelegramSendResult(
    val success: Boolean,
    val sentChunks: Int,
    val totalChunks: Int,
    val message: String
)

/** ترميز/تقسيم نقي قابل للاختبار لطلب Bot API sendMessage. */
object TelegramMessageCodec {
    const val MAX_CHUNK_CHARS = 4_000

    fun splitMessage(text: String, maxChars: Int = MAX_CHUNK_CHARS): List<String> {
        require(maxChars > 0) { "maxChars must be positive" }
        val normalized = text.trim()
        if (normalized.isEmpty()) return emptyList()
        if (normalized.length <= maxChars) return listOf(normalized)

        val chunks = mutableListOf<String>()
        var remaining = normalized
        while (remaining.length > maxChars) {
            val window = remaining.take(maxChars)
            val splitAt = maxOf(
                window.lastIndexOf('\n'),
                window.lastIndexOf(' ')
            ).takeIf { it >= maxChars / 2 } ?: maxChars
            chunks += remaining.take(splitAt).trimEnd()
            remaining = remaining.drop(splitAt).trimStart()
        }
        if (remaining.isNotEmpty()) chunks += remaining
        return chunks
    }

    fun requestBody(chatId: String, text: String): String = buildString {
        append("{\"chat_id\":")
        append(jsonString(chatId))
        append(",\"text\":")
        append(jsonString(text))
        append(",\"disable_web_page_preview\":true}")
    }

    private fun jsonString(value: String): String = buildString {
        append('"')
        value.forEach { ch ->
            when (ch) {
                '"' -> append("\\\"")
                '\\' -> append("\\\\")
                '\n' -> append("\\n")
                '\r' -> append("\\r")
                '\t' -> append("\\t")
                '\b' -> append("\\b")
                '\u000C' -> append("\\f")
                else -> {
                    if (ch.code < 0x20) {
                        append("\\u")
                        append(ch.code.toString(16).padStart(4, '0'))
                    } else {
                        append(ch)
                    }
                }
            }
        }
        append('"')
    }
}

/**
 * إرسال تقرير إلى Telegram بالقيم التي أدخلها المستخدم فقط.
 *
 * عميل HTTP مستقل عمدًا: لا يمر باعتراضات مزامنة Cloudflare ولا يضيف
 * JWT الجهاز إلى طلب Telegram. لا تسجيل للرابط أو الاعتمادات أو الرد؛
 * التوكن يظهر فقط في مسار Bot API المطلوب من Telegram نفسه.
 */
@Singleton
class TelegramReportSender @Inject constructor() {

    fun send(credentials: TelegramCredentials, text: String): TelegramSendResult {
        val chunks = TelegramMessageCodec.splitMessage(text)
        if (chunks.isEmpty()) {
            return TelegramSendResult(false, 0, 0, "التقرير فارغ؛ لم يُرسل شيء")
        }
        var sent = 0
        for (chunk in chunks) {
            val ok = try {
                sendChunk(credentials, chunk)
            } catch (_: Exception) {
                false
            }
            if (!ok) {
                return TelegramSendResult(
                    success = false,
                    sentChunks = sent,
                    totalChunks = chunks.size,
                    message = if (sent == 0) {
                        "تعذر إرسال التقرير إلى Telegram؛ تحقق من الاتصال والإعدادات"
                    } else {
                        "أُرسل جزء من التقرير إلى Telegram ثم تعذر إكماله"
                    }
                )
            }
            sent++
        }
        return TelegramSendResult(
            success = true,
            sentChunks = sent,
            totalChunks = chunks.size,
            message = "أُرسل تقرير إقفال اليوم إلى Telegram"
        )
    }

    private fun sendChunk(credentials: TelegramCredentials, text: String): Boolean {
        val connection = URL(
            "https://api.telegram.org/bot${credentials.botToken}/sendMessage"
        ).openConnection() as HttpURLConnection
        return try {
            connection.requestMethod = "POST"
            connection.connectTimeout = 15_000
            connection.readTimeout = 20_000
            connection.doOutput = true
            connection.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            val body = TelegramMessageCodec.requestBody(credentials.chatId, text)
                .toByteArray(Charsets.UTF_8)
            connection.setFixedLengthStreamingMode(body.size)
            connection.outputStream.use { it.write(body) }
            val status = connection.responseCode
            val response = (if (status in 200..299) {
                connection.inputStream
            } else {
                connection.errorStream
            })?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }.orEmpty()
            status in 200..299 && Regex("\"ok\"\\s*:\\s*true").containsMatchIn(response)
        } finally {
            connection.disconnect()
        }
    }
}
