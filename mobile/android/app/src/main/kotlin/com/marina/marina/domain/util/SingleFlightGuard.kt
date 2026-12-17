package com.marina.marina.domain.util

import java.util.concurrent.atomic.AtomicBoolean

/**
 * حارس نقر مزدوج في منطق العمل: عملية مالية واحدة قيد التنفيذ في
 * المرة. الاستحواذ ذري ومتزامن (قبل إطلاق أي coroutine) فلا تمر
 * نقرتان سريعتان قبل أن تُضبط حالة الواجهة، والتحرير في finally
 * دائماً حتى عند الفشل حتى لا تُقفل الشاشة.
 */
class SingleFlightGuard {
    private val inFlight = AtomicBoolean(false)

    /** true إن استُحوذ على الحارس وبدأت العملية؛ false إن كانت أخرى جارية. */
    fun tryAcquire(): Boolean = inFlight.compareAndSet(false, true)

    fun release() {
        inFlight.set(false)
    }

    val isInFlight: Boolean get() = inFlight.get()
}
