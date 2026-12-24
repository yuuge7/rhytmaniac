package com.rhytmaniac.rhytmaniac

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.roundToLong

object MediaTools {

    /**
     * Longest audio accepted. The analysis holds all of it in memory; much
     * more than this and Android kills the app halfway.
     */
    private const val MAX_MINUTES = 90
    const val TOO_LONG = "This file is longer than $MAX_MINUTES minutes"

    /** Longest side of a saved cover, in pixels. */
    private const val COVER_SIDE = 720

    /**
     * Decodes the first audio track of [path] (MP4, M4A, MP3, WAV, OGG, FLAC...)
     * to mono signed 16-bit little-endian PCM at [targetRate], written to [dest].
     *
     * Output buffers are placed by their presentation timestamps, so encoder
     * priming and gaps line up with what the player (also PTS-based) plays.
     */
    fun decodeToMonoPcm16(path: String, dest: String, targetRate: Int, progress: (Double) -> Unit): Map<String, Any> {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(path)
            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (!mime.startsWith("audio/")) continue
                extractor.selectTrack(i)
                val codec = MediaCodec.createDecoderByType(mime)
                try {
                    codec.configure(format, null, null, 0)
                    codec.start()
                    return decodeTrack(extractor, codec, format, mime, dest, targetRate, progress)
                } finally {
                    // Releasing works from any state, also after an error.
                    codec.release()
                }
            }
            throw IllegalArgumentException("This file has no audio track")
        } finally {
            extractor.release()
        }
    }

    private fun checkedRate(rate: Int): Int {
        require(rate in 1..768_000) { "Unusable sample rate: $rate" }
        return rate
    }

    private fun decodeTrack(
        extractor: MediaExtractor,
        codec: MediaCodec,
        format: MediaFormat,
        mime: String,
        dest: String,
        targetRate: Int,
        progress: (Double) -> Unit,
    ): Map<String, Any> {
        val durationUs = if (format.containsKey(MediaFormat.KEY_DURATION)) format.getLong(MediaFormat.KEY_DURATION) else 0L
        if (durationUs > MAX_MINUTES * 60_000_000L) throw IllegalArgumentException(TOO_LONG)
        var srcRate = checkedRate(format.getInteger(MediaFormat.KEY_SAMPLE_RATE))
        var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        var encoding = AudioFormat.ENCODING_PCM_16BIT
        // Uncompressed audio passes through the decoder as it is.
        if (mime == MediaFormat.MIMETYPE_AUDIO_RAW && format.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
            encoding = format.getInteger(MediaFormat.KEY_PCM_ENCODING)
        }

        BufferedOutputStream(FileOutputStream(dest), 1 shl 16).use { out ->
            val writer = Pcm16Writer(out, MAX_MINUTES * 60L * targetRate)
            var resampler = StreamResampler(srcRate, targetRate) { writer.write(it) }
            var consumedFrames = 0L
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false
            var lastReported = -1.0
            while (!outputDone) {
                if (!inputDone) {
                    val inIdx = codec.dequeueInputBuffer(10_000)
                    if (inIdx >= 0) {
                        val buf = codec.getInputBuffer(inIdx)!!
                        val size = extractor.readSampleData(buf, 0)
                        if (size < 0) {
                            codec.queueInputBuffer(inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            codec.queueInputBuffer(inIdx, 0, size, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                val outIdx = codec.dequeueOutputBuffer(info, 10_000)
                if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val f = codec.outputFormat
                    val newRate = checkedRate(f.getInteger(MediaFormat.KEY_SAMPLE_RATE))
                    channels = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                    if (f.containsKey(MediaFormat.KEY_PCM_ENCODING)) encoding = f.getInteger(MediaFormat.KEY_PCM_ENCODING)
                    if (newRate != srcRate) {
                        // The same moment, counted in frames of the new rate.
                        consumedFrames = consumedFrames * newRate / srcRate
                        srcRate = newRate
                        resampler = StreamResampler(srcRate, targetRate) { writer.write(it) }
                    }
                } else if (outIdx >= 0) {
                    val buf = codec.getOutputBuffer(outIdx)!!
                    if (info.size > 0) {
                        buf.position(info.offset)
                        buf.limit(info.offset + info.size)
                        val mono = toMono(buf.slice().order(ByteOrder.nativeOrder()), channels, encoding)
                        var start = 0
                        val ptsFrame = (info.presentationTimeUs * srcRate / 1_000_000.0).roundToLong()
                        val drift = ptsFrame - consumedFrames
                        if (drift > 2) {
                            // Gap in the stream: pad with silence.
                            for (i in 0L until drift) resampler.push(0f)
                            consumedFrames += drift
                        } else if (drift < -2) {
                            // Overlap (e.g. negative-timestamp priming): drop it.
                            start = (-drift).coerceAtMost(mono.size.toLong()).toInt()
                        }
                        for (i in start until mono.size) resampler.push(mono[i])
                        consumedFrames += (mono.size - start)
                    }
                    codec.releaseOutputBuffer(outIdx, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) outputDone = true
                    if (durationUs > 0) {
                        val p = (info.presentationTimeUs.toDouble() / durationUs).coerceIn(0.0, 1.0)
                        if (p - lastReported >= 0.02) {
                            lastReported = p
                            progress(p)
                        }
                    }
                }
            }
            writer.flush()
            progress(1.0)
            return mapOf(
                "sampleRate" to targetRate,
                "samples" to writer.count,
                "durationMs" to writer.count * 1000.0 / targetRate,
                "sourceRate" to srcRate,
                "channels" to channels,
            )
        }
    }

    // AudioFormat has names for these from Android 12 on.
    private const val ENCODING_PCM_24BIT_PACKED = 21
    private const val ENCODING_PCM_32BIT = 22

    /** Averages the channels of interleaved samples into -1..1. */
    private fun toMono(buf: ByteBuffer, channels: Int, encoding: Int): FloatArray {
        val ch = max(1, channels)
        fun mix(samples: Int, at: (Int) -> Float) = FloatArray(samples / ch) { f ->
            var s = 0f
            for (c in 0 until ch) s += at(f * ch + c)
            s / ch
        }
        return when (encoding) {
            AudioFormat.ENCODING_PCM_FLOAT -> buf.asFloatBuffer().let { b -> mix(b.remaining()) { b.get(it) } }
            AudioFormat.ENCODING_PCM_8BIT -> mix(buf.remaining()) { ((buf.get(it).toInt() and 0xFF) - 128) / 128f }
            ENCODING_PCM_24BIT_PACKED -> mix(buf.remaining() / 3) {
                val i = it * 3
                // The top byte carries the sign.
                val v = (buf.get(i + 2).toInt() shl 16) or
                    ((buf.get(i + 1).toInt() and 0xFF) shl 8) or
                    (buf.get(i).toInt() and 0xFF)
                v / 8388608f
            }
            ENCODING_PCM_32BIT -> buf.asIntBuffer().let { b -> mix(b.remaining()) { b.get(it) / 2147483648f } }
            else -> buf.asShortBuffer().let { b -> mix(b.remaining()) { b.get(it) / 32768f } }
        }
    }

    /** Embedded art at about the size it's kept in; originals can be huge. */
    private fun decodeCover(art: ByteArray): Bitmap? {
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(art, 0, art.size, options)
        var sample = 1
        while (max(options.outWidth, options.outHeight) / (sample * 2) >= COVER_SIDE) sample *= 2
        return BitmapFactory.decodeByteArray(art, 0, art.size, BitmapFactory.Options().apply { inSampleSize = sample })
    }

    /** Title, artist, duration, video flag, and a cover image if one exists. */
    fun readMetadata(path: String, coverPath: String): Map<String, Any?> {
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(path)
            val title = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE)
            val artist = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ARTIST)
                ?: r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ALBUMARTIST)
            val duration = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            val hasVideo = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO) == "yes"
            var cover: Bitmap? = null
            val art = r.embeddedPicture
            if (art != null) cover = decodeCover(art)
            if (cover == null && hasVideo) {
                val at = (duration * 1000L * 0.3).toLong()
                cover = r.getFrameAtTime(at, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            }
            var coverSaved = false
            if (cover != null) {
                val scaled = scaleDown(cover, COVER_SIDE)
                File(coverPath).parentFile?.mkdirs()
                FileOutputStream(coverPath).use { scaled.compress(Bitmap.CompressFormat.JPEG, 86, it) }
                coverSaved = true
            }
            return mapOf(
                "title" to title,
                "artist" to artist,
                "durationMs" to duration.toDouble(),
                "hasVideo" to hasVideo,
                "cover" to coverSaved,
            )
        } finally {
            r.release()
        }
    }

    private fun scaleDown(b: Bitmap, maxSide: Int): Bitmap {
        val longest = max(b.width, b.height)
        if (longest <= maxSide) return b
        val s = maxSide.toFloat() / longest
        return Bitmap.createScaledBitmap(b, (b.width * s).roundToInt(), (b.height * s).roundToInt(), true)
    }
}

/** Streaming linear resampler with a box pre-filter when downsampling. */
class StreamResampler(srcRate: Int, dstRate: Int, private val sink: (Float) -> Unit) {
    private val step = srcRate.toDouble() / dstRate
    private val boxLen = if (step >= 1.5) step.roundToInt() else 1
    private val ring = FloatArray(boxLen)
    private var ringPos = 0
    private var ringSum = 0f
    private var ringFill = 0
    private var index = -1L
    private var prev = 0f
    private var t = 0.0

    fun push(x: Float) {
        val y = if (boxLen == 1) x else {
            ringSum += x - ring[ringPos]
            ring[ringPos] = x
            ringPos = (ringPos + 1) % boxLen
            if (ringFill < boxLen) ringFill++
            ringSum / ringFill
        }
        index++
        while (t <= index) {
            val frac = (t - (index - 1)).toFloat()
            sink(prev + (y - prev) * frac)
            t += step
        }
        prev = y
    }
}

class Pcm16Writer(private val out: BufferedOutputStream, private val maxSamples: Long) {
    private val buffer = ByteBuffer.allocate(16384).order(ByteOrder.LITTLE_ENDIAN)
    var count = 0L
        private set

    fun write(sample: Float) {
        // Broken timestamps can ask for hours of silence.
        require(count < maxSamples) { MediaTools.TOO_LONG }
        val v = (sample.coerceIn(-1f, 1f) * 32767f).roundToInt().toShort()
        buffer.putShort(v)
        count++
        if (!buffer.hasRemaining()) flush()
    }

    fun flush() {
        if (buffer.position() > 0) {
            out.write(buffer.array(), 0, buffer.position())
            buffer.clear()
        }
    }
}
