package dev.streamaudio.stream_audio_android

/** 暂停后播放头仍可能报告最后一个混音周期。按单调时钟复核，不阻塞输出线程。 */
internal class FreezeCursor(private val start: Long, private var position: Long) {
    private var unchangedSince = start

    fun ready(now: Long, head: Long, written: Long): Boolean {
        if (head != position) {
            position = head
            unchangedSince = now
        }
        // 观察到过暂停后推进 22 ms。留三个 10 ms 轮询周期，持续变化时使用截止时的最新值。
        return head == written || now - unchangedSince >= 30 || now - start >= 100
    }
}
