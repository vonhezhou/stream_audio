import 'package:flutter/material.dart';

void main() => runApp(const StreamAudioExample());

class StreamAudioExample extends StatelessWidget {
  const StreamAudioExample({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'stream_audio',
    home: Scaffold(
      appBar: AppBar(title: const Text('stream_audio')),
      body: const Padding(
        padding: EdgeInsets.all(24),
        child: Text(
          'Development scaffold — playback is not implemented yet.\n\n'
          'Phase 1: iOS, macOS and Android.\n'
          'Next: API contracts and native build validation, then PCM streaming.\n\n'
          'See docs/PLAN.md for milestones and acceptance criteria.',
        ),
      ),
    ),
  );
}
