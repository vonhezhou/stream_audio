// 只用于观察 drain 后的服务端索引，生产路径不包含额外调用。
#include "pulse.c"

int probe_indices(Output *o, int refresh, int64_t *values) {
  if (refresh) {
    int status = wait_control(o, pa_stream_update_timing_info(o->stream, control_done, o),
                              monotonic_us() + 250000);
    if (status) return status;
  }
  const pa_timing_info *t = pa_stream_get_timing_info(o->stream);
  if (!t) return 1;
  values[0] = t->read_index_corrupt ? -1 : t->read_index;
  values[1] = t->write_index_corrupt ? -1 : t->write_index;
  values[2] = t->playing;
  values[3] = t->sink_usec;
  return 0;
}
