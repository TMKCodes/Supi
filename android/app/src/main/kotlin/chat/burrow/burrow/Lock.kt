package chat.burrow.burrow

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.SystemClock

/** Tells the messenger when the user has been away long enough, see lock.dart. */
object Lock {
    /** On a clock that runs while the phone sleeps and that nobody can change. */
    private var deadline = Long.MAX_VALUE

    private fun alarm(c: Context) = PendingIntent.getBroadcast(
        c, 0, Intent(c, LockReceiver::class.java), PendingIntent.FLAG_IMMUTABLE,
    )

    fun leave(c: Context, ms: Long) {
        deadline = SystemClock.elapsedRealtime() + ms
        c.getSystemService(AlarmManager::class.java)
            .setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, deadline, alarm(c))
    }

    /** Whether the user is back too late. */
    fun back(c: Context): Boolean {
        val late = SystemClock.elapsedRealtime() >= deadline
        deadline = Long.MAX_VALUE
        c.getSystemService(AlarmManager::class.java).cancel(alarm(c))
        return late
    }
}

class LockReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        Core.hold(context)
        // Nothing to do if the process was gone, as a new one starts locked.
        Core.tell("lock")
    }
}
