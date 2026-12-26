package chat.burrow.burrow

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The one running messenger, shared by the screen and the background service.
 * Two copies working on the same encryption state would damage it.
 */
@SuppressLint("StaticFieldLeak") // Both only ever hold what is alive.
object Core {
    const val EXTRA_CHAT = "chat"
    const val PERMISSION_REQUEST = 71
    private const val MESSAGES = "messages"

    var activity: MainActivity? = null
    var secure = true

    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private var pendingChat: String? = null
    private var pendingPermission: (() -> Unit)? = null
    private var wakeLock: PowerManager.WakeLock? = null

    fun engine(context: Context): FlutterEngine = engine ?: start(context.applicationContext)

    private fun start(app: Context): FlutterEngine {
        val e = FlutterEngine(app)
        engine = e
        channel = MethodChannel(e.dartExecutor.binaryMessenger, "burrow/system").apply {
            setMethodCallHandler { call, result -> handle(app, call, result) }
        }
        e.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        return e
    }

    /** Check connections now, without letting the processor sleep meanwhile. */
    fun check(context: Context) {
        hold(context)
        engine(context)
        channel?.invokeMethod("wake", null)
    }

    fun hold(context: Context, ms: Long = 20_000) {
        val lock = wakeLock ?: context.applicationContext.getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "burrow:mail")
            .apply { setReferenceCounted(false) }
            .also { wakeLock = it }
        lock.acquire(ms)
    }

    fun openChat(id: String) {
        pendingChat = id
        channel?.invokeMethod("open", null)
    }

    fun tell(what: String, detail: Any? = null) {
        channel?.invokeMethod(what, detail)
    }

    fun permissionAnswered() {
        pendingPermission?.invoke()
        pendingPermission = null
    }

    private fun preferences(c: Context) = c.getSharedPreferences("background", Context.MODE_PRIVATE)
    fun notificationsOn(c: Context) = preferences(c).getBoolean("on", false)

    private fun manager(c: Context) = c.getSystemService(NotificationManager::class.java)

    private fun status(c: Context) = mapOf(
        "on" to notificationsOn(c),
        "allowed" to manager(c).areNotificationsEnabled(),
        "unrestricted" to c.getSystemService(PowerManager::class.java)
            .isIgnoringBatteryOptimizations(c.packageName),
        "noticed" to (manager(c).getNotificationChannel(MailService.CHANNEL)?.importance !=
            NotificationManager.IMPORTANCE_NONE),
    )

    private fun handle(app: Context, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "secure" -> {
                secure = call.arguments == true
                activity?.secure(secure)
                result.success(null)
            }
            "status" -> result.success(status(app))
            "leave" -> {
                Lock.leave(app, (call.arguments as Number).toLong())
                result.success(null)
            }
            "back" -> result.success(Lock.back(app))
            "enable" -> askPermission(33, Manifest.permission.POST_NOTIFICATIONS) {
                if (manager(app).areNotificationsEnabled()) {
                    preferences(app).edit().putBoolean("on", true).apply()
                    MailService.start(app)
                }
                result.success(status(app))
            }
            "disable" -> {
                preferences(app).edit().putBoolean("on", false).apply()
                MailService.stop(app)
                result.success(status(app))
            }
            "battery" -> {
                show(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, app)
                result.success(null)
            }
            "details" -> {
                show(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, app)
                result.success(null)
            }
            "notice" -> {
                // Android demands the notice, and only the user can hide it.
                MailService.createChannel(app)
                activity?.startActivity(
                    Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, app.packageName)
                        .putExtra(Settings.EXTRA_CHANNEL_ID, MailService.CHANNEL),
                )
                result.success(null)
            }
            "hold" -> {
                hold(app)
                result.success(null)
            }
            "takeChat" -> {
                result.success(pendingChat)
                pendingChat = null
            }
            "posted" -> result.success(
                manager(app).activeNotifications.filter { it.id == MESSAGE_ID }.mapNotNull { it.tag },
            )
            "post" -> {
                post(app, call.argument("id")!!, call.argument("title")!!, call.argument("text")!!)
                result.success(null)
            }
            "cancel" -> {
                manager(app).cancel(call.arguments as String, MESSAGE_ID)
                result.success(null)
            }
            "headset" -> askForHeadset(app) { result.success(null) }
            else -> {
                if (Chip.handle(call, result) || Film.handle(app, call, result)) return
                if (CallPhone.handle(app, call)) result.success(null) else result.notImplemented()
            }
        }
    }

    /** Bluetooth headsets need a permission. Only asked for when one is there. */
    private fun askForHeadset(app: Context, then: () -> Unit) {
        val connected = app.getSystemService(AudioManager::class.java)
            .getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            .any { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP || it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }
        if (connected) askPermission(31, "android.permission.BLUETOOTH_CONNECT", then) else then()
    }

    /** Runs [then] at once when there is nothing to ask, or after the answer. */
    private fun askPermission(since: Int, name: String, then: () -> Unit) {
        val a = activity
        if (Build.VERSION.SDK_INT < since || a == null ||
            a.checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED
        ) {
            return then()
        }
        permissionAnswered()
        pendingPermission = then
        a.requestPermissions(arrayOf(name), PERMISSION_REQUEST)
    }

    private fun show(action: String, app: Context) {
        val a = activity ?: return
        try {
            a.startActivity(Intent(action, Uri.parse("package:${app.packageName}")))
        } catch (_: Exception) {
            // Some phones leave this screen out.
            a.startActivity(Intent(Settings.ACTION_SETTINGS))
        }
    }

    private const val MESSAGE_ID = 2

    private fun post(app: Context, id: String, title: String, text: String) {
        manager(app).createNotificationChannel(
            NotificationChannel(MESSAGES, "Messages", NotificationManager.IMPORTANCE_HIGH).apply {
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            },
        )
        fun build(title: String) = Notification.Builder(app, MESSAGES)
            .setSmallIcon(R.drawable.ic_notification)
            .setColor(0xff5b2a6e.toInt())
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setContentTitle(title)
            .setContentText(text)
        val open = Intent(app, MainActivity::class.java)
            // A different address per chat keeps the intents apart.
            .setData(Uri.fromParts("burrow-chat", id, null))
            .putExtra(EXTRA_CHAT, id)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        manager(app).notify(
            id,
            MESSAGE_ID,
            build(title)
                .setAutoCancel(true)
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                // Names stay off the lock screen when it hides private content.
                .setPublicVersion(build("Supi").build())
                .setContentIntent(
                    PendingIntent.getActivity(
                        app, 0, open,
                        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                    ),
                )
                .build(),
        )
    }
}
