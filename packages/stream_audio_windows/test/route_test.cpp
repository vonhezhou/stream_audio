// 在 VS x64 Native Tools 命令行编译。只向生产回调注入事件，不修改系统端点。
#include "../windows/route.cpp"

#include <cassert>

int main() {
  Monitor monitor;
  auto source = Make<Events>(monitor.reason);
  const wchar_t id[] = L"active";
  source->endpoint = static_cast<LPWSTR>(CoTaskMemAlloc(sizeof(id)));
  memcpy(source->endpoint, id, sizeof(id));
  source->OnDefaultDeviceChanged(eCapture, eConsole, L"other");
  source->OnDefaultDeviceChanged(eRender, eCommunications, L"other");
  source->OnDefaultDeviceChanged(eRender, eConsole, id);
  source->OnDeviceRemoved(L"other");
  source->OnDeviceStateChanged(id, DEVICE_STATE_ACTIVE);
  assert(WaitForSingleObject(source->changed, 0) == WAIT_TIMEOUT);
  assert(sa_route_reason(&monitor) == 0);
  source->OnDeviceRemoved(id);
  assert(sa_route_reason(&monitor) == route);
  source->OnSessionDisconnected(DisconnectReasonServerShutdown);
  assert(WaitForSingleObject(source->changed, 0) == WAIT_OBJECT_0);
  assert(sa_route_reason(&monitor) == route);

  Monitor other;
  auto disconnected = Make<Events>(other.reason);
  disconnected->OnDefaultDeviceChanged(eRender, eConsole, nullptr);
  assert(sa_route_reason(&other) == route);
  for (auto [cause, expected] : {
         std::pair{DisconnectReasonDeviceRemoval, route},
         std::pair{DisconnectReasonFormatChanged, route},
         std::pair{DisconnectReasonServerShutdown, reset},
         std::pair{DisconnectReasonSessionLogoff, interrupted},
         std::pair{DisconnectReasonSessionDisconnected, interrupted},
         std::pair{DisconnectReasonExclusiveModeOverride, interrupted}}) {
    Monitor next;
    auto session = Make<Events>(next.reason);
    assert(sa_route_reason(&next) == 0);
    session->OnSessionDisconnected(cause);
    assert(sa_route_reason(&next) == expected);
    assert(WaitForSingleObject(session->changed, 0) == WAIT_OBJECT_0);
  }
}
