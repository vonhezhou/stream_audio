// 在 VS x64 Native Tools 命令行编译。只向生产回调注入事件，不修改系统端点。
#include "../windows/route.cpp"

#include <cassert>

int main() {
  auto source = Make<Events>();
  const wchar_t id[] = L"active";
  source->endpoint = static_cast<LPWSTR>(CoTaskMemAlloc(sizeof(id)));
  memcpy(source->endpoint, id, sizeof(id));
  source->OnDefaultDeviceChanged(eCapture, eConsole, L"other");
  source->OnDefaultDeviceChanged(eRender, eCommunications, L"other");
  source->OnDefaultDeviceChanged(eRender, eConsole, id);
  source->OnDeviceRemoved(L"other");
  source->OnDeviceStateChanged(id, DEVICE_STATE_ACTIVE);
  assert(WaitForSingleObject(source->changed, 0) == WAIT_TIMEOUT);
  source->OnDeviceRemoved(id);
  source->OnSessionDisconnected(DisconnectReasonServerShutdown);
  assert(WaitForSingleObject(source->changed, 0) == WAIT_OBJECT_0);
  assert(source->reason == route);

  auto disconnected = Make<Events>();
  disconnected->OnDefaultDeviceChanged(eRender, eConsole, nullptr);
  assert(disconnected->reason == route);
  for (auto [cause, expected] : {
         std::pair{DisconnectReasonDeviceRemoval, route},
         std::pair{DisconnectReasonFormatChanged, route},
         std::pair{DisconnectReasonServerShutdown, reset},
         std::pair{DisconnectReasonSessionLogoff, interrupted},
         std::pair{DisconnectReasonSessionDisconnected, interrupted},
         std::pair{DisconnectReasonExclusiveModeOverride, interrupted}}) {
    auto session = Make<Events>();
    session->OnSessionDisconnected(cause);
    assert(session->reason == expected);
    assert(WaitForSingleObject(session->changed, 0) == WAIT_OBJECT_0);
  }
}
