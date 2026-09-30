package dev.streamaudio.stream_audio_android

/** Progress watchdog excludes pauses and network underflow. Milliseconds are monotonic. */
internal class OutputGuard {
    private var since: Long? = null
    private var position = 0L
    fun stalled(now: Long, position: Long, eof: Boolean, paused: Boolean): Boolean {
        if (!eof || paused || position != this.position || since == null) since = now
        this.position = position
        return eof && !paused && now - since!! >= 10000
    }
}
