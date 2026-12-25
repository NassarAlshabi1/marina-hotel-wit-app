package com.marina.marina.data.telegram

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TelegramSettingsAndCodecTest {

    @Test
    fun `validator accepts entered formats and rejects blanks or spaces`() {
        // قيم اختبار وهمية فقط، ليست اعتمادات حقيقية.
        assertTrue(TelegramCredentialValidator.isValidToken("123456:ABC_def-123"))
        assertTrue(TelegramCredentialValidator.isValidChatId("-1001234567890"))
        assertTrue(TelegramCredentialValidator.isValidChatId("@marina_channel"))
        assertTrue(TelegramCredentialValidator.isValidChatId("-١٠٠١٢٣"))

        assertFalse(TelegramCredentialValidator.isValidToken(""))
        assertFalse(TelegramCredentialValidator.isValidToken("not-a-token"))
        assertFalse(TelegramCredentialValidator.isValidToken("123456:ABC def"))
        assertFalse(TelegramCredentialValidator.isValidChatId(""))
        assertFalse(TelegramCredentialValidator.isValidChatId("chat id"))
    }

    @Test
    fun `credentials toString is redacted`() {
        val credentials = TelegramCredentials(
            botToken = "123456:ABC_def-123",
            chatId = "-1001234567890"
        )

        assertEquals("TelegramCredentials(redacted)", credentials.toString())
        assertFalse(credentials.toString().contains("ABC"))
        assertFalse(credentials.toString().contains("100123"))
    }

    @Test
    fun `message splitting respects limit and keeps content`() {
        val text = (1..40).joinToString("\n") { "line-$it " + "x".repeat(30) }
        val chunks = TelegramMessageCodec.splitMessage(text, maxChars = 200)

        assertTrue(chunks.size > 1)
        assertTrue(chunks.all { it.length <= 200 })
        assertTrue(chunks.joinToString("\n").contains("line-1"))
        assertTrue(chunks.joinToString("\n").contains("line-40"))
        assertEquals(emptyList<String>(), TelegramMessageCodec.splitMessage("  "))
    }

    @Test
    fun `request body escapes json without changing chat id`() {
        val body = TelegramMessageCodec.requestBody(
            chatId = "-100123",
            text = "تقرير \"اليوم\"\nسطر ثانٍ"
        )

        assertTrue(body.contains("\"chat_id\":\"-100123\""))
        assertTrue(body.contains("\\\"اليوم\\\""))
        assertTrue(body.contains("\\nسطر"))
        assertTrue(body.contains("\"disable_web_page_preview\":true"))
    }
}
