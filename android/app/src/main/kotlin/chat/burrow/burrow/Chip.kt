package chat.burrow.burrow

import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import java.util.UUID
import java.util.concurrent.Executors
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey

/**
 * Keys that never leave the security chip of the phone. The passphrase goes
 * through one of them, so it cannot be guessed on another computer.
 */
object Chip {
    private const val PREFIX = "supi-lock-"
    private const val MAC = "HmacSHA256"
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    fun handle(call: MethodCall, result: MethodChannel.Result): Boolean {
        val work: () -> Any? = when (call.method) {
            "chipMake" -> ::make
            "chipRun" -> {
                { run(call.argument("name")!!, call.argument("input")!!, call.argument("rounds")!!) }
            }
            "chipKeep" -> {
                {
                    keepOnly(call.arguments as String?)
                    null // Flutter cannot send Unit.
                }
            }
            else -> return false
        }
        worker.execute {
            val answer = runCatching(work)
            main.post {
                answer.fold({ result.success(it) }, { result.error("chip", it.javaClass.simpleName, null) })
            }
        }
        return true
    }

    private fun store() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun make(): Map<String, Any> {
        val name = PREFIX + UUID.randomUUID()
        // A separate chip where the phone has one, else the protected part of
        // the processor.
        if (Build.VERSION.SDK_INT < 28 || !generate(name, true)) generate(name, false)
        val mac = mac(name)
        var x = ByteArray(32)
        var rounds = 0
        val start = SystemClock.elapsedRealtime()
        while (SystemClock.elapsedRealtime() - start < 500) {
            x = mac.doFinal(x)
            rounds++
        }
        return mapOf("name" to name, "rounds" to maxOf(rounds, 5))
    }

    private fun generate(name: String, strongBox: Boolean): Boolean {
        val spec = KeyGenParameterSpec.Builder(name, KeyProperties.PURPOSE_SIGN)
        if (strongBox && Build.VERSION.SDK_INT >= 28) spec.setIsStrongBoxBacked(true)
        return try {
            KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, "AndroidKeyStore")
                .apply { init(spec.build()) }
                .generateKey()
            true
        } catch (e: Exception) {
            if (strongBox && Build.VERSION.SDK_INT >= 28 && e is StrongBoxUnavailableException) false else throw e
        }
    }

    private fun mac(name: String) =
        Mac.getInstance(MAC).apply { init(store().getKey(name, null) as SecretKey) }

    private fun run(name: String, input: ByteArray, rounds: Int): ByteArray {
        val mac = mac(name)
        var x = input
        repeat(rounds) { x = mac.doFinal(x) }
        return x
    }

    private fun keepOnly(name: String?) {
        val s = store()
        s.aliases().toList().filter { it.startsWith(PREFIX) && it != name }.forEach(s::deleteEntry)
    }
}
