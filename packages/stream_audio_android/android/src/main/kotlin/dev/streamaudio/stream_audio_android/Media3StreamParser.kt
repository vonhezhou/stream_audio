package dev.streamaudio.stream_audio_android

import androidx.media3.common.C
import androidx.media3.common.DataReader
import androidx.media3.common.Format
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.extractor.BoundedId3Peeker
import androidx.media3.extractor.DefaultExtractorInput
import androidx.media3.extractor.DiscardingTrackOutput
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorInput
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.PositionHolder
import androidx.media3.extractor.SeekMap
import androidx.media3.extractor.TrackOutput
import androidx.media3.extractor.mp3.BoundedMp3Extractor
import androidx.media3.extractor.ts.AdtsExtractor
import java.io.EOFException
import java.io.InterruptedIOException

/** Media3 owns codec/tag syntax. One private reader worker can wait for network
 * input or a single output packet; feed/poll/cancel never wait for capacity. */
internal class Media3StreamParser(private val kind: String, val capacity: Int) {
    @Suppress("PLATFORM_CLASS_MAPPED_TO_KOTLIN") // JVM monitor wait/notify for cancellable reads.
    private val lock = Object()
    private var ring = ByteArray(capacity)
    private var head = 0
    private var count = 0
    private var ended = false
    private var cancelled = false
    private var received = false
    private var produced = false
    private var worker: Thread? = null
    private var output: EncodedPacket? = null
    private var error: StreamFailure? = null
    private var currentFormat: EncodedFormat? = null
    private var configBytes: List<ByteArray> = emptyList()
    private var done = false
    val size: Int get() = synchronized(lock) { count + (output?.bytes?.size ?: 0) }
    val format: EncodedFormat? get() = synchronized(lock) { currentFormat }
    val initializationData: List<ByteArray> get() = synchronized(lock) { configBytes }
    val finished: Boolean get() = synchronized(lock) { error?.let { throw it }; done && output == null }

    fun append(bytes: ByteArray, offset: Int, limit: Int = Int.MAX_VALUE): Int = synchronized(lock) {
        if (error != null || cancelled || ended) return@synchronized 0
        val accepted = minOf(bytes.size - offset, (capacity - count - (output?.bytes?.size ?: 0)).coerceAtLeast(0), limit.coerceAtLeast(0))
        if (accepted > 0) {
            val tail = (head + count) % capacity
            val first = minOf(accepted, capacity - tail)
            bytes.copyInto(ring, tail, offset, offset + first)
            bytes.copyInto(ring, 0, offset + first, offset + accepted)
            count += accepted; received = true
            lock.notifyAll()
        }
        accepted
    }

    fun next(eof: Boolean): EncodedPacket? = synchronized(lock) {
        if (cancelled) return@synchronized null
        if (eof) { ended = true; lock.notifyAll() }
        if (worker == null) {
            worker = Thread({ extract() }, "stream-audio-parser").also { it.start() }
        }
        error?.let { throw it }
        val packet = output
        output = null
        if (packet != null) lock.notifyAll()
        packet
    }

    fun clear() {
        val thread = synchronized(lock) {
            cancelled = true; output = null; lock.notifyAll(); worker
        }
        thread?.join() // Called only on the codec worker, never the Flutter/UI thread.
        synchronized(lock) { ring = ByteArray(0); count = 0; configBytes = emptyList() }
    }

    private val reader = DataReader { target, offset, length ->
        synchronized(lock) {
            if (length == 0) return@DataReader 0
            while (count == 0 && !ended && !cancelled) lock.wait()
            if (cancelled) throw InterruptedIOException("Parser cancelled")
            if (count == 0) return@DataReader C.RESULT_END_OF_INPUT
            val amount = minOf(length, count)
            val first = minOf(amount, capacity - head)
            ring.copyInto(target, offset, head, head + first)
            ring.copyInto(target, offset + first, 0, amount - first)
            head = (head + amount) % capacity; count -= amount
            amount
        }
    }

    private fun extract() {
        val extractor: Extractor = if (kind == "mp3") {
            BoundedMp3Extractor(BoundedMp3Extractor.FLAG_DISABLE_ID3_METADATA).apply { disableSeeking() }
        } else AdtsExtractor()
        try {
            val track = AudioTrack()
            extractor.init(object : ExtractorOutput {
                override fun track(id: Int, type: Int): TrackOutput = if (type == C.TRACK_TYPE_AUDIO) track else DiscardingTrackOutput()
                override fun endTracks() {}
                override fun seekMap(seekMap: SeekMap) {}
            })
            val input = BoundedInput(DefaultExtractorInput(reader, 0, C.LENGTH_UNSET.toLong()))
            val seek = PositionHolder()
            while (true) {
                when (extractor.read(input, seek)) {
                    Extractor.RESULT_END_OF_INPUT -> break
                    Extractor.RESULT_SEEK -> throw StreamFailure("unsupportedFormat", "Parser requested seeking on live input")
                }
                synchronized(lock) { if (cancelled) throw InterruptedIOException("Parser cancelled") }
            }
            // A declared MP3 end may precede network EOF. Keep accepting/discarding
            // remaining source bytes so library EOF cannot complete an open stream.
            val discard = ByteArray(4096)
            while (reader.read(discard, 0, discard.size) != C.RESULT_END_OF_INPUT) { /* drain */ }
            synchronized(lock) {
                if (received && !produced) throw StreamFailure("malformedInput", "No decodable packets")
            }
        } catch (failure: Exception) {
            synchronized(lock) {
                if (!cancelled) error = when (failure) {
                    is StreamFailure -> failure
                    is BoundedId3Peeker.LimitExceededException -> StreamFailure("inputTooLarge", failure.message ?: "ID3 budget exceeded")
                    else -> StreamFailure("malformedInput", "Media3 parser: $failure")
                }
            }
        } finally {
            extractor.release()
            synchronized(lock) { done = true; lock.notifyAll() }
        }
    }

    private inner class AudioTrack : TrackOutput {
        private val sample = ByteArray(65536)
        private var used = 0
        override fun format(format: Format) {
            if (format.sampleRate !in 8000..192000 || format.channelCount !in 1..2 ||
                format.sampleMimeType != if (kind == "mp3") "audio/mpeg" else "audio/mp4a-latm")
                throw StreamFailure("unsupportedFormat", "Unsupported Media3 audio format")
            if (format.initializationData.sumOf { it.size.toLong() } > 65536)
                throw StreamFailure("inputTooLarge", "Decoder configuration exceeds 64 KiB")
            val next = EncodedFormat(format.sampleRate, format.channelCount, 0)
            synchronized(lock) {
                if (currentFormat != null && currentFormat != next)
                    throw StreamFailure("unsupportedFormat", "Stream format changed")
                currentFormat = next
                configBytes = format.initializationData.map { it.copyOf() }
            }
        }
        private fun reserve(length: Int, part: Int) {
            if (part != TrackOutput.SAMPLE_DATA_PART_MAIN || length < 0 || length > sample.size - used)
                throw StreamFailure("inputTooLarge", "Encoded sample exceeds 64 KiB")
        }
        override fun sampleData(input: DataReader, length: Int, allowEndOfInput: Boolean, sampleDataPart: Int): Int {
            reserve(length, sampleDataPart)
            val result = input.read(sample, used, length)
            if (result == C.RESULT_END_OF_INPUT) {
                if (!allowEndOfInput) throw EOFException()
            } else used += result
            return result
        }
        override fun sampleData(data: ParsableByteArray, length: Int, sampleDataPart: Int) {
            reserve(length, sampleDataPart)
            data.readBytes(sample, used, length); used += length
        }
        override fun sampleMetadata(timeUs: Long, flags: Int, size: Int, offset: Int, cryptoData: TrackOutput.CryptoData?) {
            if (offset != 0 || size != used || size <= 0 || cryptoData != null)
                throw StreamFailure("malformedInput", "Unexpected Media3 sample metadata")
            synchronized(lock) {
                while (output != null && !cancelled) lock.wait()
                if (cancelled) throw InterruptedIOException("Parser cancelled")
                val format = currentFormat ?: throw StreamFailure("malformedInput", "Sample before format")
                output = EncodedPacket(sample.copyOf(size), format, timeUs)
                produced = true
            }
            used = 0
        }
    }

    /** Limit generic lookahead before DefaultExtractorInput grows its buffer.
     * The upstream ID3 cap separately acts BEFORE allocating its tag byte[]. */
    private class BoundedInput(private val input: ExtractorInput) : ExtractorInput by input {
        private fun check(length: Int) {
            if (length < 0 || input.peekPosition - input.position + length > 524288)
                throw StreamFailure("inputTooLarge", "Parser lookahead exceeds 512 KiB")
        }
        override fun peek(target: ByteArray, offset: Int, length: Int): Int { check(length); return input.peek(target, offset, length) }
        override fun peekFully(target: ByteArray, offset: Int, length: Int, allowEndOfInput: Boolean): Boolean { check(length); return input.peekFully(target, offset, length, allowEndOfInput) }
        override fun peekFully(target: ByteArray, offset: Int, length: Int) { check(length); input.peekFully(target, offset, length) }
        override fun advancePeekPosition(length: Int, allowEndOfInput: Boolean): Boolean { check(length); return input.advancePeekPosition(length, allowEndOfInput) }
        override fun advancePeekPosition(length: Int) { check(length); input.advancePeekPosition(length) }
    }
}
