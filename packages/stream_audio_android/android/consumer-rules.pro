# JNI entry points use these names; preserve them in consuming release apps.
-keepclasseswithmembernames,includedescriptorclasses class dev.streamaudio.stream_audio_android.NativeData {
    native <methods>;
}
-keepclasseswithmembernames,includedescriptorclasses class dev.streamaudio.stream_audio_android.NativeOpus {
    native <methods>;
}

-keepclasseswithmembernames,includedescriptorclasses class dev.streamaudio.stream_audio_android.NativeOgg {
    native <methods>;
}
