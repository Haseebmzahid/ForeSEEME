package com.example.fyp_foreseeme

import android.app.NotificationManager
import android.app.Notification
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var adminPasskeys: AdminPasskeyBridge? = null
    private val configChannel = "fyp_foreseeme/config"
    private data class ActionKey(val id: Int, val action: String, val payload: String)
    private val deliveries = linkedMapOf<ActionKey, Long>()
    private val openedInboxNotifications = linkedMapOf<Pair<Int, Long>, Map<String, Any>>()

    private fun deliveredInboxNotifications(): List<Map<String, Any>> {
        val manager = getSystemService(NotificationManager::class.java) ?: return emptyList()
        return try {
            manager.activeNotifications.filter { it.id < 0 && it.tag == null }.map { posted ->
                val extras = posted.notification.extras
                mapOf(
                    "id" to posted.id,
                    "android" to true,
                    "postedAt" to posted.postTime,
                    "title" to (extras.getCharSequence(Notification.EXTRA_TITLE)?.toString() ?: ""),
                    "body" to (extras.getCharSequence(Notification.EXTRA_TEXT)?.toString() ?: ""),
                )
            }
        } catch (_: SecurityException) {
            emptyList()
        }
    }

    private fun captureInboxOpen(intent: Intent) {
        if (intent.action != "SELECT_NOTIFICATION" &&
            intent.action != "SELECT_FOREGROUND_NOTIFICATION") return
        val id = intent.getIntExtra("notificationId", 0)
        if (id >= 0) return
        val delivery = deliveredInboxNotifications().firstOrNull { it["id"] == id } ?: return
        val payload = intent.getStringExtra("payload") ?: return
        openedInboxNotifications[id to (delivery["postedAt"] as Long)] =
            delivery + mapOf("opened" to true, "payload" to payload)
        if (openedInboxNotifications.size > 32) {
            openedInboxNotifications.remove(openedInboxNotifications.keys.first())
        }
    }

    // The plugin repeats the same payload every day. Capture the actual OS
    // posting time before Flutter starts or any notification refresh runs.
    private fun captureDelivery(intent: Intent) {
        if (intent.action != NOTIFICATION_ACTION) return
        val action = intent.getStringExtra("actionId") ?: return
        val payload = intent.getStringExtra("payload") ?: return
        if (!action.startsWith("medication.")) return
        val id = intent.getIntExtra("notificationId", 0)
        val key = ActionKey(id, action, payload)
        val manager = getSystemService(NotificationManager::class.java)
        val posted = try {
            manager?.activeNotifications?.firstOrNull { it.id == id && it.tag == null }
        } catch (_: SecurityException) {
            null
        }
        if (posted == null) {
            deliveries.remove(key)
        } else {
            deliveries[key] = posted.postTime
            if (deliveries.size > 32) deliveries.remove(deliveries.keys.first())
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        setIntent(NotificationHandoff.accept(intent))
        captureDelivery(intent)
        captureInboxOpen(intent)
        super.onCreate(savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        val accepted = NotificationHandoff.accept(intent)
        captureDelivery(accepted)
        captureInboxOpen(accepted)
        super.onNewIntent(accepted)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        adminPasskeys = AdminPasskeyBridge(this, flutterEngine.dartExecutor.binaryMessenger)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "fyp_foreseeme/medication_delivery")
            .setMethodCallHandler { call, result ->
                if (call.method == "deliveredNotifications") {
                    result.success(deliveredInboxNotifications() + openedInboxNotifications.values)
                } else if (call.method != "deliveryTime") {
                    result.notImplemented()
                } else {
                    val id = call.argument<Int>("id")
                    val action = call.argument<String>("action")
                    val payload = call.argument<String>("payload")
                    result.success(if (id != null && action != null && payload != null) {
                        deliveries[ActionKey(id, action, payload)]
                    } else null)
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, configChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Expose the Maps/Places key already injected into the manifest
                    // (from local.properties) so the Dart Places REST call can reuse
                    // it — no separate --dart-define needed.
                    "getMapsApiKey" -> {
                        try {
                            val appInfo = packageManager.getApplicationInfo(
                                packageName,
                                PackageManager.GET_META_DATA,
                            )
                            val key = appInfo.metaData
                                ?.getString("com.google.android.geo.API_KEY")
                                ?: ""
                            result.success(key)
                        } catch (e: Exception) {
                            result.success("")
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        adminPasskeys?.close()
        adminPasskeys = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
