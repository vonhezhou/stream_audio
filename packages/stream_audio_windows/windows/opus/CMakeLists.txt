include(sources.cmake)
include(ogg_sources.cmake)
add_library(stream_audio_opus SHARED
  stream_audio_opus.c ogg_windows.c opus.def
  ${OPUS_SOURCES} ${OGG_SOURCES})
target_include_directories(stream_audio_opus PRIVATE
  include vendor/include vendor vendor/celt vendor/silk vendor/silk/float vendor/dnn
  ogg_vendor/libogg-1.3.6/include ogg_vendor/opusfile-0.12/include)
target_compile_definitions(stream_audio_opus PRIVATE
  OPUS_BUILD USE_ALLOCA DISABLE_DEBUG_FLOAT ENABLE_HARDENING _CRT_SECURE_NO_WARNINGS)
target_compile_options(stream_audio_opus PRIVATE /utf-8 /MP)
set_target_properties(stream_audio_opus PROPERTIES C_STANDARD 11)
