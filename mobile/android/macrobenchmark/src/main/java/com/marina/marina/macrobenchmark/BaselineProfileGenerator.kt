package com.marina.marina.macrobenchmark

import androidx.benchmark.macro.junit4.BaselineProfileRule
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.filters.LargeTest
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.Until
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Regenerates the Baseline Profile from the real cold-start path
 * (process start -> session restore -> login screen), mirroring the
 * offline/emulator guards of [EntryStartupBenchmark]: no credentials,
 * no financial writes, disposable harness only.
 *
 * MUST run against the unobfuscated `nonMinifiedRelease` variant —
 * rules captured from the minified `benchmark` variant name R8-renamed
 * classes and silently stop matching. Full procedure, output location
 * and copy-back steps: mobile/android/docs/baseline-profile.md.
 *
 * Requires Android 13+ (API 33) or a rooted Android 9+ (API 28) device.
 */
@LargeTest
@RunWith(AndroidJUnit4::class)
class BaselineProfileGenerator {
    @get:Rule
    val baselineProfileRule = BaselineProfileRule()

    @Before
    fun requireDisposableOfflineHarness() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        assertEquals(
            "Only the verified offline harness may run this suite", "true",
            InstrumentationRegistry.getArguments().getString("marina.offlineVerified")
        )
        assertEquals(
            "Personal/physical devices are not supported by this harness", "1",
            UiDevice.getInstance(instrumentation)
                .executeShellCommand("getprop ro.kernel.qemu").trim()
        )
    }

    @Test
    fun startup() = baselineProfileRule.collect(
        packageName = TARGET_PACKAGE,
        includeInStartupProfile = true
    ) {
        pressHome()
        startActivityAndWait()
        check(device.wait(Until.hasObject(By.res(LOGIN_TAG)), LOGIN_TIMEOUT_MS))
    }

    private companion object {
        const val TARGET_PACKAGE = "com.a.a"
        const val LOGIN_TAG = "marina_login_screen"
        const val LOGIN_TIMEOUT_MS = 15_000L
    }
}
