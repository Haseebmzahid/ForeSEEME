package com.example.fyp_foreseeme

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.os.SystemClock
import java.util.UUID

internal const val NOTIFICATION_ACTION = "SELECT_FOREGROUND_NOTIFICATION"
private const val NOTIFICATION_TAP = "SELECT_NOTIFICATION"

/** Only the private activity can register an action for the Flutter launcher. */
internal object NotificationHandoff {
    private const val WAKE = "com.example.fyp_foreseeme.NOTIFICATION_HANDOFF"
    private const val KEY = "notificationHandoff"
    private const val MAX_AGE_MS = 30_000L
    private data class Response(val intent: Intent, val createdAt: Long)
    private val pending = linkedMapOf<String, Response>()
    private val actions = setOf("medication.taken", "medication.snooze.10", "medication.snooze.menu")

    fun forward(source: Intent, target: Intent): Intent {
        if (source.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return target
        if (source.action != NOTIFICATION_ACTION && source.action != NOTIFICATION_TAP) {
            // Firebase may use the same package front door for notification taps.
            return target.setAction(source.action).setData(source.data).putExtras(source)
        }
        val id = source.getIntExtra("notificationId", 0)
        val payload = source.getStringExtra("payload") ?: return target
        val action = source.getStringExtra("actionId")
        if (source.action == NOTIFICATION_ACTION && (id >= 0 || action !in actions)) return target
        val response = Intent(source.action).putExtra("notificationId", id)
            .putExtra("payload", payload).putExtra("actionId", action)
        val key = UUID.randomUUID().toString()
        pending[key] = Response(response, SystemClock.elapsedRealtime())
        if (pending.size > 32) pending.remove(pending.keys.first())
        return target.setAction(WAKE).putExtra(KEY, key)
    }

    fun accept(incoming: Intent, now: Long = SystemClock.elapsedRealtime()): Intent = when (incoming.action) {
        WAKE -> runCatching { incoming.getStringExtra(KEY) }.getOrNull()
            ?.let(pending::remove)
            ?.takeIf { now - it.createdAt in 0 until MAX_AGE_MS }
            ?.intent ?: Intent(Intent.ACTION_MAIN)
        NOTIFICATION_ACTION -> Intent(Intent.ACTION_MAIN)
        else -> incoming
    }
}

/** The plugin uses explicit immutable activity PendingIntents for these taps. */
class NotificationEntryActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) {
            val target = Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP)
            startActivity(NotificationHandoff.forward(intent, target))
        }
        finish()
    }
}
