package com.marina.marina.data.sync

import android.content.Context
import android.content.Intent
import androidx.core.content.ContextCompat
import dagger.hilt.android.qualifiers.ApplicationContext
import java.util.concurrent.atomic.AtomicBoolean
import javax.inject.Inject
import javax.inject.Singleton

/** Reference counted across settings preflight and its nested manager operation. */
@Singleton
class SyncForegroundLifetime @Inject constructor(@ApplicationContext private val context: Context) {
    private var users = 0
    private var stopping = false
    private var foregroundStarted = false

    @Synchronized
    fun invalidate() { stopping = true }

    /** A start request is not ready to stop until the Service has posted its foreground notification. */
    @Synchronized
    fun onForegroundStarted() { foregroundStarted = true }

    @Synchronized
    fun onServiceDestroyed() { foregroundStarted = false }

    /** Serialize idle-stop with acquire so a new lease cannot race the service stop. */
    @Synchronized
    fun stopIfIdle(stop: () -> Boolean) {
        if (users == 0 && foregroundStarted && stop()) foregroundStarted = false
    }

    @Synchronized
    fun acquire(): AutoCloseable {
        check(users == 0 || !stopping) { "The foreground sync service is stopping" }
        if (users == 0) {
            stopping = false
            // Do not silently run unprotected if Android refuses a background start.
            ContextCompat.startForegroundService(context, Intent(context, SyncForegroundService::class.java))
        }
        users++
        val released = AtomicBoolean(false)
        return AutoCloseable {
            if (released.compareAndSet(false, true)) release()
        }
    }

    @Synchronized
    private fun release() {
        users--
        if (users == 0 && foregroundStarted) {
            context.stopService(Intent(context, SyncForegroundService::class.java))
            foregroundStarted = false
        }
    }
}
