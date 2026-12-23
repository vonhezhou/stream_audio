// waveOut 使用默认播放端点和进程默认会话。所有 COM 对象都在固定 MTA 线程上注册及注销。
#define NOMINMAX
#include <windows.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <audiopolicy.h>
#include <wrl.h>

#include <atomic>
#include <future>
#include <memory>
#include <thread>

namespace {
using namespace Microsoft::WRL;
enum Reason { route = 1, interrupted, reset };
using Notify = void (*)(int);

class Events final : public RuntimeClass<RuntimeClassFlags<ClassicCom>,
                                         IMMNotificationClient, IAudioSessionEvents> {
 public:
  HANDLE changed = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  LPWSTR endpoint = nullptr;
  // 枚举器异常时回调可能比 Monitor 活得更久。只共享首个原因，不反向引用监听器。
  const std::shared_ptr<std::atomic<int>> reason;
  explicit Events(const std::shared_ptr<std::atomic<int>>& state) : reason(state) {}

  ~Events() {
    if (changed) CloseHandle(changed);
    CoTaskMemFree(endpoint);
  }

  // COM 回调不得等待、注销或直接访问 Dart。首个失效原因属于当前流。
  HRESULT signal(Reason cause) {
    int empty = 0;
    if (reason->compare_exchange_strong(empty, cause)) SetEvent(changed);
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE OnDefaultDeviceChanged(EDataFlow flow, ERole role,
                                                    LPCWSTR id) override {
    if (flow == eRender && role == eConsole && (!id || wcscmp(id, endpoint)))
      return signal(route);
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE OnDeviceStateChanged(LPCWSTR id, DWORD state) override {
    if (state != DEVICE_STATE_ACTIVE && id && !wcscmp(id, endpoint)) return signal(route);
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE OnDeviceRemoved(LPCWSTR id) override {
    return OnDeviceStateChanged(id, DEVICE_STATE_NOTPRESENT);
  }
  HRESULT STDMETHODCALLTYPE OnSessionDisconnected(AudioSessionDisconnectReason cause) override {
    switch (cause) {
      case DisconnectReasonDeviceRemoval:
      case DisconnectReasonFormatChanged: return signal(route);
      case DisconnectReasonServerShutdown: return signal(reset);
      default: return signal(interrupted);
    }
  }
  HRESULT STDMETHODCALLTYPE OnDeviceAdded(LPCWSTR) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE OnDisplayNameChanged(LPCWSTR, LPCGUID) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE OnIconPathChanged(LPCWSTR, LPCGUID) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE OnSimpleVolumeChanged(float, BOOL, LPCGUID) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE OnChannelVolumeChanged(DWORD, float[], DWORD, LPCGUID) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE OnGroupingParamChanged(LPCGUID, LPCGUID) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE OnStateChanged(AudioSessionState) override { return S_OK; }
};

struct Monitor {
  const std::shared_ptr<std::atomic<int>> reason = std::make_shared<std::atomic<int>>(0);
  HANDLE stop = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  std::thread worker;
  ~Monitor() {
    if (worker.joinable()) {
      SetEvent(stop);
      worker.join();
    }
    if (stop) CloseHandle(stop);
  }

  void listen(Notify notify, std::promise<HRESULT>& ready) {
    auto events = Make<Events>(reason);
    ComPtr<IMMDeviceEnumerator> devices;
    ComPtr<IMMDevice> device;
    ComPtr<IAudioSessionManager> manager;
    ComPtr<IAudioSessionControl> session;
    HRESULT hr = events && events->changed ? CoCreateInstance(
        __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&devices)) : E_OUTOFMEMORY;
    if (SUCCEEDED(hr)) hr = devices->GetDefaultAudioEndpoint(eRender, eConsole, &device);
    if (SUCCEEDED(hr)) hr = device->GetId(&events->endpoint);
    if (SUCCEEDED(hr)) hr = devices->RegisterEndpointNotificationCallback(events.Get());
    if (FAILED(hr)) {
      ready.set_value(hr);
      return;
    }
    // 注册后再取一次默认端点，覆盖读取基线与注册之间的切换。
    ComPtr<IMMDevice> current;
    LPWSTR id = nullptr;
    hr = devices->GetDefaultAudioEndpoint(eRender, eConsole, &current);
    if (SUCCEEDED(hr)) hr = current->GetId(&id);
    if (SUCCEEDED(hr) && wcscmp(id, events->endpoint)) hr = AUDCLNT_E_DEVICE_INVALIDATED;
    CoTaskMemFree(id);
    if (SUCCEEDED(hr)) hr = device->Activate(__uuidof(IAudioSessionManager), CLSCTX_ALL,
        nullptr, reinterpret_cast<void**>(manager.GetAddressOf()));
    if (SUCCEEDED(hr)) hr = manager->GetAudioSessionControl(nullptr, 0, &session);
    if (SUCCEEDED(hr)) hr = session->RegisterAudioSessionNotification(events.Get());
    ready.set_value(hr);
    if (SUCCEEDED(hr)) {
      HANDLE handles[] = {stop, events->changed};
      if (WaitForMultipleObjects(2, handles, FALSE, INFINITE) == WAIT_OBJECT_0 + 1)
        notify(reason->load());
      session->UnregisterAudioSessionNotification(events.Get());
    }
    // 枚举器不持有回调引用；注销异常时也不能留下悬空指针。
    if (FAILED(devices->UnregisterEndpointNotificationCallback(events.Get()))) events.Detach();
  }
};
}  // namespace

extern "C" __declspec(dllexport) HRESULT sa_watch(Notify notify, Monitor** out) {
  try {
    auto monitor = std::make_unique<Monitor>();
    if (!monitor->stop) return E_OUTOFMEMORY;
    std::promise<HRESULT> ready;
    auto result = ready.get_future();
    monitor->worker = std::thread([m = monitor.get(), notify, ready = std::move(ready)]() mutable {
      HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
      if (FAILED(hr)) {
        ready.set_value(hr);
        return;
      }
      m->listen(notify, ready);
      CoUninitialize();
    });
    HRESULT hr = result.get();
    if (SUCCEEDED(hr)) *out = monitor.release();
    return hr;
  } catch (...) {
    return E_FAIL;
  }
}

extern "C" __declspec(dllexport) int sa_route_reason(Monitor* monitor) {
  return monitor->reason->load();
}

extern "C" __declspec(dllexport) void sa_unwatch(Monitor* monitor) {
  delete monitor;
}
