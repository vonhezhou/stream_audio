cmake_minimum_required(VERSION 3.14)
project(stream_audio_linux LANGUAGES C)
find_package(PkgConfig REQUIRED)
find_package(Threads REQUIRED)
pkg_check_modules(AUDIO REQUIRED IMPORTED_TARGET
  libpulse libavcodec>=59 libavutil libswresample opus opusfile ogg)
add_library(stream_audio_linux SHARED
  decoder.c pulse.c resample.c stream_audio_ogg.c stream_audio_opus.c)
target_link_libraries(stream_audio_linux PRIVATE PkgConfig::AUDIO Threads::Threads)
target_compile_options(stream_audio_linux PRIVATE -Wall -Wextra)
set(stream_audio_linux_bundled_libraries
  "$<TARGET_FILE:stream_audio_linux>" PARENT_SCOPE)
