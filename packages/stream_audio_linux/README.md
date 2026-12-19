# stream_audio_linux

接入系统 FFmpeg、Opus 及 PulseAudio 兼容服务，支持默认输出变化和断连后的重新开流。

Flutter 应用只需依赖 [stream_audio](https://github.com/vonhezhou/stream_audio)，由主包自动引入本包。

Ubuntu 24.04 构建依赖可通过以下命令安装。

```sh
sudo apt install libpulse-dev libavcodec-dev libavutil-dev libswresample-dev libopus-dev libopusfile-dev libogg-dev
```

播放时需要可连接的 PulseAudio 或 pipewire-pulse 服务。
