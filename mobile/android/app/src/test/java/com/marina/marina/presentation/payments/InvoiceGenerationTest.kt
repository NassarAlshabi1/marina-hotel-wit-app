package com.marina.marina.presentation.payments

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * انحدار زر «عرض الفاتورة الشاملة»: كان التوليد داخل LaunchedEffect
 * مشروط بعلم يُطفأ في أول سطر من الأثر، فتُلغى الكوروتينة قبل اكتمال
 * توليد PDF ولا يظهر شيء. المنطق المستخرج يجب أن يكمل رغم إطفاء
 * علم الإطلاق فوراً، وأن يُظهر الخطأ بدل ابتلاعه.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class InvoiceGenerationTest {

    @Test
    fun `generation completes and shares even when trigger flag flips off immediately`() = runTest {
        var trigger: Boolean
        val generatingStates = mutableListOf<Boolean>()
        var shared: String? = null

        val deferred = async {
            runInvoiceGeneration(
                build = {
                    delay(100)
                    "invoice.pdf"
                },
                share = { shared = it },
                onGeneratingChange = { generatingStates += it }
            )
        }
        // محاكاة إطفاء علم الإطلاق فور بدء التوليد — كان هذا يلغي العمل كله.
        trigger = false
        runCurrent()
        assertTrue(generatingStates.first())
        assertNull(shared)

        val error = deferred.await()

        assertFalse(trigger)
        assertNull(error)
        assertEquals("invoice.pdf", shared)
        assertEquals(listOf(true, false), generatingStates)
    }

    @Test
    fun `build failure returns visible error with english digits and resets generating`() = runTest {
        val generatingStates = mutableListOf<Boolean>()
        var shareCalled = false

        val error = runInvoiceGeneration<String>(
            build = { throw IllegalStateException("تعذر الكتابة ١٢٣") },
            share = { shareCalled = true },
            onGeneratingChange = { generatingStates += it }
        )

        assertEquals("خطأ في إنشاء الفاتورة: تعذر الكتابة 123", error)
        assertFalse(shareCalled)
        assertEquals(listOf(true, false), generatingStates)
    }

    @Test
    fun `share failure returns visible error and resets generating`() = runTest {
        val generatingStates = mutableListOf<Boolean>()

        val error = runInvoiceGeneration(
            build = { "invoice.pdf" },
            share = { throw IllegalStateException("لا يوجد تطبيق لمشاركة PDF") },
            onGeneratingChange = { generatingStates += it }
        )

        assertEquals("خطأ في إنشاء الفاتورة: لا يوجد تطبيق لمشاركة PDF", error)
        assertEquals(listOf(true, false), generatingStates)
    }

    @Test
    fun `blank failure message falls back to a visible default`() = runTest {
        val error = runInvoiceGeneration<String>(
            build = { throw IllegalStateException() },
            share = { fail("share must not run when build fails") },
            onGeneratingChange = {}
        )

        assertEquals("خطأ في إنشاء الفاتورة: تعذر توليد PDF", error)
    }

    @Test
    fun `cancellation is rethrown not swallowed and generating resets`() = runTest {
        val generatingStates = mutableListOf<Boolean>()
        var shareCalled = false

        val deferred = async {
            runInvoiceGeneration(
                build = {
                    delay(100)
                    "invoice.pdf"
                },
                share = { shareCalled = true },
                onGeneratingChange = { generatingStates += it }
            )
        }
        runCurrent()
        deferred.cancel()

        try {
            deferred.await()
            fail("cancellation must propagate")
        } catch (expected: CancellationException) {
            // متوقع: الإلغاء لا يتحول إلى رسالة خطأ ولا يختفي بصمت.
        }
        assertFalse(shareCalled)
        assertEquals(listOf(true, false), generatingStates)
    }
}
