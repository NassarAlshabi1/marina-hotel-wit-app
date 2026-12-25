package com.marina.marina.presentation.common

import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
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

    private data class State(val events: UiEventQueue<UiMessage> = UiEventQueue())

    @Test
    fun `state helpers keep identical messages and consume by identity once`() {
        val state = MutableStateFlow(State())
        state.enqueueUiEvent({ it.events }, { s, q -> s.copy(events = q) }, UiMessage("تم الحفظ"))
        state.enqueueUiEvent({ it.events }, { s, q -> s.copy(events = q) }, UiMessage("تم الحفظ"))

        assertEquals(listOf(1L, 2L), state.value.events.pending.map { it.id })
        assertTrue(
            state.consumeUiEvent({ it.events }, { s, q -> s.copy(events = q) }, 1L)
        )
        // استهلاك الهوية نفسها ثانيةً لا يعرض ولا يمسح الرسالة المطابقة التالية.
        assertFalse(
            state.consumeUiEvent({ it.events }, { s, q -> s.copy(events = q) }, 1L)
        )
        assertEquals(listOf(2L), state.value.events.pending.map { it.id })
    }

    @Test
    fun `events enqueued with no collector stay pending in order`() {
        // نظير Dashboard/ReportsHub/Backup/D1 بعد التحويل من SharedFlow
        // بلا replay: حدث أثناء غياب المجمّع لا يضيع، ويُستهلك بالترتيب.
        val flow = MutableStateFlow(UiEventQueue<String>())
        flow.value = flow.value.enqueue("أثناء غياب المجمّع").enqueue("الثاني")

        assertEquals(
            listOf("أثناء غياب المجمّع", "الثاني"),
            flow.value.pending.map { it.payload }
        )
        flow.value = flow.value.consume(flow.value.head!!.id)
        assertEquals(listOf("الثاني"), flow.value.pending.map { it.payload })
    }

    @Test
    fun `unknown identity leaves queue untouched`() {
        val queue = UiEventQueue<String>().enqueue("معلّقة")

        assertSame(queue, queue.consume(99L))
    }
}
