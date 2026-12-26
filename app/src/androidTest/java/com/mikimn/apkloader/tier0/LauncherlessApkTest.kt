package com.mikimn.apkloader.tier0

import android.app.Activity
import android.app.Application
import android.content.Intent
import android.os.Bundle
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.mikimn.apkloader.dcl.DCLActivity
import com.mikimn.apkloader.testing.FixtureApks
import com.mikimn.apkloader.testing.LogcatCrashRule
import com.mikimn.apkloader.testing.Tier0
import com.mikimn.apkloader.testing.waitFor
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.CountDownLatch

/**
 * A real installed app can be perfectly valid yet have nothing to launch (an icon pack, a
 * wallpaper resource, a widget provider - see `fx-nolauncher`). The launcher's grid lists it
 * like any other app, so loading it through [DCLActivity] must refuse *gracefully*: finish the
 * hosting activity, never crash the host process (it used to throw `IllegalArgumentException`
 * from `onCreate`, which killed the process for every such app).
 */
@Tier0
@RunWith(AndroidJUnit4::class)
class LauncherlessApkTest {
    @get:Rule val crashRule = LogcatCrashRule()
    private val target = InstrumentationRegistry.getInstrumentation().targetContext

    @Test fun launcherlessApkFinishesTheHostActivityInsteadOfCrashingIt() {
        val destroyed = CountDownLatch(1)
        val app = target.applicationContext as Application
        val callbacks = object : Application.ActivityLifecycleCallbacks {
            override fun onActivityDestroyed(activity: Activity) {
                // Compared by name on purpose (docs/TESTING.md, "Two copies of host classes").
                if (activity.javaClass.name == "com.mikimn.apkloader.dcl.DCLActivity") {
                    destroyed.countDown()
                }
            }

            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}
            override fun onActivityStarted(activity: Activity) {}
            override fun onActivityResumed(activity: Activity) {}
            override fun onActivityPaused(activity: Activity) {}
            override fun onActivityStopped(activity: Activity) {}
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
        }
        app.registerActivityLifecycleCallbacks(callbacks)
        try {
            target.startActivity(
                DCLActivity.intentForAPK(target, FixtureApks.install("fx-nolauncher.apk").path)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
            // If the loader still crashed instead of refusing, the process dies and this
            // instrumentation never sees the latch (plus the crash rule fails on the FATAL line).
            waitFor("the refusing DCLActivity to finish (onActivityDestroyed)") { destroyed.count == 0L }
        } finally {
            app.unregisterActivityLifecycleCallbacks(callbacks)
        }
    }
}
