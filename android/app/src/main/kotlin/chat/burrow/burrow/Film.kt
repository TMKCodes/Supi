package chat.burrow.burrow

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.FrameDropEffect
import androidx.media3.effect.Presentation
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.InAppMp4Muxer
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Makes a video small enough to send. Recording it anew also leaves out where
 * and with what it was taken.
 */
@OptIn(UnstableApi::class)
object Film {
    private const val SOUND = 96_000L
    private const val BEST = 1_800_000L
    private const val WORST = 220_000L

    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var running: Transformer? = null
    private var stop: (() -> Unit)? = null

    fun handle(app: Context, call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "film" -> prepare(app, File(call.argument<String>("path")!!), call.argument<Number>("limit")!!.toLong(), result)
            "filmStop" -> {
                stop?.invoke()
                result.success(null)
            }
            else -> return false
        }
        return true
    }

    private fun <T> read(file: File, use: (MediaMetadataRetriever) -> T): T {
        val r = MediaMetadataRetriever()
        return try {
            r.setDataSource(file.path)
            use(r)
        } finally {
            r.release()
        }
    }

    private fun MediaMetadataRetriever.number(key: Int) = extractMetadata(key)?.toLongOrNull() ?: 0

    private class Size(val width: Int, val height: Int, val ms: Long)

    private fun size(r: MediaMetadataRetriever): Size {
        val w = r.number(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH).toInt()
        val h = r.number(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT).toInt()
        val turned = r.number(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION) % 180 != 0L
        val ms = r.number(MediaMetadataRetriever.METADATA_KEY_DURATION)
        return if (turned) Size(h, w, ms) else Size(w, h, ms)
    }

    private fun prepare(app: Context, source: File, limit: Long, result: MethodChannel.Result) {
        if (stop != null) return result.error("busy", null, null)
        val output = File(app.cacheDir, "film-${System.nanoTime()}.mp4")
        var over = false
        fun finish(answer: () -> Unit) {
            if (over) return
            over = true
            running = null
            stop = null
            answer()
        }
        fun fail(code: String) = finish {
            output.delete()
            result.error(code, null, null)
        }
        stop = {
            running?.cancel()
            fail("stopped")
        }
        worker.execute {
            val from = runCatching { read(source, ::size) }.getOrNull()
            main.post {
                if (over) return@post
                if (from == null || from.ms <= 0 || min(from.width, from.height) <= 0) return@post fail("unreadable")
                // Leaves some room, as encoders do not hit the rate exactly.
                val rate = min(BEST, limit * 85 / 100 * 8 * 1000 / from.ms - SOUND)
                if (rate < WORST) return@post fail("long")
                try {
                    start(app, source, output, from, rate, ::fail) {
                        worker.execute {
                            val answer = runCatching { describe(output, limit) }
                            main.post {
                                answer.fold({ finish { result.success(it) } }, { fail(it.message ?: "failed") })
                            }
                        }
                    }
                } catch (_: Exception) {
                    fail("failed")
                }
            }
        }
    }

    private fun start(
        app: Context, source: File, output: File, from: Size, rate: Long,
        fail: (String) -> Unit, done: () -> Unit,
    ) {
        val side = if (rate >= 1_200_000) 720 else if (rate >= 600_000) 480 else 360
        val effects = mutableListOf<Effect>(FrameDropEffect.createDefaultFrameDropEffect(30f))
        if (min(from.width, from.height) > side) effects += Presentation.createForShortSide(side)
        val item = EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(source)))
            .setEffects(Effects(emptyList<AudioProcessor>(), effects))
            .build()
        val composition = Composition.Builder(EditedMediaItemSequence.Builder(item).build())
            .setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
            .build()
        val t = Transformer.Builder(app)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setEncoderFactory(
                DefaultEncoderFactory.Builder(app)
                    .setRequestedVideoEncoderSettings(
                        VideoEncoderSettings.Builder().setBitrate(rate.toInt()).build(),
                    )
                    .build(),
            )
            // Place, time and phone model stay out of the new file.
            .setMuxerFactory(InAppMp4Muxer.Factory { it.clear() })
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) = done()
                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) =
                    fail("failed")
            })
            .build()
        running = t
        t.start(composition, output.path)
        val holder = ProgressHolder()
        val watch = object : Runnable {
            override fun run() {
                if (running !== t) return
                if (t.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) Core.tell("film", holder.progress)
                main.postDelayed(this, 300)
            }
        }
        main.postDelayed(watch, 300)
    }

    /** What the message says about the finished video. */
    private fun describe(file: File, limit: Long): Map<String, Any?> = read(file) { r ->
        check(file.length() in 1..limit) { "long" }
        check(r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_LOCATION) == null) { "place" }
        val s = size(r)
        mapOf(
            "path" to file.path,
            "width" to s.width,
            "height" to s.height,
            "seconds" to max(1, (s.ms / 1000.0).roundToInt()),
            "still" to still(r, s),
        )
    }

    private fun still(r: MediaMetadataRetriever, s: Size): ByteArray? {
        val at = min(s.ms * 100, 1_000_000)
        val scale = min(1f, 400f / max(s.width, s.height))
        val w = max(1, (s.width * scale).toInt())
        val h = max(1, (s.height * scale).toInt())
        val option = MediaMetadataRetriever.OPTION_CLOSEST_SYNC
        val full = (if (Build.VERSION.SDK_INT >= 27) r.getScaledFrameAtTime(at, option, w, h) else r.getFrameAtTime(at, option))
            ?: return null
        val small = if (max(full.width, full.height) > 400) Bitmap.createScaledBitmap(full, w, h, true) else full
        for (quality in intArrayOf(70, 50, 30, 15)) {
            val out = ByteArrayOutputStream()
            small.compress(Bitmap.CompressFormat.JPEG, quality, out)
            if (out.size() <= 12_000) return out.toByteArray()
        }
        return null
    }
}
