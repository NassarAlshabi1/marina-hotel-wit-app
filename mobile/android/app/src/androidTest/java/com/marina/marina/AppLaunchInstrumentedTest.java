package com.marina.marina;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertNotNull;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Context;
import android.content.Intent;

import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;

import org.junit.Test;
import org.junit.runner.RunWith;

/**
 * Real on-device smoke tests replacing the removed Patrol bridge
 * (pl.leancode.patrol was imported without the dependency or a runner,
 * so connectedAndroidTest could not even compile). The Dart/Patrol
 * suite is not part of this Kotlin app; these tests use only the
 * already-declared androidTest dependencies (JUnit4 + AndroidX Test).
 * InstrumentationRegistry (androidx.test:monitor) is a guaranteed
 * transitive dependency of androidx.test.ext:junit, unlike
 * ActivityScenario (androidx.test:core), which is not declared for
 * androidTest — so the launch goes through Instrumentation directly.
 */
@RunWith(AndroidJUnit4.class)
public class AppLaunchInstrumentedTest {

    @Test
    public void targetPackageIsMarina() {
        Context context = InstrumentationRegistry.getInstrumentation().getTargetContext();
        assertEquals("com.a.a", context.getPackageName());
    }

    @Test
    public void mainActivityLaunches() {
        Instrumentation instrumentation = InstrumentationRegistry.getInstrumentation();
        Intent intent = new Intent(instrumentation.getTargetContext(), MainActivity.class);
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        Activity activity = instrumentation.startActivitySync(intent);
        try {
            assertNotNull(activity);
            instrumentation.waitForIdleSync();
        } finally {
            activity.finish();
        }
    }
}
