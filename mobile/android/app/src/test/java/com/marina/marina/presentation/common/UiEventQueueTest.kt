package com.marina.marina.presentation.common

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

class UiEventQueueTest {

    @Test
    fun `identical texts get distinct increasing identities and both remain queued`() {
        val queue = UiEventQueue<String>()
            .enqueue("تم حفظ المصروف بنجاح")
            .enqueue("تم حفظ المصروف بنجاح")

        assertEquals(listOf(1L, 2L), queue.pending.map { it.id })
        assertEquals(
            listOf("تم حفظ المصروف بنجاح", "تم حفظ المصروف بنجاح"),
            queue.pending.map { it.payload }
        )
        assertEquals(3L, queue.nextId)
    }

    @Test
    fun `consuming head at processing start does not erase newer event`() {
        val queued = UiEventQueue<String>()
            .enqueue("الأولى")
            .enqueue("الثانية")

        val afterStart = queued.consume(queued.head!!.id)

        assertEquals(listOf(2L), afterStart.pending.map { it.id })
        assertEquals("الثانية", afterStart.head?.payload)
    }

    @Test
    fun `consuming same identity twice is a no-op the second time`() {
        val queued = UiEventQueue<String>().enqueue("مرة واحدة")
        val consumed = queued.consume(1L)
        val consumedAgain = consumed.consume(1L)

        assertNull(consumed.head)
        assertSame(consumed, consumedAgain)
    }

    @Test
    fun `identity is not reused after queue becomes empty`() {
        val queue = UiEventQueue<String>()
            .enqueue("قبل التدوير")
            .consume(1L)
            .enqueue("بعد التدوير")

        assertEquals(2L, queue.head?.id)
        assertEquals("بعد التدوير", queue.head?.payload)
    }

    @Test
    fun `enqueueAll preserves message whatsapp then navigation order`() {
        val queue = UiEventQueue<String>()
            .enqueueAll(listOf("message", "whatsapp", "finished"))

        assertEquals(
            listOf("message", "whatsapp", "finished"),
            queue.pending.map { it.payload }
        )
        assertEquals(listOf(1L, 2L, 3L), queue.pending.map { it.id })
    }

    @Test
    fun `unknown identity leaves queue untouched`() {
        val queue = UiEventQueue<String>().enqueue("معلّقة")

        assertSame(queue, queue.consume(99L))
    }
}
