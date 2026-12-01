package com.example.fyp_foreseeme

import android.app.Activity
import android.app.Instrumentation
import android.content.ComponentName
import android.content.Intent
import android.os.Bundle
import android.os.SystemClock

/** Framework-only instrumentation for the native notification ingress. */
class NotificationProvenanceTest : Instrumentation() {
    override fun onCreate(arguments: Bundle?) {
        super.onCreate(arguments)
        start()
    }

    override fun onStart() {
        try {
            val pkg = targetContext.packageName
            val entry = ComponentName(pkg, NotificationEntryActivity::class.java.name)
            val manager = targetContext.packageManager
            check(manager.getLaunchIntentForPackage(pkg)?.component == entry)
            @Suppress("DEPRECATION")
            check(!manager.getActivityInfo(entry, 0).exported)

            val payload = """{"owner":"medication_v1","uid":"fixture"}"""
            for (action in listOf("medication.taken", "medication.snooze.10", "medication.snooze.menu")) {
                val source = Intent(NOTIFICATION_ACTION).putExtra("notificationId", -200)
                    .putExtra("payload", payload).putExtra("actionId", action)
                // Matching extras sent directly to the exported launcher carry no authority.
                check(NotificationHandoff.accept(source).action == Intent.ACTION_MAIN)
                val handoff = NotificationHandoff.forward(source, Intent())
                val delivered = NotificationHandoff.accept(handoff)
                check(delivered.action == NOTIFICATION_ACTION)
                check(delivered.getStringExtra("payload") == payload)
                check(delivered.getStringExtra("actionId") == action)
                check(NotificationHandoff.accept(handoff).action == Intent.ACTION_MAIN)
                val expired = NotificationHandoff.forward(source, Intent())
                check(NotificationHandoff.accept(expired, SystemClock.elapsedRealtime() + 30_000L)
                    .action == Intent.ACTION_MAIN)
                check(NotificationHandoff.accept(expired).action == Intent.ACTION_MAIN)
            }
            val invalid = Intent(NOTIFICATION_ACTION).putExtra("notificationId", -200)
                .putExtra("payload", payload).putExtra("actionId", "medication.unknown")
            check(NotificationHandoff.forward(invalid, Intent()).action == null)

            val tap = Intent("SELECT_NOTIFICATION").putExtra("notificationId", -200)
                .putExtra("payload", payload)
            check(NotificationHandoff.accept(NotificationHandoff.forward(tap, Intent())).action ==
                "SELECT_NOTIFICATION")
            val fcm = Intent(Intent.ACTION_MAIN).putExtra("google.message_id", "fixture")
            check(NotificationHandoff.forward(fcm, Intent()).getStringExtra("google.message_id") == "fixture")
            finish(Activity.RESULT_OK, Bundle().apply { putString("stream", "Notification ingress checks passed\n") })
        } catch (error: Throwable) {
            finish(Activity.RESULT_CANCELED, Bundle().apply {
                putString("stream", "Notification ingress check failed: ${error.stackTraceToString()}\n")
            })
        }
    }
}
