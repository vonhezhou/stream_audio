# libopus bridge sources

Canonical wrapper/JNI sources used by `../vendor_opus.py`. Edit these files and
regenerate both platform copies; do not edit the copies independently.
The upstream source archive and every vendored upstream file are checksum checked.

The wrapper fixes decode output to 48 kHz and mono/stereo, rejects empty/oversized
packets, allocates one independent decoder, and decodes into a bounded caller buffer.
The Android handle also owns a fixed 5760×2 sample buffer. Destroy runs on the same
codec worker as decode; neither pointer nor PCM is exposed to Dart.

`opus_ownership_check.c` is a host ASan/UBSan regression probe for this wrapper.
Compile it with `stream_audio_opus.c` and the vendored portable sources, the same
include paths/defines as CMake/SPM, and `-O1 -g -fsanitize=address,undefined
-fno-omit-frame-pointer`. Run with a length-prefixed fixture path and channel count.
The four committed example fixtures each pass 30 create/decode/bad-packet/destroy rounds.
This checks the selected paths, not a general proof against all malformed input.
