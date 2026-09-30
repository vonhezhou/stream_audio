package dev.streamaudio.stream_audio_android

import java.io.File
import org.junit.Assume.assumeTrue
import org.junit.Test

/** Opt-in host JVM microbenchmark; not an Android ART or playback measurement. */
class FramerBenchmarkTest {
    private fun run(data: ByteArray, kind: String, chunk: Int, rounds: Int): Pair<Int, Long> {
        var count = 0
        var checksum = 0L
        repeat(rounds) {
            val parser = CompressedFramer(kind, 8192)
            var offset = 0
            while (offset < data.size) {
                val n = parser.append(data, offset, minOf(chunk, data.size - offset))
                check(n > 0)
                offset += n
                while (true) {
                    val packet = parser.next(false) ?: break
                    count++
                    checksum += packet.bytes.size + (packet.bytes.first().toInt() and 255) +
                        (packet.bytes.last().toInt() and 255)
                }
            }
            while (true) {
                val packet = parser.next(true) ?: break
                count++
                checksum += packet.bytes.size + (packet.bytes.first().toInt() and 255) +
                    (packet.bytes.last().toInt() and 255)
            }
        }
        return count to checksum
    }

    @Test fun framingThroughput() {
        assumeTrue(System.getenv("M6_BENCHMARK") == "1")
        val root = generateSequence(File(System.getProperty("user.dir")!!).absoluteFile) { it.parentFile }
            .first { File(it, "example/assets/audio/tone.aac").exists() }
        val rounds = System.getenv("M6_ROUNDS")?.toInt() ?: 1000
        require(rounds > 0)
        for (name in listOf("tone", "tone_stereo")) {
            for ((kind, ext) in listOf("mp3" to "mp3", "adts" to "aac")) {
                val data = File(root, "example/assets/audio/$name.$ext").readBytes()
                for (chunk in listOf(1, 17, 511, 8192)) {
                    run(data, kind, chunk, 200)
                    var result = 0 to 0L
                    val times = (0 until 7).map {
                        val start = System.nanoTime()
                        result = run(data, kind, chunk, rounds)
                        (System.nanoTime() - start) / 1e9
                    }.sorted()
                    println("M6 {\"fixture\":\"$name\",\"kind\":\"$kind\",\"chunk\":$chunk," +
                        "\"rounds\":$rounds,\"bytes\":${data.size.toLong() * rounds}," +
                        "\"packets\":${result.first},\"checksum\":${result.second}," +
                        "\"medianSeconds\":${times[3]},\"maxSeconds\":${times[6]}," +
                        "\"mibPerSecond\":${data.size.toDouble() * rounds / times[3] / 1048576}}")
                }
            }
        }
    }
}
