cmake_minimum_required(VERSION 3.14)
project(stream_audio_windows LANGUAGES C CXX)

add_library(stream_audio_route SHARED route.cpp)
target_compile_features(stream_audio_route PRIVATE cxx_std_17)
target_compile_options(stream_audio_route PRIVATE /W4 /EHsc /utf-8)
target_link_libraries(stream_audio_route PRIVATE ole32)

add_library(stream_audio_decoder SHARED decoder.cpp)
target_compile_features(stream_audio_decoder PRIVATE cxx_std_17)
target_compile_options(stream_audio_decoder PRIVATE /W4 /EHsc /utf-8)
target_link_libraries(stream_audio_decoder PRIVATE mfplat mfuuid wmcodecdspuuid ole32)
set(stream_audio_windows_bundled_libraries
    "$<TARGET_FILE:stream_audio_route>"
    "$<TARGET_FILE:stream_audio_decoder>"
    "$<TARGET_FILE:stream_audio_opus>" PARENT_SCOPE)

add_subdirectory(opus)
