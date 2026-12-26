package chat.burrow.burrow

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
import android.view.WindowManager.LayoutParams.FLAG_SECURE
import android.view.WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED
import android.view.WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Core.activity = this
        // Protected until the stored preference has been read.
        secure(Core.secure)
        overLock(CallPhone.overLock)
        bright(CallPhone.isBright)
        if (savedInstanceState == null) openChat(intent)
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine = Core.engine(context)

    // The messenger outlives the screen. Never let whoever started the
    // activity decide otherwise.
    override fun shouldDestroyEngineWithHost() = false

    override fun onStart() {
        super.onStart()
        if (Core.notificationsOn(this)) MailService.start(this)
    }

    override fun onResume() {
        super.onResume()
        // Android allows the microphone service only from a visible app.
        CallPhone.serve(this)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        openChat(intent)
    }

    override fun onDestroy() {
        if (Core.activity === this) Core.activity = null
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(code: Int, names: Array<String>, grants: IntArray) {
        super.onRequestPermissionsResult(code, names, grants)
        if (code == Core.PERMISSION_REQUEST) Core.permissionAnswered()
    }

    fun secure(on: Boolean) {
        if (on) window.addFlags(FLAG_SECURE) else window.clearFlags(FLAG_SECURE)
    }

    fun bright(on: Boolean) {
        if (on) window.addFlags(FLAG_KEEP_SCREEN_ON) else window.clearFlags(FLAG_KEEP_SCREEN_ON)
    }

    /** Lets a call, and only a call, be seen without unlocking the phone. */
    fun overLock(on: Boolean) {
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(on)
            setTurnScreenOn(on)
        } else {
            @Suppress("DEPRECATION")
            val flags = FLAG_SHOW_WHEN_LOCKED or FLAG_TURN_SCREEN_ON
            if (on) window.addFlags(flags) else window.clearFlags(flags)
        }
    }

    private fun openChat(intent: Intent?) {
        // The same intent comes back when the activity is made anew.
        if (intent?.getBooleanExtra(CallPhone.EXTRA_ANSWER, false) == true) {
            intent.removeExtra(CallPhone.EXTRA_ANSWER)
            Core.tell("answer")
        }
        intent?.getStringExtra(Core.EXTRA_CHAT)?.let(Core::openChat)
    }
}
