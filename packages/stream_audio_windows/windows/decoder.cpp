// 每个流一个同步 MFT。Dart isolate 可迁移线程，COM 对象只在固定 MTA 线程使用。
#define NOMINMAX
#include <windows.h>
#include <mfapi.h>
#include <mferror.h>
#include <mftransform.h>
#include <wmcodecdsp.h>
#include <wrl/client.h>

#include <condition_variable>
#include <mutex>
#include <memory>
#include <thread>

namespace {
using Microsoft::WRL::ComPtr;
constexpr DWORD kMaxOutput = 65536;
#define CHECK(expr) do { HRESULT hr_ = (expr); if (FAILED(hr_)) return hr_; } while (0)

HRESULT create(bool aac, IMFTransform** out) {
  return CoCreateInstance(aac ? CLSID_CMSAACDecMFT : CLSID_CMP3DecMediaObject,
                          nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(out));
}

class Codec {
 public:
  HRESULT open(int asc, UINT32 rate, UINT32 channels, UINT32 bitrate) {
    CHECK(create(asc != 0, &mft_));
    rate_ = rate;
    channels_ = channels;
    frames_ = asc ? 1024 : (rate >= 32000 ? 1152 : 576);
    ComPtr<IMFMediaType> type;
    CHECK(MFCreateMediaType(&type));
    if (asc) {
      CHECK(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio));
      CHECK(type->SetGUID(MF_MT_SUBTYPE, MEDIASUBTYPE_RAW_AAC1));
      CHECK(type->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, channels));
      CHECK(type->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, rate));
      CHECK(type->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16));
      CHECK(type->SetUINT32(MF_MT_AAC_PAYLOAD_TYPE, 0));
      // RAW_AAC1 按实际 LC 输出协商，避免低采样率单声道被预判为 SBR/PS。
      const BYTE config[] = {static_cast<BYTE>(asc >> 8), static_cast<BYTE>(asc)};
      CHECK(type->SetBlob(MF_MT_USER_DATA, config, sizeof(config)));
    } else {
      MPEGLAYER3WAVEFORMAT mp3 = {};
      mp3.wfx.wFormatTag = WAVE_FORMAT_MPEGLAYER3;
      mp3.wfx.nChannels = static_cast<WORD>(channels);
      mp3.wfx.nSamplesPerSec = rate;
      mp3.wfx.nAvgBytesPerSec = bitrate / 8;
      mp3.wfx.nBlockAlign = 1;
      mp3.wfx.cbSize = MPEGLAYER3_WFX_EXTRA_BYTES;
      mp3.wID = MPEGLAYER3_ID_MPEG;
      mp3.nFramesPerBlock = 1;
      mp3.nBlockSize = static_cast<WORD>(bitrate * (frames_ / 8) / rate);
      CHECK(MFInitMediaTypeFromWaveFormatEx(type.Get(), &mp3.wfx, sizeof(mp3)));
    }
    CHECK(mft_->SetInputType(0, type.Get(), 0));
    CHECK(setOutput());
    CHECK(mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0));
    return mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
  }

  HRESULT push(const BYTE* data, DWORD size) {
    if (!size) {
      CHECK(mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0));
      return mft_->ProcessMessage(MFT_MESSAGE_COMMAND_DRAIN, 0);
    }
    if (!data || size > 8192) return E_INVALIDARG;
    ComPtr<IMFSample> sample;
    ComPtr<IMFMediaBuffer> buffer;
    CHECK(MFCreateSample(&sample));
    CHECK(MFCreateMemoryBuffer(size, &buffer));
    BYTE* dest;
    CHECK(buffer->Lock(&dest, nullptr, nullptr));
    memcpy(dest, data, size);
    CHECK(buffer->Unlock());
    CHECK(buffer->SetCurrentLength(size));
    CHECK(sample->AddBuffer(buffer.Get()));
    const auto time = samples_ * 10000000 / rate_;
    samples_ += frames_;
    CHECK(sample->SetSampleTime(time));
    CHECK(sample->SetSampleDuration(samples_ * 10000000 / rate_ - time));
    return mft_->ProcessInput(0, sample.Get(), 0);
  }

  // 返回一个 PCM 块的字节数，0 表示需要输入（排空时即结束），负值为 HRESULT。
  HRESULT pull(BYTE* dest) {
    for (int attempt = 0; attempt < 2; ++attempt) {
      ComPtr<IMFSample> sample;
      ComPtr<IMFMediaBuffer> buffer;
      CHECK(MFCreateSample(&sample));
      CHECK(MFCreateAlignedMemoryBuffer(kMaxOutput, alignment_, &buffer));
      CHECK(sample->AddBuffer(buffer.Get()));
      MFT_OUTPUT_DATA_BUFFER output = {};
      output.pSample = sample.Get();
      DWORD status = 0;
      HRESULT result = mft_->ProcessOutput(0, 1, &output, &status);
      if (output.pEvents) output.pEvents->Release();
      if (result == MF_E_TRANSFORM_NEED_MORE_INPUT) return 0;
      if (result == MF_E_TRANSFORM_STREAM_CHANGE) {
        CHECK(setOutput());
        continue;
      }
      CHECK(result);
      DWORD length;
      BYTE* src;
      CHECK(buffer->Lock(&src, nullptr, &length));
      const bool valid = length && length <= kMaxOutput && length % (2 * channels_) == 0;
      if (valid) memcpy(dest, src, length);
      CHECK(buffer->Unlock());
      return valid ? static_cast<HRESULT>(length) : E_UNEXPECTED;
    }
    return MF_E_INVALIDMEDIATYPE;
  }

 private:
  HRESULT setOutput() {
    WAVEFORMATEX pcm = {};
    pcm.wFormatTag = WAVE_FORMAT_PCM;
    pcm.nChannels = static_cast<WORD>(channels_);
    pcm.nSamplesPerSec = rate_;
    pcm.wBitsPerSample = 16;
    pcm.nBlockAlign = static_cast<WORD>(2 * channels_);
    pcm.nAvgBytesPerSec = rate_ * pcm.nBlockAlign;
    ComPtr<IMFMediaType> type;
    CHECK(MFCreateMediaType(&type));
    CHECK(MFInitMediaTypeFromWaveFormatEx(type.Get(), &pcm, sizeof(pcm)));
    CHECK(mft_->SetOutputType(0, type.Get(), 0));
    MFT_OUTPUT_STREAM_INFO info = {};
    CHECK(mft_->GetOutputStreamInfo(0, &info));
    if (info.cbSize > kMaxOutput || (info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES))
      return MF_E_INVALIDMEDIATYPE;
    alignment_ = info.cbAlignment ? info.cbAlignment - 1 : 0;
    return S_OK;
  }

  ComPtr<IMFTransform> mft_;
  UINT32 rate_ = 0, channels_ = 0, frames_ = 0;
  DWORD alignment_ = 0;
  LONGLONG samples_ = 0;
};

// 调用方为串行输出 isolate。仅保留当前调用，返回前完成数据复制。
struct Decoder {
  enum Action { idle, probe, open, push, pull, quit };
  std::mutex mutex;
  std::condition_variable changed;
  Action action = idle;
  HRESULT result = E_FAIL;
  int asc = 0;
  UINT32 rate = 0, channels = 0, bitrate = 0, size = 0;
  BYTE* data = nullptr;
  std::thread thread{[this] { run(); }};

  HRESULT call(Action next) {
    std::unique_lock<std::mutex> lock(mutex);
    action = next;
    changed.notify_one();
    changed.wait(lock, [this] { return action == idle; });
    return result;
  }

  ~Decoder() {
    call(quit);
    thread.join();
  }

  void run() {
    HRESULT com = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    HRESULT startup = FAILED(com) ? com : MFStartup(MF_VERSION, MFSTARTUP_LITE);
    {
      Codec codec;
      std::unique_lock<std::mutex> lock(mutex);
      for (;;) {
        changed.wait(lock, [this] { return action != idle; });
        bool done = action == quit;
        result = startup;
        if (SUCCEEDED(startup)) {
          switch (action) {
            case probe: {
              ComPtr<IMFTransform> mp3, aac;
              result = (SUCCEEDED(create(false, &mp3)) ? 1 : 0) |
                       (SUCCEEDED(create(true, &aac)) ? 2 : 0);
              break;
            }
            case open: result = codec.open(asc, rate, channels, bitrate); break;
            case push: result = codec.push(data, size); break;
            case pull: result = codec.pull(data); break;
            default: break;
          }
        }
        action = idle;
        changed.notify_one();
        if (done) break;
      }
    }
    if (SUCCEEDED(startup)) MFShutdown();
    if (SUCCEEDED(com)) CoUninitialize();
  }
};
}  // namespace

#define EXPORT extern "C" __declspec(dllexport)
EXPORT int sa_codecs() {
  try { return Decoder().call(Decoder::probe); } catch (...) { return 0; }
}

EXPORT int sa_open(Decoder** out, int asc, UINT32 rate, UINT32 channels, UINT32 bitrate) {
  if (!out || rate < 8000 || rate > 192000 || channels < 1 || channels > 2)
    return E_INVALIDARG;
  try {
    auto decoder = std::make_unique<Decoder>();
    decoder->asc = asc;
    decoder->rate = rate;
    decoder->channels = channels;
    decoder->bitrate = bitrate;
    HRESULT result = decoder->call(Decoder::open);
    if (SUCCEEDED(result)) *out = decoder.release();
    return result;
  } catch (...) { return E_FAIL; }
}

EXPORT int sa_push(Decoder* decoder, BYTE* input, UINT32 size) {
  decoder->data = input;
  decoder->size = size;
  return decoder->call(Decoder::push);
}

EXPORT int sa_pull(Decoder* decoder, BYTE* output) {
  decoder->data = output;
  return decoder->call(Decoder::pull);
}

EXPORT void sa_close(Decoder* decoder) { delete decoder; }
