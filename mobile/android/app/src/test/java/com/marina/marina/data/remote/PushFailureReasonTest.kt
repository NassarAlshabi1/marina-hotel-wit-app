package com.marina.marina.data.remote

import java.net.ConnectException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import javax.net.ssl.SSLHandshakeException
import org.junit.Assert.assertTrue
import org.junit.Test

/** سبب فشل الرفع الدقيق بدل «شبكة» العامة. */
class PushFailureReasonTest {
    @Test
    fun `dns failure is named`() {
        assertTrue(PushFailureReason.forThrowable(UnknownHostException("x")).contains("DNS"))
    }

    @Test
    fun `timeout is named`() {
        assertTrue(PushFailureReason.forThrowable(SocketTimeoutException()).contains("مهلة"))
    }

    @Test
    fun `tls failure is named`() {
        assertTrue(PushFailureReason.forThrowable(SSLHandshakeException("x")).contains("TLS"))
    }

    @Test
    fun `wrapped cause is unwrapped`() {
        val wrapped = RuntimeException(ConnectException("refused"))
        assertTrue(PushFailureReason.forThrowable(wrapped).contains("رُفض"))
    }

    @Test
    fun `http statuses are named`() {
        assertTrue(PushFailureReason.forHttp(503).contains("503"))
        assertTrue(PushFailureReason.forHttp(429).contains("429"))
        assertTrue(PushFailureReason.forHttp(522).contains("522"))
    }

    @Test
    fun `push failure exception exposes precise reason`() {
        val failure = PushFailureException(null, "network error", UnknownHostException("x"))
        assertTrue(failure.userReason.contains("DNS"))
        assertTrue(failure.isTransient)
    }
}
