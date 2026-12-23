package dev.streamaudio.stream_audio_android

/** Progress watchdog excludes pauses and network underflow. Milliseconds are monotonic. */
internal class OutputGuard {
    private var since: Long? = null
    private var position = 0L
    // 恢复解码时重新计时，不能把下游接管 PCM 的等待算作解码停滞。
    fun reset() { since = null }

    fun stalled(now: Long, position: Long, eof: Boolean, paused: Boolean, blocked: Boolean = false): Boolean {
        if (paused || !(eof || blocked)) {
            reset()
            return false
        }
        if (position != this.position || since == null) since = now
        this.position = position
        return now - since!! >= 10000
    }
}
