// 只替换服务查询边界。模拟同编号端点的属性通知和异步回执。
#include <assert.h>
#include <string.h>
#include <pulse/pulseaudio.h>

static int requests;
static pa_sink_info_cb_t reply;
static void *owner;

static pa_operation *request(pa_context *ctx, const char *name,
                             pa_sink_info_cb_t callback, void *data) {
  (void)ctx;
  assert(!strcmp(name, "sequence"));
  requests++;
  reply = callback;
  owner = data;
  return (pa_operation *)&requests;
}

#define pa_context_get_sink_info_by_name request
#define pa_operation_unref(op) ((void)(op))
#include "pulse.c"

static void finish(pa_sample_spec spec) {
  pa_sink_info info = {.index = 4, .sample_spec = spec};
  reply(NULL, &info, 0, owner);
  reply(NULL, NULL, 1, owner);
}

int main(void) {
  const pa_sample_spec base = {PA_SAMPLE_S16LE, 44100, 2};
  const pa_sample_spec formats[] = {
    {PA_SAMPLE_S16LE, 44100, 1},
    {PA_SAMPLE_FLOAT32LE, 44100, 2},
    {PA_SAMPLE_S16LE, 48000, 2},
  };
  const pa_subscription_event_type_t change =
      PA_SUBSCRIPTION_EVENT_SINK | PA_SUBSCRIPTION_EVENT_CHANGE;
  for (size_t i = 0; i < sizeof(formats)/sizeof(*formats); i++) {
    Output o = {.device = "sequence", .sink_index = 4, .sink_spec = base};
    requests = 0;
    changed(NULL, change, 7, &o);
    assert(requests == 0);
    for (int j = 0; j < 1000; j++) changed(NULL, change, 4, &o);
    assert(requests == 1 && o.server_queries == 1);
    finish(base);
    assert(!o.error && requests == 2 && o.server_queries == 1);
    finish(formats[i]);
    assert(o.error == -2 && !o.server_queries && requests == 2);
    assert(pa_sample_spec_equal(&o.sink_spec, &base));

    Output opening = {.device = "sequence", .sink_index = 4, .sink_spec = base,
                      .opening = 1, .spec = formats[i]};
    changed(NULL, change, 4, &opening);
    finish(formats[i]);
    if (formats[i].rate == base.rate)
      assert(opening.error == -2);
    else
      assert(!opening.error && pa_sample_spec_equal(&opening.sink_spec, &formats[i]));
  }
  return 0;
}
