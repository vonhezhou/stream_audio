#include <libavcodec/avcodec.h>
#include <libswresample/swresample.h>

typedef struct {
  AVCodecContext *ctx;
  AVPacket *packet;
  AVFrame *frame;
  SwrContext *convert;
  int rate, channels, format;
} Decoder;

int sa_codecs(void) {
  return (avcodec_find_decoder(AV_CODEC_ID_MP3) ? 1 : 0) |
         (avcodec_find_decoder(AV_CODEC_ID_AAC) ? 2 : 0);
}

void sa_close(Decoder *d) {
  swr_free(&d->convert);
  av_frame_free(&d->frame);
  av_packet_free(&d->packet);
  avcodec_free_context(&d->ctx);
  free(d);
}

// 桌面分帧器已剥掉 ADTS 头，裸 AAC 和 ADTS 统一用两字节 ASC。
int sa_open(Decoder **out, int asc, unsigned rate, unsigned channels,
            unsigned bitrate) {
  const AVCodec *codec = avcodec_find_decoder(asc ? AV_CODEC_ID_AAC : AV_CODEC_ID_MP3);
  if (!codec) return -2;
  Decoder *d = calloc(1, sizeof(*d));
  if (!d) return -1;
  AVCodecContext *ctx = d->ctx = avcodec_alloc_context3(codec);
  d->packet = av_packet_alloc();
  d->frame = av_frame_alloc();
  if (!ctx || !d->packet || !d->frame) goto fail;
  ctx->sample_rate = d->rate = rate;
  ctx->bit_rate = bitrate;
  av_channel_layout_default(&ctx->ch_layout, d->channels = channels);
  if (asc) {
    ctx->extradata = av_mallocz(2 + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!ctx->extradata) goto fail;
    ctx->extradata_size = 2;
    ctx->extradata[0] = asc >> 8;
    ctx->extradata[1] = asc;
  }
  if (avcodec_open2(ctx, codec, NULL) < 0) goto fail;
  *out = d;
  return 0;
fail:
  sa_close(d);
  return -1;
}

int sa_push(Decoder *d, const uint8_t *data, unsigned size) {
  if (size) {
    if (size > 65536 || av_new_packet(d->packet, size) < 0) return -1;
    memcpy(d->packet->data, data, size);
  }
  int ret = avcodec_send_packet(d->ctx, size ? d->packet : NULL);
  av_packet_unref(d->packet);
  return ret == AVERROR_INVALIDDATA ? -3 : ret < 0 ? -1 : 0;
}

int sa_pull(Decoder *d, uint8_t *dst) {
  AVFrame *f = d->frame;
  int ret = avcodec_receive_frame(d->ctx, f);
  if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) return 0;
  if (ret < 0) return ret == AVERROR_INVALIDDATA ? -3 : -1;
  if (f->sample_rate != d->rate || f->ch_layout.nb_channels != d->channels ||
      f->nb_samples > 65536 / (2 * d->channels)) return -2;
  // 只转换布局和样本格式，采样率保持不变，禁止帧间切换格式。
  if (d->convert && d->format != f->format) return -2;
  if (!d->convert) {
    d->format = f->format;
    if (swr_alloc_set_opts2(&d->convert, &f->ch_layout, AV_SAMPLE_FMT_S16,
                            d->rate, &f->ch_layout, f->format, d->rate, 0, NULL) < 0 ||
        swr_init(d->convert) < 0) return -1;
  }
  ret = swr_convert(d->convert, &dst, f->nb_samples,
                    (const uint8_t **)f->extended_data, f->nb_samples);
  return ret == f->nb_samples ? ret * 2 * d->channels : -1;
}
