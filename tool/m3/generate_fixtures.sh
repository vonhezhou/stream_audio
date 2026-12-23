#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p example/assets/audio
ffmpeg -hide_banner -loglevel error -f lavfi -i 'sine=frequency=440:sample_rate=24000:duration=0.3' -ac 1 -c:a libmp3lame -b:a 64k -write_xing 0 -id3v2_version 3 -y example/assets/audio/tone.mp3
ffmpeg -hide_banner -loglevel error -f lavfi -i 'sine=frequency=440:sample_rate=24000:duration=0.3' -ac 1 -c:a aac -profile:a aac_low -b:a 64k -f adts -y example/assets/audio/tone.aac
ffmpeg -hide_banner -loglevel error -f lavfi -i 'aevalsrc=0.1*sin(2*PI*440*t)|0.1*sin(2*PI*660*t):s=48000:d=0.3' -c:a libmp3lame -b:a 128k -write_xing 0 -id3v2_version 3 -y example/assets/audio/tone_stereo.mp3
ffmpeg -hide_banner -loglevel error -f lavfi -i 'aevalsrc=0.1*sin(2*PI*440*t)|0.1*sin(2*PI*660*t):s=48000:d=0.3' -c:a aac -profile:a aac_low -b:a 128k -f adts -y example/assets/audio/tone_stereo.aac
ffmpeg -hide_banner -loglevel error -f lavfi -i 'aevalsrc=0.1*sin(2*PI*880*t)|0.1*sin(2*PI*1320*t):s=24000:d=0.3' -ac 2 -c:a libmp3lame -b:a 64k -write_xing 0 -id3v2_version 0 -y example/assets/audio/tone_stereo24.mp3
ffmpeg -version | head -1
shasum -a 256 example/assets/audio/*
