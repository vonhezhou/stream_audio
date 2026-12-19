import 'models.dart';

/// Runtime route availability, not a guarantee that every profile, sample rate,
/// container or damaged stream can play. See the documented format matrix.
/// Query again after changing the backend; no player or audio session is opened.
final class AudioCapabilities {
  AudioCapabilities({
    required this.platform,
    required this.osVersion,
    required Iterable<String> inputs,
    required Iterable<String> systemDecoders,
    Iterable<String> softwareDecoders = const [],
  }) : inputs = Set.unmodifiable(inputs),
       systemDecoders = Set.unmodifiable(systemDecoders),
       softwareDecoders = Set.unmodifiable(softwareDecoders);

  /// android, ios, macos, windows or linux.
  final String platform;
  final String osVersion;

  /// Plugin input routes with an available system or bundled decoder.
  /// Current identifiers: pcm, mp3, adts, aacPackets, oggOpus, opusPackets. An absent route must not be
  /// inferred from [systemDecoders]; for example opus does not imply Ogg support.
  final Set<String> inputs;

  /// Relevant codecs reported by the OS, independently of plugin integration:
  /// mp3, aac, opus. This is not an exhaustive list of all system audio codecs.
  /// Enumeration does not prove a particular decoder configuration will open.
  final Set<String> systemDecoders;

  /// Decoders bundled with the plugin, independent of OS codec availability.
  final Set<String> softwareDecoders;

  factory AudioCapabilities.fromMessage(Object? message) {
    if (message is! Map ||
        message['version'] != 1 ||
        message['platform'] is! String ||
        (message['platform'] as String).isEmpty ||
        message['osVersion'] is! String ||
        (message['osVersion'] as String).isEmpty) {
      throw const AudioException('protocol', 'Malformed capabilities response');
    }
    Set<String> strings(String key) {
      final value = message[key];
      if (value is! List ||
          value.any((item) => item is! String || item.isEmpty)) {
        throw const AudioException('protocol', 'Malformed capability list');
      }
      return value.cast<String>().toSet();
    }

    return AudioCapabilities(
      platform: message['platform'] as String,
      osVersion: message['osVersion'] as String,
      inputs: strings('inputs'),
      systemDecoders: strings('systemDecoders'),
      softwareDecoders: message.containsKey('softwareDecoders')
          ? strings('softwareDecoders')
          : const [],
    );
  }
}
