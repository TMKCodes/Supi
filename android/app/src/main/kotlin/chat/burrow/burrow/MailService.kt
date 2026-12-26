package chat.burrow.burrow

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.SystemClock

/** Keeps the messenger connected to its relays while no screen is open. */
class MailService : Service() {
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val n = notice()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(1, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(1, n)
        }
        if (!Core.notificationsOn(this)) {
            stopSelf()
            return START_NOT_STICKY
        }
        running = true
        Core.check(this)
        schedule(this)
        return START_STICKY
    }

    override fun onDestroy() {
        running = false
        super.onDestroy()
    }

    private fun notice(): Notification {
        createChannel(this)
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentTitle("Waiting for messages")
            .setOngoing(true)
            .setContentIntent(
                PendingIntent.getActivity(
                    this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
                ),
            )
            .build()
    }

    companion object {
        const val CHANNEL = "background"

        fun createChannel(c: Context) =
            c.getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(
                    CHANNEL, "Background connection", NotificationManager.IMPORTANCE_MIN,
                ).apply { setShowBadge(false) },
            )

        private const val CHECK_EVERY = 15 * 60_000L
        private var running = false

        fun start(c: Context) {
            if (running) return
            try {
                c.startForegroundService(Intent(c, MailService::class.java))
            } catch (_: IllegalStateException) {
                // Android refused a start from the background. The next alarm,
                // restart or opening of the app tries again.
            }
        }

        fun stop(c: Context) {
            c.getSystemService(AlarmManager::class.java).cancel(alarm(c))
            c.stopService(Intent(c, MailService::class.java))
        }

        fun tick(c: Context) {
            if (!Core.notificationsOn(c)) return
            schedule(c)
            if (running) Core.check(c) else start(c)
        }

        private fun alarm(c: Context) = PendingIntent.getBroadcast(
            c, 0, Intent(c, WakeReceiver::class.java), PendingIntent.FLAG_IMMUTABLE,
        )

        /** Catches connections that died while the phone was asleep. */
        private fun schedule(c: Context) =
            c.getSystemService(AlarmManager::class.java).setAndAllowWhileIdle(
                AlarmManager.ELAPSED_REALTIME_WAKEUP,
                SystemClock.elapsedRealtime() + CHECK_EVERY,
                alarm(c),
            )
    }
}

/** Runs after the phone restarts, after an update, and every few minutes. */
class WakeReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = MailService.tick(context)
}
