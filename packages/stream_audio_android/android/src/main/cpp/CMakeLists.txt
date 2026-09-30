cmake_minimum_required(VERSION 3.18)
project(stream_audio_opus C)
include(sources.cmake)
add_library(stream_audio_opus SHARED stream_audio_opus.c opus_jni.c ${OPUS_SOURCES})
target_include_directories(stream_audio_opus PRIVATE include vendor/include vendor vendor/celt vendor/silk vendor/silk/float vendor/dnn)
target_compile_definitions(stream_audio_opus PRIVATE OPUS_BUILD VAR_ARRAYS DISABLE_DEBUG_FLOAT ENABLE_HARDENING)
set_target_properties(stream_audio_opus PROPERTIES C_STANDARD 99 C_VISIBILITY_PRESET hidden)
# JNI entry points explicitly export themselves. Keep the native library private.
target_link_libraries(stream_audio_opus m)
