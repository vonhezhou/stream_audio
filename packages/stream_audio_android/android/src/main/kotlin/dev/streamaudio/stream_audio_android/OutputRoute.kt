package dev.streamaudio.stream_audio_android

/** 与 AudioTrack 同代。用播放头推进补查尚未选定的路由，暂停和欠载不消耗次数。 */
internal class OutputRoute(private val rate: Int) {
    private var routeId: Int? = null
    private var next = Long.MAX_VALUE
    private var retries = 0

    fun onPlay(head: Long) {
        next = head + 1
        retries = 0
    }

    fun needsCheck(head: Long, completing: Boolean = false): Boolean {
        // 有基线时才复核段末。未知设备仍按播放头退避，不让短段耗尽补查次数。
        if (head < next) return completing && routeId != null
        // 首次推进后仍未选路，再间隔 100、200、400 ms 补查，避免每次 pump 都访问系统。
        next = if (retries < 3) head + ((rate.toLong() shl retries) / 10) else Long.MAX_VALUE
        retries++
        return true
    }

    fun changed(current: Int?, notified: Boolean): Boolean {
        if (current == null) return notified && routeId != null
        if (routeId != null && routeId != current) return true
        // 恢复时 play 返回后可能仍读到暂停前的 ID，同值通知也不能取消首次推进复核。
        if (routeId == null || retries > 0) next = Long.MAX_VALUE
        routeId = current
        return false
    }
}
