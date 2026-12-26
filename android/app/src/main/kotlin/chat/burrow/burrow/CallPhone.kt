package chat.burrow.burrow

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Person
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.os.Build
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import io.flutter.plugin.common.MethodCall

/** What a call needs from the phone besides sound: ringing, lock screen, power. */
@SuppressLint("StaticFieldLeak") // Only ever holds the application.
object CallPhone {
    const val EXTRA_ANSWER = "answer"
    private const val INCOMING = 3
    const val ONGOING = 4
    private const val LONGEST_CALL = 6 * 3600_000L

    /** Whether the call may be seen without unlocking. */
    var overLock = false
        private set

    /** The person being talked to while a call is on. */
    var talkingTo: String? = null
        private set

    private var player: MediaPlayer? = null
    private var ringing = false
    private var near: PowerManager.WakeLock? = null
    private var awake: PowerManager.WakeLock? = null

    private fun manager(c: Context) = c.getSystemService(NotificationManager::class.java)

    fun handle(app: Context, call: MethodCall): Boolean {
        when (call.method) {
            "ring" -> {
                showOverLock(true)
                ring(app)
                if (call.argument<Boolean>("post") == true) {
                    announce(app, call.argument("id")!!, call.argument("title")!!, call.argument("text")!!)
                } else {
                    manager(app).cancel(INCOMING)
                }
            }
            "ringStop" -> quiet(app)
            "overLock" -> showOverLock(call.arguments == true)
            "near" -> near(app, call.arguments == true)
            "bright" -> bright(call.arguments == true)
            "callOn" -> {
                talkingTo = call.arguments as String
                showOverLock(true)
                if (awake == null) {
                    awake = app.getSystemService(PowerManager::class.java)
                        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "burrow:call")
                        .apply { acquire(LONGEST_CALL) }
                }
                serve(app)
            }
            "callOff" -> {
                talkingTo = null
                quiet(app)
                near(app, false)
                bright(false)
                showOverLock(false)
                awake?.let { if (it.isHeld) it.release() }
                awake = null
                app.stopService(Intent(app, CallService::class.java))
            }
            else -> return false
        }
        return true
    }

    private fun showOverLock(on: Boolean) {
        overLock = on
        Core.activity?.overLock(on)
    }

    /** Whether the screen stays on, because there is a picture to see. */
    var isBright = false
        private set

    private fun bright(on: Boolean) {
        isBright = on
        Core.activity?.bright(on)
    }

    /** Keeps the microphone open when the app leaves the screen. */
    fun serve(c: Context) {
        if (talkingTo == null || CallService.running) return
        try {
            c.startService(Intent(c, CallService::class.java))
        } catch (_: IllegalStateException) {
            // Not visible yet. Tried again when it is.
        }
    }

    // Turns the screen off at the ear.
    private fun near(app: Context, on: Boolean) {
        val power = app.getSystemService(PowerManager::class.java)
        if (on && near == null && talkingTo != null &&
            power.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)
        ) {
            near = power.newWakeLock(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, "burrow:near")
                .apply { acquire(LONGEST_CALL) }
        } else if (!on) {
            near?.let { if (it.isHeld) it.release(PowerManager.RELEASE_FLAG_WAIT_FOR_NO_PROXIMITY) }
            near = null
        }
    }

    // Played here and not by the notification, so that it also rings while the
    // app is open or notifications are not allowed.
    private fun ring(app: Context) {
        if (ringing) return
        ringing = true
        Core.hold(app, 65_000)
        val mode = app.getSystemService(AudioManager::class.java).ringerMode
        val sound = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        if (mode != AudioManager.RINGER_MODE_SILENT) {
            @Suppress("DEPRECATION")
            app.getSystemService(Vibrator::class.java)
                .vibrate(VibrationEffect.createWaveform(longArrayOf(0, 900, 1100), 0), sound)
        }
        if (mode != AudioManager.RINGER_MODE_NORMAL) return
        val tone = RingtoneManager.getActualDefaultRingtoneUri(app, RingtoneManager.TYPE_RINGTONE) ?: return
        val p = MediaPlayer()
        try {
            p.setAudioAttributes(sound)
            p.setDataSource(app, tone)
            p.isLooping = true
            p.setOnPreparedListener { if (player === p) p.start() }
            p.setOnErrorListener { _, _, _ -> true }
            player = p
            p.prepareAsync()
        } catch (_: Exception) {
            // The phone still vibrates and shows the call.
            p.release()
            player = null
        }
    }

    private fun quiet(app: Context) {
        manager(app).cancel(INCOMING)
        if (!ringing) return
        ringing = false
        player?.release()
        player = null
        app.getSystemService(Vibrator::class.java).cancel()
    }

    private fun open(app: Context, code: Int, answer: Boolean) = PendingIntent.getActivity(
        app, code,
        Intent(app, MainActivity::class.java)
            .setAction("burrow.call.$code")
            .putExtra(EXTRA_ANSWER, answer)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )

    fun hangUp(app: Context): PendingIntent = PendingIntent.getBroadcast(
        app, 3, Intent(app, HangUpReceiver::class.java), PendingIntent.FLAG_IMMUTABLE,
    )

    fun builder(app: Context, channel: String): Notification.Builder =
        Notification.Builder(app, channel)
            .setSmallIcon(R.drawable.ic_notification)
            .setColor(0xff5b2a6e.toInt())
            .setCategory(Notification.CATEGORY_CALL)
            .setOngoing(true)

    private fun announce(app: Context, id: String, name: String, text: String) {
        manager(app).createNotificationChannel(
            NotificationChannel("calls", "Incoming calls", NotificationManager.IMPORTANCE_HIGH).apply {
                setSound(null, null)
                lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            },
        )
        val show = open(app, 1, false)
        val answer = open(app, 2, true)
        val n = builder(app, "calls")
            .setContentTitle(name)
            .setContentText(text)
            .setContentIntent(show)
            .setFullScreenIntent(show, true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(
                builder(app, "calls").setContentTitle("Supi").setContentText("Incoming call").build(),
            )
        if (Build.VERSION.SDK_INT >= 31) {
            val person = Person.Builder().setName(name).setKey(id).setImportant(true).build()
            n.setStyle(Notification.CallStyle.forIncomingCall(person, hangUp(app), answer))
        } else {
            n.addAction(Notification.Action.Builder(null, "Decline", hangUp(app)).build())
            n.addAction(Notification.Action.Builder(null, "Answer", answer).build())
        }
        manager(app).notify(INCOMING, n.build())
    }
}

/** Shows that a call is on and keeps the microphone open for it. */
class CallService : Service() {
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val name = CallPhone.talkingTo
        if (name == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel("call", "Current call", NotificationManager.IMPORTANCE_LOW),
        )
        val n = CallPhone.builder(this, "call")
            .setContentTitle(name)
            .setContentText("Current call")
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(CallPhone.builder(this, "call").setContentTitle("Current call").build())
            .setContentIntent(
                PendingIntent.getActivity(
                    this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
                ),
            )
            .addAction(Notification.Action.Builder(null, "Hang up", CallPhone.hangUp(this)).build())
            .build()
        try {
            if (Build.VERSION.SDK_INT >= 30) {
                startForeground(CallPhone.ONGOING, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(CallPhone.ONGOING, n)
            }
            running = true
        } catch (_: Exception) {
            // Refused while the app is not visible. Tried again when it is.
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        running = false
        super.onDestroy()
    }

    companion object {
        var running = false
            private set
    }
}

/** Declines or ends the call from its notification. */
class HangUpReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = Core.tell("hangUp")
}
