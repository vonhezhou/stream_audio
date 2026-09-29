import 'package:flutter/material.dart';
import 'package:stream_audio/stream_audio.dart';

void main() => runApp(const MaterialApp(home: StreamAudioExample()));

class StreamAudioExample extends StatefulWidget {
  const StreamAudioExample({super.key});
  @override
  State<StreamAudioExample> createState() => _StreamAudioExampleState();
}

class _StreamAudioExampleState extends State<StreamAudioExample> {
  bool _running = false;
  String _status =
      'M1: public contracts and native lifecycle. Playback is not available yet.';

  Future<void> _checkLifecycle() async {
    setState(() {
      _running = true;
      _status = 'Checking native lifecycle…';
    });
    String status;
    try {
      final player = await StreamAudioPlayer.create();
      try {
        await player.start(
          AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
        );
        status = 'Native player is ready for PCM.';
      } on AudioException catch (error) {
        if (error.code != 'unsupportedFormat') rethrow;
        status = 'Native creation and event delivery passed. PCM playback arrives in M2.';
      } finally {
        await player.dispose();
      }
      status += '\nNative player disposed successfully.';
    } catch (error) {
      status = 'Lifecycle check failed: $error';
    }
    if (mounted) {
      setState(() {
        _status = status;
        _running = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('stream_audio')),
    body: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_status),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: _running ? null : _checkLifecycle,
            child: const Text('Check native lifecycle'),
          ),
        ],
      ),
    ),
  );
}
