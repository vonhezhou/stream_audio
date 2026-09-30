/// Incremental native audio playback with bounded input and explicit streams.
library;

export 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart'
    show
        AudioCapabilities,
        AudioInput,
        ByteAudioInput,
        PacketAudioInput,
        OpusPacketInput,
        OggOpusInput,
        PcmInput,
        Mp3Input,
        AdtsInput,
        AacPacketInput,
        AudioBufferLimits,
        AudioStreamConfig,
        AudioException,
        AudioState,
        AudioOutcome,
        AudioResult,
        AudioSnapshot;

export 'src/player.dart';
