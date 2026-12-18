// 在同一翻译单元读取共享适配器的队列状态，不改动其他平台的 C 接口。
#include "stream_audio_ogg.c"

// 只有解码线程已睡眠且没有待消费输入、输出或终态时才可停止轮询。
// end 或下一次 write 会在输出 isolate 上重新启动 pump。
int sa_ogg_idle(sa_ogg *s) {
  pthread_mutex_lock(&s->mutex);
  int idle = s->changed.waiting && !s->count && !s->frames &&
             !s->ended && !s->status;
  pthread_mutex_unlock(&s->mutex);
  return idle;
}
